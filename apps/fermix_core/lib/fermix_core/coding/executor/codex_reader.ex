defmodule FermixCore.Coding.Executor.CodexReader do
  @moduledoc """
  Codex reading its own threads back, over an app-server that stays for the
  next read. Each app-server opens Codex's history once, which takes longer
  the more history there is, and then answers a step in a few milliseconds,
  with what every other Codex process has written since.

  A Codex home has one reader. It owns one app-server, never waits for it in a
  callback, and asks it one read at a time, so one large answer is all the
  worker ever holds for it. It ends, and its app-server with it, once nobody
  has read for `@idle_ms`, or at the first fault: a missed reply, a message no
  read expects, or the app-server's own end. That fails the read Codex had; one
  it never had is asked of the next reader. So is a read that finds changed
  what an app-server takes in only at its start: the CLI, its sign-in or its
  settings.

  A thread's goal is read here too, and paused or cleared (`CodexGoal`). Like a read, that opens
  no thread.
  """
  use GenServer, restart: :temporary
  require Logger

  alias FermixCore.Coding.Executor.CodexRPC
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Executor.Probe
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Harness.Vendors

  @methods ~w(thread/list thread/read thread/turns/list thread/items/list
              thread/goal/get thread/goal/set thread/goal/clear)
  @reply_ms 10_000
  # The launch within WorkerManager's own bounds, initialize, then the reply.
  @call_ms 30_000 + 2 * @reply_ms + 5_000
  # As long as the worker it runs in waits (`WorkerManager`).
  @idle_ms 300_000
  # One answer. A step of items is far smaller, but a legacy thread gives whole
  # turns, and a Codex that cannot leave pictures out sends them whole.
  @max_line 16_777_216
  @greeting 1

  @typep request :: {String.t(), map()}

  @doc """
  One read. An error is `{:start, reason}` when no app-server came up for it,
  `:rpc_rejected` when Codex refused it, else what ended its reader. Who cannot wait
  for the reads before its own, or for a Codex to start, says how long it does each time it
  asks (`:call_ms`), and is told `:rpc_timeout` then. A test may shorten or stretch the wait for
  each reply (`:reply_ms`).
  """
  @spec call(String.t(), String.t(), map(), keyword()) :: {:ok, term()} | {:error, term()}
  def call(exe, method, params, opts)
      when is_binary(exe) and method in @methods and is_map(params) and is_list(opts) do
    case CodexRPC.spec(exe, opts) do
      {:ok, spec} -> ask(home(spec, opts), {method, params}, opts, 2)
      {:error, reason} -> {:error, {:start, reason}}
    end
  end

  # The one reader of a CLI started in one way in one home, and what starts it.
  defp home(spec, opts) do
    worker = Keyword.get(opts, :worker, WorkerManager)
    id = :crypto.hash(:sha256, :erlang.term_to_binary({worker, Map.delete(spec, :id)}))

    %{
      worker: worker,
      spec: Map.put(spec, :max_backlog_bytes, @max_line),
      registry: Keyword.get(opts, :active, FermixCore.Coding.Active),
      key: {:codex_reader, id},
      reply_ms: Keyword.get(opts, :reply_ms, @reply_ms),
      call_ms: Keyword.get(opts, :call_ms, @call_ms)
    }
  end

  # Asked of the reader there is, else of a new one. One that ends before Codex
  # had the read says so, and the read is asked once more. A read may wait long
  # for that word, so the next reader is started from what is there then.
  defp ask(_home, _request, _opts, 0), do: {:error, {:start, :worker_unavailable}}

  defp ask(home, request, opts, left) do
    with :gone <- asked(home, stamps(home.spec, opts), request),
         stamps = stamps(home.spec, opts),
         :ok <- start(readers(opts), Map.put(home, :stamps, stamps)),
         :gone <- asked(home, stamps, request),
         do: ask(home, request, opts, left - 1)
  end

  # What an app-server reads once, as it starts.
  defp stamps(spec, opts) do
    files = [spec.program, Vendors.sign_in_file("codex", opts)]
    Enum.map(files ++ Vendors.settings_files("codex", opts), &Host.stamp/1)
  end

  # No supervisor while the execution runtime restarts, and no worker then either.
  defp start(readers, home) do
    case DynamicSupervisor.start_child(readers, {__MODULE__, home}) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, reason} -> {:error, {:start, reason}}
    end
  catch
    :exit, {_reason, {GenServer, :call, _}} -> {:error, {:start, :worker_unavailable}}
  end

  @spec asked(map(), list(), request()) :: {:ok, term()} | {:error, term()} | :gone
  defp asked(home, stamps, request) do
    case running(home) do
      nil -> :gone
      reader -> GenServer.call(reader, {:read, stamps, request}, home.call_ms)
    end
  catch
    :exit, {reason, {GenServer, :call, _}} when reason in [:noproc, :normal] -> :gone
    :exit, {:timeout, {GenServer, :call, _}} -> {:error, :rpc_timeout}
    :exit, {_reason, {GenServer, :call, _}} -> {:error, :worker_unavailable}
  end

  # The registry goes with the execution runtime, and every reader with it.
  defp running(%{registry: registry, key: key}) do
    if Process.whereis(registry), do: GenServer.whereis({:via, Registry, {registry, key}})
  end

  defp readers(opts), do: Keyword.get(opts, :readers, FermixCore.Coding.Readers)

  @spec start_link(map()) :: GenServer.on_start()
  def start_link(%{registry: registry, key: key, spec: spec} = home) when is_map(spec),
    do: GenServer.start_link(__MODULE__, home, name: {:via, Registry, {registry, key}})

  @impl true
  def init(home) do
    # Its app-server is closed however it ends (`terminate/2`).
    Process.flag(:trap_exit, true)
    # A formatted failure must never include a transcript.
    Process.flag(:sensitive, true)

    state = %{
      home: Map.delete(home, :spec),
      launch: nil,
      stream: nil,
      watch: nil,
      ready: false,
      # Reads Codex does not have yet, and the one it has, or its greeting.
      waiting: :queue.new(),
      asked: nil,
      next: @greeting + 1,
      # Its reads go to another reader now.
      leaving: false,
      part: [],
      size: 0,
      idle: nil
    }

    {:ok, state, {:continue, {:launch, home.spec}}}
  end

  @impl true
  def handle_continue({:launch, spec}, s),
    do: {:noreply, %{s | launch: WorkerManager.request(spec, s.home.worker)}}

  @impl true
  def handle_call({:read, stamps, request}, from, %{home: %{stamps: stamps}, leaving: false} = s),
    do: advance(%{s | waiting: :queue.in({from, request}, s.waiting)})

  def handle_call({:read, _stamps, _request}, from, s) do
    GenServer.reply(from, :gone)
    s |> leave() |> advance()
  end

  @impl true
  def handle_info(message, %{launch: %{} = launch} = s) do
    case WorkerManager.launched(message, launch) do
      :no_reply -> {:noreply, s}
      {:ok, stream} -> greet(s, stream)
      {:error, reason} -> ended(s, reason)
    end
  end

  def handle_info({:command_host_data, ref, data}, %{stream: %{ref: ref}} = s) do
    :ok = WorkerManager.ack(s.stream)

    case read(s, data) do
      {:ok, s} -> advance(s)
      {:error, reason, s} -> ended(s, reason)
    end
  end

  def handle_info({:command_host_exit, ref, result}, %{stream: %{ref: ref}} = s),
    do: ended(s, Probe.exited(result))

  def handle_info({:DOWN, watch, :process, _, _}, %{watch: watch} = s), do: ended(s, :worker_lost)
  def handle_info({:late, id}, %{asked: {id, _from, _timer}} = s), do: ended(s, :rpc_timeout)
  def handle_info({:idle, token}, %{idle: {_timer, token}} = s), do: {:stop, :normal, s}
  def handle_info(_stale, s), do: {:noreply, s}

  # Nobody waits for a name whose reader is on its way out, and its app-server
  # is gone before it is, so nothing that stops after it finds one left. The
  # manager ends one still starting, and one that outlasts the few seconds this
  # process has once the engine stops.
  @impl true
  def terminate(_reason, s) do
    unnamed(s)
    close = if s.stream, do: Native.close(s.stream, s.watch), else: :ok

    with {:error, reason} <- close,
         do: Logger.warning("Codex's app-server may still run: #{inspect(reason)}")
  end

  # The registry stops before its readers do, and takes every name with it.
  defp unnamed(%{home: %{registry: registry, key: key}}) do
    if Process.whereis(registry), do: Registry.unregister(registry, key), else: :ok
  end

  # The next thing to do once anything changed: ask Codex the next read, wait
  # for one it has, or for one to come.
  defp advance(%{leaving: true, asked: nil} = s), do: {:stop, :normal, s}
  defp advance(%{ready: false} = s), do: {:noreply, s}
  defp advance(%{asked: {_id, _from, _timer}} = s), do: {:noreply, s}

  defp advance(s) do
    case :queue.out(s.waiting) do
      {{:value, {from, {method, params}}}, waiting} ->
        frame = %{id: s.next, method: method, params: params}
        sent(%{used(s) | waiting: waiting, next: s.next + 1}, from, frame)

      {:empty, _} ->
        {:noreply, idle(s), :hibernate}
    end
  end

  defp greet(s, stream) do
    watch = Process.monitor(stream.host)
    sent(%{s | launch: nil, stream: stream, watch: watch}, nil, CodexRPC.initialize())
  end

  # The manager reports an operation's end before it refuses a write to it,
  # so that report, already on its way here, answers the read with its reason.
  defp sent(s, from, %{id: id} = frame) do
    timer = Process.send_after(self(), {:late, id}, s.home.reply_ms)
    s = %{s | asked: {id, from, timer}}

    case write(s, frame) do
      sent when sent in [:ok, {:error, :stale_operation}] -> {:noreply, s}
      {:error, reason} -> ended(s, reason)
    end
  end

  defp write(s, frame) do
    with {:ok, line} <- Jason.encode(frame), do: WorkerManager.input(s.stream, line <> "\n")
  end

  defp read(s, data) when s.size + byte_size(data) > @max_line, do: {:error, :rpc_limit, s}

  defp read(s, data) do
    case :binary.split(data, "\n", [:global]) do
      [part] ->
        {:ok, %{s | part: [s.part, part], size: s.size + byte_size(part)}}

      [first | more] ->
        {lines, [part]} = Enum.split(more, -1)
        lines = [IO.iodata_to_binary([s.part, first]) | lines]
        lines(%{s | part: part, size: byte_size(part)}, lines)
    end
  end

  defp lines(s, lines) do
    Enum.reduce_while(lines, {:ok, s}, fn line, {:ok, s} ->
      case message(s, Jason.decode(line)) do
        {:ok, s} -> {:cont, {:ok, s}}
        fault -> {:halt, fault}
      end
    end)
  end

  defp message(s, {:ok, %{"id" => _, "method" => _}}), do: {:error, :unexpected_request, s}

  defp message(%{asked: {id, from, timer}} = s, {:ok, %{"id" => id} = reply}) do
    Process.cancel_timer(timer)
    answered(%{s | asked: nil}, from, reply)
  end

  defp message(s, {:ok, %{}}), do: {:ok, s}
  defp message(s, _invalid), do: {:error, :invalid_vendor_frame, s}

  defp answered(s, nil, %{"result" => _}) do
    case write(s, %{method: "initialized"}) do
      :ok -> {:ok, %{s | ready: true}}
      {:error, reason} -> {:error, reason, s}
    end
  end

  defp answered(s, nil, _refused), do: {:error, :rpc_rejected, s}

  defp answered(s, from, reply) do
    GenServer.reply(from, result(reply))
    {:ok, s}
  end

  defp result(%{"result" => result}), do: {:ok, result}
  defp result(_error), do: {:error, :rpc_rejected}

  defp idle(%{idle: nil} = s) do
    token = make_ref()
    %{s | idle: {Process.send_after(self(), {:idle, token}, @idle_ms), token}}
  end

  # Its wait runs already: Codex said something no read asked for.
  defp idle(s), do: s

  defp used(%{idle: nil} = s), do: s

  defp used(%{idle: {timer, _token}} = s) do
    Process.cancel_timer(timer)
    %{s | idle: nil}
  end

  # From here on another reader takes this home's reads. The one Codex has is
  # still answered here; a greeting nobody waits for any more is not.
  defp leave(s) do
    unnamed(s)
    asked = with {_id, nil, _timer} <- s.asked, do: nil
    %{unread(s, :gone) | leaving: true, asked: asked}
  end

  defp unread(s, answer) do
    for {from, _request} <- :queue.to_list(s.waiting), do: GenServer.reply(from, answer)
    %{s | waiting: :queue.new()}
  end

  # A read Codex never had is no part of its fault, once it was up at all.
  defp ended(s, reason) do
    with {_id, from, _timer} when from != nil <- s.asked do
      Logger.warning("Codex ended with a read open: #{inspect(reason)}")
      GenServer.reply(from, {:error, reason})
    end

    {:stop, :normal, unread(s, if(s.ready, do: :gone, else: {:error, {:start, reason}}))}
  end
end
