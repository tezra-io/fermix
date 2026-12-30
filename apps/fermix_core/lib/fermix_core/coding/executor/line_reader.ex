defmodule FermixCore.Coding.Executor.LineReader do
  @moduledoc """
  Whole lines of a file another program appends to, read a bounded part at
  a time from a place, a byte offset: `back/5` towards the start, `ahead/3`
  towards the end. A line comes with the places it starts and stops at, its
  newline before the second. A line of 16 MiB or more is never read whole:
  it comes as the place it stops at, which both directions find.
  """
  # A read takes a window, then as much again as it holds, a step at most.
  @window 524_288
  @step 2_097_152
  @cap 16_777_216

  @type place :: non_neg_integer()
  @type line :: {place(), place(), binary()}
  @type event :: line() | {:long, place()}
  @type acc :: term()

  @doc """
  Fold the whole lines before `at` into `acc`, newest first, until `fun`
  halts, the file starts or `budget` bytes are read. Bytes between the last
  newline before `at` and `at` belong to no whole line and are passed over,
  so `at` can be the file's size, the end of a line or a place in a long
  one. The budget is passed for the first line alone. `{:more, place, acc}`
  says where to read on from.
  """
  @spec back(:file.fd(), place(), pos_integer(), acc(), (event(), acc() ->
                                                           {:cont, acc()} | {:halt, acc()})) ::
          {:halt, acc()}
          | {:start, acc()}
          | {:more, place(), acc()}
          | {:error, :history_unavailable}
  def back(fd, at, budget, acc, fun)
      when is_integer(at) and at >= 0 and is_integer(budget) and budget > 0 and
             is_function(fun, 2) do
    # `low` is the lowest place read, `stop` where the line being read
    # stops, and `held` what is read of it, once one stops there.
    reading = %{fd: fd, fun: fun, budget: budget, read: 0, low: at}
    further(Map.merge(reading, %{stop: nil, held: [], size: 0, given: false}), acc)
  end

  defp further(%{low: 0}, acc), do: {:start, acc}

  defp further(r, acc) do
    case Enum.min([max(r.read, @window), @step, r.low, room(r)]) do
      n when n > 0 ->
        with {:ok, data} <- pread(r.fd, r.low - n, n) do
          pieces = data |> :binary.split("\n", [:global]) |> Enum.reverse()
          pieces(%{r | low: r.low - n, read: r.read + n}, pieces, acc)
        end

      _spent ->
        {:more, r.stop || r.low, acc}
    end
  end

  defp room(%{stop: nil} = r), do: r.budget - r.read
  defp room(%{given: false} = r), do: @cap - r.size
  defp room(r), do: min(r.budget - r.read, @cap - r.size)

  # What a read gave between its newlines, newest first. Before the first
  # newline met there is no line yet.
  defp pieces(%{stop: nil} = r, [_], acc), do: further(r, acc)

  defp pieces(%{stop: nil} = r, [_after_last | pieces], acc) do
    width = Enum.sum_by(pieces, &(byte_size(&1) + 1))
    pieces(%{r | stop: r.low + width}, pieces, acc)
  end

  defp pieces(r, [piece], acc) do
    r = %{r | held: [piece | r.held], size: r.size + byte_size(piece)}

    cond do
      r.size >= @cap -> long(r, acc)
      r.low == 0 -> with {:cont, acc} <- give(r, acc), do: {:start, acc}
      true -> further(r, acc)
    end
  end

  defp pieces(r, [piece | earlier], acc) do
    r = %{r | held: [piece | r.held], size: r.size + byte_size(piece)}

    with {:cont, acc} <- give(r, acc),
         do: pieces(%{r | stop: start(r), held: [], size: 0, given: true}, earlier, acc)
  end

  defp give(r, acc), do: r.fun.({start(r), r.stop, whole(r.held)}, acc)
  defp whole([line]), do: line
  defp whole(held), do: IO.iodata_to_binary(held)
  defp start(r), do: r.stop - r.size - 1

  defp long(r, acc) do
    with {:cont, acc} <- r.fun.({:long, r.stop}, acc),
         do: if(r.low == 0, do: {:start, acc}, else: {:more, r.low, acc})
  end

  @doc """
  The whole lines of one window after a place, in the order they stand, and
  the place to read on from. A line still being written waits, a line longer
  than the window is read on alone, and a place inside one past the longest
  says `:long`.
  """
  @spec ahead(:file.fd(), {place(), :line | :long}, place()) ::
          {:ok, [event()], {place(), :line | :long}} | {:error, :history_unavailable}
  def ahead(_fd, {at, state}, size) when size <= at, do: {:ok, [], {at, state}}

  def ahead(fd, {at, state}, size) when is_integer(at) and at >= 0 and state in [:line, :long] do
    n = min(size - at, @window)

    with {:ok, data} <- pread(fd, at, n) do
      case {state, :binary.split(data, "\n", [:global])} do
        {:long, [_]} -> {:ok, [], {at + n, :long}}
        {:long, [rest | pieces]} -> passed(at + byte_size(rest) + 1, pieces)
        {:line, [_]} -> longer(fd, at, size, {[data], n})
        {:line, pieces} -> lines(at, pieces)
      end
    end
  end

  defp passed(stop, pieces) do
    {:ok, lines, next} = lines(stop, pieces)
    {:ok, [{:long, stop} | lines], next}
  end

  defp lines(at, pieces) do
    {lines, next} =
      pieces
      |> Enum.drop(-1)
      |> Enum.map_reduce(at, fn line, start ->
        stop = start + byte_size(line) + 1
        {{start, stop, line}, stop}
      end)

    {:ok, lines, {next, :line}}
  end

  # Each read is as long as what is held, a step at most, and only its own
  # bytes are searched for the line's end.
  defp longer(_fd, at, _size, {_held, @cap}), do: {:ok, [], {at + @cap, :long}}
  defp longer(_fd, at, size, {_held, n}) when at + n == size, do: {:ok, [], {at, :line}}

  defp longer(fd, at, size, {held, n}) do
    wanted = Enum.min([size - at - n, n, @step, @cap - n])

    with {:ok, data} <- pread(fd, at + n, wanted) do
      case :binary.split(data, "\n") do
        [_] ->
          longer(fd, at, size, {[held, data], n + wanted})

        [rest, _] ->
          line = IO.iodata_to_binary([held, rest])
          stop = at + byte_size(line) + 1
          {:ok, [{at, stop, line}], {stop, :line}}
      end
    end
  end

  # A shorter answer is a file cut shorter since its size was read.
  defp pread(fd, at, n) do
    case :file.pread(fd, at, n) do
      {:ok, data} when byte_size(data) == n -> {:ok, data}
      _ -> {:error, :history_unavailable}
    end
  end
end
