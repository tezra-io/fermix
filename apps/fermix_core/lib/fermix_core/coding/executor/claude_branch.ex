defmodule FermixCore.Coding.Executor.ClaudeBranch do
  @moduledoc """
  The conversation a Claude Code transcript holds now. Claude Code only ever adds to the
  file: where its owner goes back to an earlier message, what came after stays there, and
  only the next message tells, by the row it names as its `parentUuid`. So a message whose
  parent stands before an earlier message takes that one back, and all that was written
  from there up to itself: to the session it was never said.

  Only messages tell. The results of calls made at once name parents that are not the row
  before them either, and were all said. A command of Claude Code's own has a note before
  it that names the parent in its place. One whose parent the file does not hold takes
  nothing back.

  A parent is looked for 64 MiB back at the most. For a reader that only shows the
  conversation, a message whose parent is farther takes nothing back (`:said`). One that
  goes on from a place in it must not take a reply for said that is not, and gets
  `:too_far` (`:refused`).
  """
  alias FermixCore.Coding.Executor.ClaudeTranscript
  alias FermixCore.Coding.Executor.LineReader

  # Where a message's parent is looked for first: most times it is the row before.
  @near 65_536
  # How far back one parent is looked for, and what one read looks through at the most for
  # parents that the file does not hold. A search that finds its parent passes no byte that
  # another passes too.
  @far 67_108_864

  @type unknown :: :said | :refused
  @type fold :: (LineReader.event(), LineReader.acc() ->
                   {:cont, LineReader.acc()} | {:halt, LineReader.acc()})

  @doc """
  As `LineReader.back/5`, past what was taken back: no line of that is given, and a place
  to read on from never stands in it. What is passed over costs no budget.
  """
  @spec back(:file.fd(), LineReader.place(), pos_integer(), LineReader.acc(), fold(), unknown()) ::
          {:halt, LineReader.acc()}
          | {:start, LineReader.acc()}
          | {:more, LineReader.place(), LineReader.acc()}
          | {:error, :history_unavailable | :too_far}
  def back(fd, at, budget, acc, fun, unknown \\ :said)
      when is_function(fun, 2) and unknown in [:said, :refused],
      do: read(%{fd: fd, fun: fun, unknown: unknown}, at, budget, {acc, @far})

  defp read(r, at, budget, seen) do
    case LineReader.back(r.fd, at, budget, seen, &given(&1, &2, r)) do
      {:halt, {:over, start, place, seen}} -> passed(r, place, budget - (at - start), seen)
      {:halt, {:done, acc}} -> {:halt, acc}
      {:halt, {:error, reason}} -> {:error, reason}
      {:start, {acc, _left}} -> {:start, acc}
      {:more, at, {acc, _left}} -> {:more, at, acc}
      {:error, reason} -> {:error, reason}
    end
  end

  defp passed(_r, 0, _budget, {acc, _left}), do: {:start, acc}
  defp passed(_r, at, budget, {acc, _left}) when budget <= 0, do: {:more, at, acc}
  defp passed(r, at, budget, seen), do: read(r, at, budget, seen)

  defp given(event, {acc, left}, r) do
    case r.fun.(event, acc) do
      {:halt, acc} -> {:halt, {:done, acc}}
      {:cont, acc} -> r.fd |> before(event, left) |> goes_on(event, acc, r.unknown)
    end
  end

  defp goes_on({:on, left}, _event, acc, _unknown), do: {:cont, {acc, left}}
  defp goes_on({:unknown, left}, _event, acc, :said), do: {:cont, {acc, left}}
  defp goes_on({:unknown, _left}, _event, _acc, :refused), do: {:halt, {:error, :too_far}}
  defp goes_on({:error, reason}, _event, _acc, _unknown), do: {:halt, {:error, reason}}

  defp goes_on({:over, place, left}, event, acc, _unknown),
    do: {:halt, {:over, elem(event, 0), place, {acc, left}}}

  @doc """
  Whether the line that `event` is takes back what was written right before it, a message
  at least.
  """
  @spec takes_back?(:file.fd(), LineReader.event()) ::
          {:ok, boolean()} | {:error, :history_unavailable}
  def takes_back?(fd, event) do
    case before(fd, event, @far) do
      {word, _left} when word in [:on, :unknown] -> {:ok, false}
      {:over, _place, _left} -> {:ok, true}
      {:error, reason} -> {:error, reason}
    end
  end

  # Where the conversation goes on before a line: right before it, `:over` what the line took
  # back, or `:unknown`, past how far that is looked for. `left` is what may still be looked
  # through for parents that the file does not hold.
  defp before(_fd, {:long, _stop}, left), do: {:on, left}

  defp before(fd, {start, _stop, line}, left) do
    case parent(line) do
      :untold -> {:on, left}
      nil -> fd |> opening(start, @far) |> spent(start, left)
      _id when left <= 0 -> {:unknown, left}
      id -> fd |> look(start, {id, nil}, @far, @near) |> spent(start, left)
    end
  end

  defp spent({:parent, nil}, _start, left), do: {:on, left}
  defp spent({:parent, place}, _start, left), do: {:over, place, left}
  defp spent(:missing, start, left), do: {:on, left - start}
  defp spent(:too_far, _start, left), do: {:unknown, left - @far}
  defp spent({:error, reason}, _start, _left), do: {:error, reason}

  defp parent(line) do
    with true <- ClaudeTranscript.said?(line) and has?(line, ~s("parentUuid")),
         {:ok, row} <- Jason.decode(line) do
      parent_of(row)
    else
      _ -> :untold
    end
  end

  # Nil is the parent of a conversation's first message.
  defp parent_of(%{"parentUuid" => id} = row) when is_binary(id) or is_nil(id),
    do: if(ClaudeTranscript.prompt?(row), do: id, else: :untold)

  defp parent_of(_row), do: :untold

  # A message that follows none is the first, and where others stand before it they were all
  # taken back.
  defp opening(_fd, _at, far) when far <= 0, do: :too_far

  defp opening(fd, at, far) do
    case LineReader.back(fd, at, far, nil, &message/2) do
      {:halt, :message} -> {:parent, 0}
      {:start, nil} -> {:parent, nil}
      {:more, earlier, nil} -> opening(fd, earlier, far - (at - earlier))
      {:error, reason} -> {:error, reason}
    end
  end

  defp message({_start, _stop, line}, nil) do
    if message?(line), do: {:halt, :message}, else: {:cont, nil}
  end

  defp message({:long, _stop}, nil), do: {:cont, nil}

  defp message?(line) do
    with true <- ClaudeTranscript.said?(line), {:ok, row} <- Jason.decode(line) do
      ClaudeTranscript.prompt?(row)
    else
      _ -> false
    end
  end

  # A parent, `far` back at the most, and the place of what was taken back after it.
  defp look(_fd, _at, _wanted, far, _step) when far <= 0, do: :too_far

  defp look(fd, at, wanted, far, step) do
    case LineReader.back(fd, at, min(step, far), wanted, &met_line/2) do
      {:halt, place} -> {:parent, place}
      {:start, _missing} -> :missing
      {:more, earlier, wanted} -> look(fd, earlier, wanted, far - (at - earlier), far)
      {:error, reason} -> {:error, reason}
    end
  end

  # Only a line that names the row looked for, or can be a message, is decoded.
  defp met_line({:long, _stop}, wanted), do: {:cont, wanted}

  defp met_line({start, _stop, line}, {id, _earliest} = wanted) do
    with true <- has?(line, id) or ClaudeTranscript.said?(line),
         {:ok, row} when is_map(row) <- Jason.decode(line) do
      met(row, start, wanted)
    else
      _ -> {:cont, wanted}
    end
  end

  # A row met on the way back to the parent `id`, which stands at `place`. `earliest` is the
  # earliest message met so far: where there is one when the parent is, it was taken back.
  # What Claude Code writes beside a message names the parent in the message's place.
  defp met(%{"uuid" => id} = row, _place, {id, nil}) do
    case row do
      %{"parentUuid" => next} when is_binary(next) ->
        if beside?(row), do: {:cont, {next, nil}}, else: {:halt, nil}

      _ ->
        {:halt, nil}
    end
  end

  defp met(%{"uuid" => id}, _place, {id, earliest}), do: {:halt, earliest}

  defp met(row, place, {id, earliest}),
    do: {:cont, {id, if(ClaudeTranscript.prompt?(row), do: place, else: earliest)}}

  defp beside?(%{"isMeta" => true}), do: true
  defp beside?(%{"type" => type}) when type in ~w(attachment system), do: true
  defp beside?(_row), do: false

  @doc """
  Whether what stood before the place `at` is still said, where the file was `known` bytes
  long as that place was given and is `size` long now. What was written since is read, 64
  MiB at most, and past those nothing is known to be.
  """
  @spec holds?(:file.fd(), LineReader.place(), LineReader.place(), LineReader.place()) ::
          {:ok, boolean()} | {:error, :history_unavailable}
  def holds?(_fd, size, known, _at) when size == known, do: {:ok, true}

  def holds?(fd, size, known, at) when at <= known and known < size do
    case back(fd, size, @far, nil, &until(&1, &2, known), :refused) do
      {:halt, stop} -> {:ok, stop >= at}
      {:error, :history_unavailable} -> {:error, :history_unavailable}
      _taken_back_whole_or_too_far -> {:ok, false}
    end
  end

  def holds?(_fd, _size, _known, _at), do: {:ok, false}

  defp until({:long, stop}, nil, known) when stop > known, do: {:cont, nil}
  defp until({:long, stop}, nil, _known), do: {:halt, stop}
  defp until({start, _stop, _line}, nil, known) when start >= known, do: {:cont, nil}
  defp until({_start, stop, _line}, nil, _known), do: {:halt, stop}

  @doc """
  The rows of `rows`, in the order they were written, that are still said. `:end` are the
  last of a file: a message there whose parent is not among them may have taken back any
  of them that is a message, and what came after that one.
  """
  @spec live([map()], :whole | :end) :: [map()]
  def live(rows, reach) when is_list(rows) and reach in [:whole, :end],
    do: rows |> Enum.reverse() |> kept([], reach)

  defp kept([], kept, _reach), do: kept

  defp kept([row | before], kept, reach) do
    before =
      case parent_of(row) do
        :untold -> before
        nil -> if Enum.any?(before, &ClaudeTranscript.prompt?/1), do: [], else: before
        id -> found(before, {id, nil}, before, reach)
      end

    kept(before, [row | kept], reach)
  end

  defp found([], {_id, nil}, before, _reach), do: before
  defp found([], _wanted, before, :whole), do: before
  defp found([], _wanted, _before, :end), do: []

  defp found([row | earlier], wanted, before, reach) do
    case met(row, earlier, wanted) do
      {:cont, wanted} -> found(earlier, wanted, before, reach)
      {:halt, nil} -> before
      {:halt, place} -> place
    end
  end

  defp has?(line, text), do: :binary.match(line, text) != :nomatch
end
