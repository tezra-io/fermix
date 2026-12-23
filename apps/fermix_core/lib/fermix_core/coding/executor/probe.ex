defmodule FermixCore.Coding.Executor.Probe do
  @moduledoc "Short, bounded metadata exchanges over either vendor's JSON lines. No model turns."
  alias FermixCore.Coding.Executor.WorkerManager

  @max_buffer 4_194_304
  @type conn :: %{stream: WorkerManager.stream(), rest: binary(), monitor: reference()}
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

      {:command_host_exit, ^ref, result} ->
        {:error, exited(result)}

      {:DOWN, ^mon, :process, _, _} ->
        {:error, :worker_lost}
    after
      timeout -> {:error, :rpc_timeout}
    end
  end

  @doc """
  Why an operation that ended before a write reached it did: the manager
  delivers its exit before it refuses the write as stale.
  """
  @spec ended(conn()) :: {:error, term()}
  def ended(%{stream: %{ref: ref}}) do
    receive do
      {:command_host_exit, ^ref, result} -> {:error, exited(result)}
    after
      0 -> {:error, :stale_operation}
    end
  end

  @doc """
  Why an operation ended. A worker the manager lost, one that missed its own
  bound, or one that held more output than it may is not the CLI's end: every
  other exit is.
  """
  @spec exited(term()) :: atom()
  def exited({:error, reason}) when reason in [:worker_lost, :transport_timeout], do: reason
  def exited({:error, {:subscriber_stalled, _bytes}}), do: :rpc_limit
  def exited(_result), do: :cli_exited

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
