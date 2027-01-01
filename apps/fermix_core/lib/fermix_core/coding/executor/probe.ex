defmodule FermixCore.Coding.Executor.Probe do
  @moduledoc "Short, bounded metadata exchanges over either vendor's JSON lines. No model turns."
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Executor.WorkerManager

  @max_buffer 4_194_304
  @lines 1_024
  @type conn :: %{stream: WorkerManager.stream(), rest: binary(), monitor: reference()}

  @doc """
  The first line `pick` takes, within `timeout`. No more than `lines` lines, and
  parts they came in, are read for it: a model's answer comes in more than a reply.
  A program that ends first gives what it wrote last with the reason
  (`t:Native.unanswered/0`) only to a `conn` whose `last_words` is true. Anything else
  logs its reason.
  """
  @spec next(conn(), (map() -> term()), pos_integer(), pos_integer()) ::
          {:ok, term(), conn()} | {:error, term()}
  def next(conn, pick, timeout, lines \\ @lines)
      when is_function(pick, 1) and is_integer(timeout) and timeout > 0 and is_integer(lines) and
             lines > 0 do
    read(conn, pick, System.monotonic_time(:millisecond) + timeout, lines)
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
        {:error, why(conn, result)}

      {:DOWN, ^mon, :process, _, _} ->
        {:error, :worker_lost}
    after
      timeout -> {:error, :rpc_timeout}
    end
  end

  @doc """
  Write a line to the program. One that ended before the write reached it answers
  with why it ended: the manager delivers its exit before it refuses the write as
  stale.
  """
  @spec write(%{:stream => WorkerManager.stream(), optional(atom()) => term()}, binary()) ::
          :ok | {:error, term()}
  def write(%{stream: stream} = conn, line) when is_binary(line) do
    case WorkerManager.input(stream, line) do
      {:error, :stale_operation} -> ended(conn)
      written -> written
    end
  end

  defp ended(%{stream: %{ref: ref}} = conn) do
    receive do
      {:command_host_exit, ^ref, result} -> {:error, why(conn, result)}
    after
      0 -> {:error, :stale_operation}
    end
  end

  defp why(%{last_words: true}, result), do: Native.cut_off(exited(result), result)
  defp why(_conn, result), do: exited(result)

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
