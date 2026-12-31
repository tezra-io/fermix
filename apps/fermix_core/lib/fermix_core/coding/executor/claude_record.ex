defmodule FermixCore.Coding.Executor.ClaudeRecord do
  @moduledoc """
  The record a Claude Code session writes itself, read on from a place while its CLI
  adds to it (`LineReader`): its newest rows, what came after, what the last row to name
  something says, and the turn a place is in. The file is opened for each read and closed
  again, so nothing is held between two. Rows come in the record's order. A line that is
  no JSON object is left out.
  """
  alias FermixCore.Coding.Executor.ClaudeTranscript
  alias FermixCore.Coding.Executor.LineReader

  @newest_bytes 1_048_576
  # As long as a line that `LineReader` reads whole can be.
  @longest_line 16_777_216
  # What one read goes on by: 8 MiB. The next read takes what is left.
  @windows 16
  # How far back a row is looked for, as far as the prompt that opened a turn is
  # (`ClaudeTranscript.turn_before/4`): one result can hold a picture of several MiB.
  @named_bytes 67_108_864

  @type place :: {LineReader.place(), :line | :long}
  @type read :: {:ok, [map()], place()} | {:error, :record_unreadable}

  @doc """
  The rows of the last MiB of the record's whole lines, or its last row where that is
  longer. The place after them is where a line that is still being written starts.
  """
  @spec newest(Path.t()) :: read()
  def newest(path) when is_binary(path) do
    opened(path, fn fd, size ->
      with {:ok, at, place} <- last_end(fd, size),
           {:ok, rows} <- rows_before(fd, at),
           do: {:ok, rows, place}
    end)
  end

  defp rows_before(fd, at) do
    case LineReader.back(fd, at, @newest_bytes, [], &back/2) do
      {:start, rows} -> {:ok, rows}
      {:more, _earlier, rows} -> {:ok, rows}
      {:error, reason} -> {:error, reason}
    end
  end

  defp back({:long, _stop}, rows), do: {:cont, rows}
  defp back({_start, _stop, line}, rows), do: {:cont, decoded(line) ++ rows}

  # Where the last whole line stops, and the place to read on from: there, unless the
  # line being written is already longer than any that is read whole. What is still to
  # come of that one is passed over.
  defp last_end(fd, size) do
    case LineReader.back(fd, size, @longest_line, nil, fn event, nil -> {:halt, stop(event)} end) do
      {:halt, stop} -> {:ok, stop, {stop, :line}}
      {:start, nil} -> {:ok, 0, {0, :line}}
      {:more, at, nil} -> {:ok, at, {size, :long}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp stop({:long, stop}), do: stop
  defp stop({_start, stop, _line}), do: stop

  @doc "The rows written since `place`, and the place after them."
  @spec since(Path.t(), place()) :: read()
  def since(path, {at, _state} = place) when is_binary(path) and is_integer(at) do
    opened(path, fn
      _fd, size when size < at -> {:error, :cut_shorter}
      fd, size -> ahead(fd, place, size, [], @windows)
    end)
  end

  defp ahead(_fd, place, _size, read, 0), do: {:ok, Enum.concat(Enum.reverse(read)), place}

  defp ahead(fd, place, size, read, left) do
    case LineReader.ahead(fd, place, size) do
      {:ok, _none, ^place} -> ahead(fd, place, size, read, 0)
      {:ok, events, next} -> ahead(fd, next, size, [rows(events) | read], left - 1)
      {:error, reason} -> {:error, reason}
    end
  end

  defp rows(events),
    do: Enum.flat_map(events, fn event -> decoded(elem(event, tuple_size(event) - 1)) end)

  @doc """
  What `said` tells of the last row before `place` that it tells something of, nil for
  none. It is asked only of rows with `name` in quotes among their bytes, so that a long
  record is looked through without being decoded. No further back than 64 MiB. A line of
  16 MiB or more, which `LineReader` does not read, is passed over.
  """
  @spec latest(Path.t(), place(), String.t(), (map() -> term() | nil)) ::
          {:ok, term() | nil} | {:error, :record_unreadable}
  def latest(path, {at, _state}, name, said)
      when is_binary(path) and is_integer(at) and is_binary(name) and is_function(said, 1) do
    quoted = Jason.encode!(name)

    opened(path, fn fd, _size ->
      looked_for(fd, at, @named_bytes, &named(&1, &2, quoted, said))
    end)
  end

  # A read back ends in a line that is too long for it, and the next goes on from there.
  # Each such line takes 16 MiB of what is `left`, so there are four at most.
  defp looked_for(_fd, _at, left, _named) when left <= 0, do: {:ok, nil}

  defp looked_for(fd, at, left, named) do
    case LineReader.back(fd, at, left, nil, named) do
      {:halt, told} -> {:ok, told}
      {:more, earlier, :long} -> looked_for(fd, earlier, left - (at - earlier), named)
      {:more, _earlier, nil} -> {:ok, nil}
      {:start, _none} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp named({:long, _stop}, nil, _quoted, _said), do: {:cont, :long}

  defp named({_start, _stop, line}, nil, quoted, said) do
    rows = if :binary.match(line, quoted) == :nomatch, do: [], else: decoded(line)

    case Enum.find_value(rows, said) do
      nil -> {:cont, nil}
      told -> {:halt, told}
    end
  end

  @doc "The turn `place` is in: the ID of the prompt that opened it, nil when none is found."
  @spec turn(Path.t(), place(), String.t()) ::
          {:ok, String.t() | nil} | {:error, :record_unreadable}
  def turn(path, {at, _state}, session)
      when is_binary(path) and is_integer(at) and is_binary(session) do
    opened(path, fn fd, _size ->
      with {:ok, turn} <- ClaudeTranscript.turn_before(fd, at, session, false), do: {:ok, turn.id}
    end)
  end

  defp decoded(line) when is_binary(line) do
    case Jason.decode(line) do
      {:ok, row} when is_map(row) -> [row]
      _other -> []
    end
  end

  defp decoded(_place_after_a_long_line), do: []

  defp opened(path, read) do
    with {:ok, fd} <- :file.open(path, [:read, :binary, :raw]) do
      try do
        with {:ok, size} <- :file.position(fd, :eof), do: read.(fd, size)
      after
        :ok = :file.close(fd)
      end
    end
    |> readable()
  end

  defp readable({:error, _reason}), do: {:error, :record_unreadable}
  defp readable(read), do: read
end
