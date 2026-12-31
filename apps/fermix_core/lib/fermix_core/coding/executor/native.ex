defmodule FermixCore.Coding.Executor.Native do
  @moduledoc """
  CLI identity and bounded replies for setup and one-shot operations.
  Interactive drivers consume the same worker stream asynchronously.
  The manager never waits for a CLI reply in its callbacks.
  """
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.Env
  alias FermixCore.Harness.Identity

  @doc """
  The CLI's start: its program, arguments and whole environment. `telemetry:
  false` turns Claude Code's telemetry off for it, and its feature flags with it.
  """
  @spec plan(String.t(), String.t(), [String.t()], keyword()) ::
          {:ok, Env.built()} | {:error, term()}
  def plan(vendor, executable, args, opts)
      when is_binary(executable) and is_list(args) and is_list(opts) do
    _harness = Harnesses.fetch!(vendor)
    home = Keyword.get_lazy(opts, :home, &System.user_home!/0)
    path = Keyword.get_lazy(opts, :path, fn -> System.get_env("PATH") end)
    user = Keyword.get_lazy(opts, :user, &Identity.username/0)

    env = vendor |> Identity.vendor_config_env(opts) |> Map.merge(telemetry(opts))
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
        consume(stream, spec.timeout_ms, spec.max_output_bytes)
      end
    end)
  end

  # A caller-specific token avoids receiving another operation's output.
  # The deadline belongs only to finite probes, presets and cloud requests.
  defp consume(stream, ms, limit) do
    monitor = Process.monitor(stream.host)

    try do
      drain(stream, monitor, [], limit, System.monotonic_time(:millisecond) + ms + 2_000)
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  defp drain(%{ref: ref} = s, mon, chunks, left, deadline) do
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
