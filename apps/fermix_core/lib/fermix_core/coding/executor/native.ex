defmodule FermixCore.Coding.Executor.Native do
  @moduledoc """
  CLI identity and bounded replies for setup and one-shot operations.
  Interactive drivers consume the same worker stream asynchronously.
  The manager never waits for a CLI reply in its callbacks.
  """
  require Logger

  alias FermixCoding.Wire
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.Env
  alias FermixCore.Harness.Identity
  alias FermixCore.Management.Text

  @typedoc "Why a check has no answer, and the program's last words where it gave any."
  @type unanswered :: atom() | {:said, atom(), String.t()}

  @doc """
  The CLI's start: its program, arguments and whole environment. `telemetry:
  false` turns Claude Code's telemetry off for it, and its feature flags with it.
  """
  @spec plan(String.t(), String.t(), [String.t()], keyword()) ::
          {:ok, Env.built()} | {:error, term()}
  def plan(vendor, executable, args, opts)
      when is_binary(executable) and is_list(args) and is_list(opts) do
    name = Harnesses.fetch!(vendor).name()
    home = Keyword.get_lazy(opts, :home, &System.user_home!/0)
    path = Keyword.get_lazy(opts, :path, fn -> System.get_env("PATH") end)
    user = Keyword.get_lazy(opts, :user, &Identity.username/0)

    env = name |> Identity.vendor_config_env(opts) |> Map.merge(telemetry(opts))
    Env.build(executable, args, env, home: home, path: path, user: user)
  end

  defp telemetry(opts),
    do: if(opts[:telemetry] == false, do: %{"DISABLE_TELEMETRY" => "1"}, else: %{})

  @spec spec(Env.built(), map()) :: map()
  def spec(%{executable: executable, args: argv, env: env}, options) when is_map(options) do
    Map.merge(options, %{program: executable, argv: argv, env: env})
  end

  @spec setup(String.t(), String.t(), [String.t()], keyword()) :: {:ok, map()} | {:error, term()}
  def setup(vendor, program, argv, opts)
      when is_list(opts) and is_binary(program) and is_list(argv) do
    with {:ok, cli} <- plan(vendor, program, argv, opts) do
      {:ok,
       spec(cli, %{
         id: Protocol.id(),
         vendor: vendor,
         mode: "probe",
         source: "setup",
         cwd: cli.env["HOME"],
         max_output_bytes: 65_536,
         timeout_ms: Keyword.get(opts, :timeout_ms, 10_000)
       })}
    end
  end

  @doc "A standalone doctor owns its private worker. A daemon always uses the supervised one."
  @spec with_manager(keyword(), (GenServer.server() -> term())) :: term()
  def with_manager(opts, fun) when is_list(opts) and is_function(fun, 1) do
    if Keyword.get(opts, :supervised, true) do
      fun.(Keyword.get(opts, :worker, WorkerManager))
    else
      standalone(fun)
    end
  end

  defp standalone(fun) do
    with {:ok, pid} <- WorkerManager.start_link(name: nil) do
      try do
        fun.(pid)
      after
        GenServer.stop(pid)
      end
    end
  end

  @doc "A short probe owns its stream through the group cleanup receipt."
  @spec close(WorkerManager.stream(), reference()) :: :ok | {:error, term()}
  def close(%{ref: ref} = stream, mon) when is_reference(ref) and is_reference(mon) do
    case WorkerManager.cancel(stream) do
      :ok -> await_close(ref, mon, 10_000, 64)
      {:error, :stale_operation} -> await_close(ref, mon, 0, 64)
      {:error, reason} -> {:error, reason}
    end
  after
    Process.demonitor(mon, [:flush])
  end

  defp await_close(_, _, _, 0), do: {:error, :cleanup_unconfirmed}

  defp await_close(ref, mon, wait, left) do
    receive do
      {:command_host_exit, ^ref, {:error, :cancelled}} -> :ok
      {:command_host_exit, ^ref, {:ok, _}} -> :ok
      {:command_host_exit, ^ref, {:error, reason}} -> {:error, reason}
      {:command_host_data, ^ref, _} -> await_close(ref, mon, wait, left - 1)
      {:DOWN, ^mon, :process, _, _} -> {:error, :worker_lost}
    after
      wait -> if wait == 0, do: :ok, else: {:error, :cleanup_unconfirmed}
    end
  end

  @spec run(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(spec, opts) when is_list(opts) and is_map(spec) do
    with_manager(opts, fn worker ->
      with {:ok, stream} <- WorkerManager.start(spec, worker) do
        heeds = Keyword.get(opts, :heeds_shutdown, false)
        consume(Map.put(stream, :heeds, heeds), spec.timeout_ms, spec.max_output_bytes)
      end
    end)
  end

  @doc """
  `run/2` for a process that can be told to stop while the program runs, as a
  management job's is. Told `:shutdown`, it stops the program and everything
  that program started, waits until the worker says so, and then ends.
  """
  @spec run_until_told(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run_until_told(spec, opts) when is_map(spec) and is_list(opts) do
    trapping = Process.flag(:trap_exit, true)

    try do
      run(spec, Keyword.put(opts, :heeds_shutdown, true))
    after
      Process.flag(:trap_exit, trapping)
    end
    |> unless_told()
  end

  defp unless_told({:error, :told}), do: exit(:shutdown)

  defp unless_told({:error, {:told, reason}}) do
    Logger.error("A program told to stop was not seen to end: #{inspect(reason)}")
    exit(:shutdown)
  end

  # Told in the moment the program ended by itself.
  defp unless_told(result) do
    receive do
      {:EXIT, _from, :shutdown} -> exit(:shutdown)
    after
      0 -> result
    end
  end

  @doc """
  What a program that has ended wrote last, on its output and then on its
  stderr, as the owner is shown it: secrets hidden as in the log, and the cut
  of `FermixCoding.Wire.last_words/2`. Nil where it wrote nothing.
  """
  @spec written(map()) :: String.t() | nil
  def written(%{stdout: out} = ended) when is_binary(out),
    do: words(out <> "\n" <> Map.get(ended, :stderr, ""))

  @doc """
  `reason` for a check whose program gave no answer. One that ended with an
  error says why on its way out, so what it wrote last goes with the reason,
  for the owner alone (`t:unanswered/0`). One that ended well wrote an answer
  Fermix could not read, which can hold the name of an account, so its words
  go nowhere.
  """
  @spec unanswered(atom(), map()) :: unanswered()
  def unanswered(reason, %{exit: code} = ended)
      when is_atom(reason) and is_integer(code) and code != 0,
      do: with_words(reason, written(ended))

  def unanswered(reason, ended) when is_atom(reason) and is_map(ended), do: reason

  @doc "The same for a program that ended while it was being asked, by its `stderr` alone."
  @spec cut_off(atom(), term()) :: unanswered()
  def cut_off(reason, {:ok, %{stderr: text}}) when is_atom(reason),
    do: with_words(reason, words(text))

  def cut_off(reason, _ended) when is_atom(reason), do: reason

  defp with_words(reason, nil), do: reason
  defp with_words(reason, words), do: {:said, reason, words}

  defp words(text), do: text |> String.replace_invalid() |> Wire.last_words(&Text.scrub/1)

  # A caller-specific token avoids receiving another operation's output.
  # The deadline belongs only to finite probes and presets.
  defp consume(stream, ms, limit) do
    monitor = Process.monitor(stream.host)

    try do
      drain(stream, monitor, [], limit, System.monotonic_time(:millisecond) + ms + 2_000)
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  defp drain(%{ref: ref, heeds: heeds} = s, mon, chunks, left, deadline) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:command_host_data, ^ref, data} when byte_size(data) <= left ->
        WorkerManager.ack(s)
        drain(s, mon, [data | chunks], left - byte_size(data), deadline)

      {:command_host_data, ^ref, _} ->
        abort(s, mon, :output_limit)

      {:command_host_exit, ^ref, {:ok, info}} ->
        {:ok, Map.put(info, :stdout, IO.iodata_to_binary(Enum.reverse(chunks)))}

      {:command_host_exit, ^ref, {:error, reason}} ->
        {:error, reason}

      {:DOWN, ^mon, :process, _, _} ->
        {:error, :worker_lost}

      {:EXIT, _from, :shutdown} when heeds ->
        abort(s, mon, :told)
    after
      timeout -> abort(s, mon, :transport_timeout)
    end
  end

  # The stream's own exit is taken here, never left to the caller's mailbox.
  defp abort(s, mon, reason) do
    case close(s, mon) do
      :ok -> {:error, reason}
      {:error, other} -> {:error, {reason, other}}
    end
  end
end
