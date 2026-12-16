defmodule FermixCore.Coding.CodexRPC do
  @moduledoc """
  Non-interactive app-server RPCs on the worker. Only a fixed operation
  chosen by the engine can be sent. The caller owns the bounded exchange.
  """
  alias FermixCore.Coding.Native
  alias FermixCore.Coding.WorkerManager

  @max_buffer 4_194_304
  @client %{name: "fermix", title: "Fermix", version: "1"}
  @methods ~w(account/read account/login/start account/login/cancel thread/list thread/read thread/turns/list model/list)
  @type conn :: %{stream: WorkerManager.stream(), rest: binary(), monitor: reference()}

  @spec open(String.t(), keyword()) :: {:ok, conn()} | {:error, term()}
  def open(exe, opts) when is_binary(exe) and is_list(opts) do
    worker = Keyword.get(opts, :worker, WorkerManager)

    with {:ok, spec} <- Native.setup("codex", exe, ["app-server", "--listen", "stdio://"], opts),
         {:ok, stream} <-
           WorkerManager.start(%{spec | mode: "account", max_output_bytes: 16_777_216}, worker) do
      init(%{stream: stream, rest: "", monitor: Process.monitor(stream.host)})
    end
  end

  @spec initialize() :: map()
  def initialize, do: %{id: 1, method: "initialize", params: %{clientInfo: @client}}

  defp init(conn) do
    with :ok <- send_line(conn, initialize()),
         {:ok, _, next} <- response(conn, 1),
         :ok <- send_line(next, %{method: "initialized"}) do
      {:ok, next}
    else
      {:error, reason} ->
        close(conn)
        {:error, reason}
    end
  end

  @spec close(conn()) :: :ok | {:error, term()}
  def close(%{stream: stream, monitor: mon}) do
    Process.demonitor(mon, [:flush])

    case WorkerManager.cancel(stream) do
      {:error, :stale_operation} -> :ok
      result -> result
    end
  end

  @spec call(conn(), integer(), String.t(), map()) :: {:ok, term(), conn()} | {:error, term()}
  def call(conn, id, method, params)
      when is_integer(id) and method in @methods and is_map(params) do
    with :ok <- send_line(conn, %{method: method, id: id, params: params}), do: response(conn, id)
  end

  defp send_line(conn, msg) do
    with {:ok, line} <- Jason.encode(msg), do: WorkerManager.input(conn.stream, line <> "\n")
  end

  defp response(conn, id) do
    next(
      conn,
      fn
        %{"id" => ^id, "result" => result} -> {:done, result}
        %{"id" => ^id, "error" => _} -> {:error, :rpc_rejected}
        %{"id" => _, "method" => _} -> {:error, :unexpected_request}
        _ -> :skip
      end,
      10_000
    )
  end

  @spec next(conn(), (map() -> term()), pos_integer()) :: {:ok, term(), conn()} | {:error, term()}
  def next(conn, pick, timeout)
      when is_function(pick, 1) and is_integer(timeout) and timeout > 0 do
    read(conn, pick, System.monotonic_time(:millisecond) + timeout, 1024)
  end

  defp read(_conn, _pick, _until, 0), do: {:error, :rpc_limit}

  defp read(%{rest: data} = conn, pick, deadline, left) do
    case :binary.split(data, "\n") do
      [line, rest] -> consume(%{conn | rest: rest}, line, pick, deadline, left)
      [_incomplete] -> receive_chunk(conn, pick, deadline, left)
    end
  end

  defp receive_chunk(%{stream: %{ref: ref}, monitor: mon} = conn, pick, deadline, left) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:cancel_login, ^ref} ->
        {:error, :cancelled}

      {:command_host_data, ^ref, data}
      when byte_size(data) + byte_size(conn.rest) <= @max_buffer ->
        WorkerManager.ack(conn.stream)
        read(%{conn | rest: conn.rest <> data}, pick, deadline, left - 1)

      {:command_host_data, ^ref, _} ->
        {:error, :rpc_limit}

      {:command_host_exit, ^ref, _} ->
        {:error, :cli_exited}

      {:DOWN, ^mon, :process, _, _} ->
        {:error, :worker_lost}
    after
      timeout -> {:error, :rpc_timeout}
    end
  end

  defp consume(conn, line, pick, deadline, left) do
    with {:ok, %{} = msg} <- Jason.decode(line) do
      case pick.(msg) do
        {:done, result} -> {:ok, result, conn}
        :skip -> read(conn, pick, deadline, left - 1)
        {:error, reason} -> {:error, reason}
      end
    else
      _ -> {:error, :invalid_vendor_frame}
    end
  end
end
