defmodule FermixCore.Coding.Executor.ClaudeHistory do
  @moduledoc """
  A Claude Code session's history (`FermixCore.Coding.Harness`), read from the end of its
  transcript, so a page costs the same however long the session is. A place in it is a
  byte offset, which writing on leaves where it is, in the transcript it was read from:
  one from another file at the same path, one written anew, is `:stale_page`. What its
  owner took back is no history any more (`ClaudeBranch`): no page shows it, and a place in
  it is stale, as a tail is that showed any of it.
  """
  alias FermixCoding.Claude.Items
  alias FermixCoding.Claude.PeerMessage
  alias FermixCore.Coding.Executor.ClaudeBranch
  alias FermixCore.Coding.Executor.ClaudeTranscript
  alias FermixCore.Coding.Executor.HistoryPage
  alias FermixCore.Coding.Executor.HistoryRecord
  alias FermixCore.Coding.Executor.LineReader
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Segments

  # What a page reads of a transcript to fill itself.
  @page_bytes 2_097_152
  # How long a line the agent is still writing can be when a tail starts.
  @unfinished 16_777_216

  @typedoc """
  What a tail knows at the end of what it read: the turn that place is in (`turn`), a
  command after it nobody answered yet (`asked`), and whether it is inside a line past the
  longest a read takes (`line`).
  """
  @type mark :: %{turn: String.t() | nil, asked: tuple() | nil, line: atom()}
  @typedoc "The turn a place is in, with the place that holds for and where it was found."
  @type found :: {LineReader.place(), LineReader.place(), String.t() | nil}

  @doc """
  The page that ends at `from`. A place says how many of its record's items are still to
  come (`part`), whether a reply follows it (`answered`), the turn it is in, once that
  was looked for, with how far back it holds (`turn`), and how long the transcript was
  (`known`). Claude Code writes the transcript
  once it reads the first prompt, so a session with none on this computer is `:unwritten`.
  """
  @spec page(map(), map() | nil, pos_integer(), keyword()) ::
          {:ok, HistoryPage.t(), map() | nil} | {:error, term()}
  def page(task, from, limit, opts) do
    with {:ok, from} <- place(from) do
      case transcript(task, opts, &filled(&1, &2, &3, &4, from, limit, opts)) do
        {:error, :history_unavailable} -> {:error, missing(task, opts)}
        answer -> answer
      end
    end
  end

  defp place(nil),
    do: {:ok, %{at: nil, part: nil, answered?: false, turn: nil, file: nil, known: nil}}

  defp place(%{"at" => at, "part" => part, "known" => known} = from)
       when is_integer(at) and at >= 0 and (is_nil(part) or is_integer(part)) and
              is_integer(known) do
    turn = turn(from["turn"], at)
    answered? = from["answered"] == true
    place = %{at: at, part: part, answered?: answered?, turn: turn}
    {:ok, Map.merge(place, %{file: from["file"], known: known})}
  end

  defp place(_another), do: {:error, :stale_page}

  defp turn([from, ref], at) when is_integer(from), do: {from, at, ref}
  defp turn(_, _), do: nil

  defp missing(%{source_path: nil, native_id: id} = task, opts) when is_binary(id),
    do: if(ClaudeTranscript.absent?(task, opts), do: :unwritten, else: :history_unavailable)

  defp missing(_task, _opts), do: :history_unavailable

  defp filled(fd, size, path, task, from, limit, opts) do
    with {:ok, file} <- same_file(path, from.file),
         {:ok, at} <- within(fd, from, size),
         from = %{from | at: at, turn: from.turn || known(opts[:read])},
         {:ok, page, next, turn} <- walked(fd, task, from, limit),
         do: {:ok, page, next(next, turn, file, size)}
  end

  defp known({:turn, found}), do: found
  defp known(nil), do: nil

  defp next(nil, _turn, _file, _size), do: nil

  defp next({at, part, answered?}, turn, file, size) do
    turn = with {from, _until, ref} <- turn, do: [from, ref]
    %{at: at, part: part, answered: answered?, turn: turn, file: file, known: size}
  end

  defp within(_fd, %{at: nil}, size), do: {:ok, size}

  defp within(fd, %{at: at, known: known}, size) do
    with {:ok, held?} <- ClaudeBranch.holds?(fd, size, known, at),
         do: if(held?, do: {:ok, at}, else: {:error, :stale_page})
  end

  defp same_file(path, file) do
    case File.lstat(path) do
      {:ok, %{inode: inode}} ->
        id = Protocol.digest(%{path: path, inode: inode})
        if file in [nil, id], do: {:ok, id}, else: {:error, :stale_page}

      {:error, _} ->
        {:error, :history_unavailable}
    end
  end

  @doc "Where a tail starts: after the last whole line, in the turn that place is in."
  @spec anchor(map(), keyword()) ::
          {:ok, {LineReader.place(), mark()}, String.t(), {:turn, found()} | nil}
          | {:error, term()}
  def anchor(task, opts), do: transcript(task, opts, &anchored(&1, &4, &2, &3))

  defp anchored(fd, task, size, path) do
    with {:ok, ending} <- ending(fd, size),
         {:ok, found} <- ClaudeTranscript.turn_before(fd, ending, task.native_id, false) do
      turn = Segments.reference(task.task_id, found.id)
      asked = if found.asked, do: asked(taken(found.asked, task), task)
      # What is read after a command nobody answered yet can answer it, so the
      # turn found holds for a later page only without one.
      read = if is_nil(asked), do: {:turn, {found.from, ending, turn}}
      {:ok, {ending, %{turn: turn, asked: asked, line: :line}}, path, read}
    end
  end

  # After the last newline.
  defp ending(fd, size) do
    case LineReader.back(fd, size, @unfinished, 0, fn line, _ -> {:halt, stop(line)} end) do
      {:halt, stop} -> {:ok, stop}
      {:start, _} -> {:ok, 0}
      {:more, _, _} -> {:error, :item_too_large}
      {:error, reason} -> {:error, reason}
    end
  end

  defp stop({:long, stop}), do: stop
  defp stop({_start, stop, _line}), do: stop

  @doc """
  What the session wrote after `position`: one bounded read to the last whole line. A line
  still being written waits for the next one. Where a message there takes back what was
  written before it, what was shown of that is no history any more: `:stale_page`.
  """
  @spec since(map(), {LineReader.place(), mark()}, keyword()) ::
          {:ok, [map()], {LineReader.place(), mark()}} | {:error, term()}
  def since(task, {offset, _mark} = position, opts) when is_integer(offset) and offset >= 0,
    do: transcript(task, opts, fn fd, size, _path, task -> tail(fd, task, position, size) end)

  @doc "The record a page read at `place`. A transcript only grows, so it stays there."
  @spec record(map(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def record(%{native_id: id} = task, [start, length], opts)
      when is_integer(start) and is_integer(length) do
    transcript(task, opts, fn fd, _size, _path, task ->
      with {:ok, line} <- :file.pread(fd, start, length),
           {:ok, %{"sessionId" => ^id} = row} <- Jason.decode(line),
           do: {:ok, own_row(row, task)}
    end)
  end

  def record(_task, _place, _opts), do: {:error, :stale_page}

  defp tail(_fd, _task, {offset, _}, size) when offset > size, do: {:error, :stale_page}

  defp tail(fd, task, {offset, at}, size) do
    with {:ok, lines, {next, line}} <- LineReader.ahead(fd, {offset, at.line}, size),
         :ok <- added(fd, lines) do
      {items, at} = Enum.flat_map_reduce(lines, at, &follow(taken(&1, task), &2, task))
      {:ok, items, {next, %{at | line: line}}}
    end
  end

  defp added(fd, lines) do
    Enum.reduce_while(lines, :ok, fn line, :ok ->
      case ClaudeBranch.takes_back?(fd, line) do
        {:ok, false} -> {:cont, :ok}
        {:ok, true} -> {:halt, {:error, :stale_page}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # One line's items in the turn it stands in, and the turn after it. A
  # command opens its turn once Claude answers it, and comes again with it.
  defp follow({:lost, items, _}, at, _task), do: {items, %{at | turn: nil, asked: nil}}
  defp follow({nil, items, _}, at, _task), do: {HistoryPage.in_turn(items, at.turn), at}

  defp follow({row, items, _} = record, at, task) do
    cond do
      ClaudeTranscript.reply?(row) and at.asked != nil ->
        {turn, command} = at.asked
        {HistoryPage.in_turn(command ++ items, turn), %{at | turn: turn, asked: nil}}

      ClaudeTranscript.report?(row) ->
        {HistoryPage.in_turn(items, at.turn), %{at | asked: nil}}

      Items.printed?(row) ->
        {items, at}

      not ClaudeTranscript.prompt?(row) ->
        {HistoryPage.in_turn(items, at.turn), at}

      ClaudeTranscript.command?(row) ->
        {items, %{at | asked: asked(record, task)}}

      true ->
        turn = turn_ref(row, task)
        {HistoryPage.in_turn(items, turn), %{at | turn: turn, asked: nil}}
    end
  end

  defp asked({row, items, _}, task), do: {turn_ref(row, task), items}
  defp turn_ref(row, task), do: Segments.reference(task.task_id, row["uuid"])

  # What one line of a transcript says: its row, or `:lost` when no read can
  # take it, and nil for one that is not the session's or has no turn; its
  # items; and the model that wrote it.
  defp taken({:long, stop}, task), do: {:lost, [gap(task, stop, "item_too_large")], nil}

  defp taken({start, stop, line}, %{native_id: id} = task) do
    case Jason.decode(line) do
      {:ok, %{"sessionId" => ^id} = row} ->
        native(own_row(row, task), [start, stop - start], task)

      {:ok, _row} ->
        {nil, [], nil}

      {:error, _reason} ->
        {:lost, [gap(task, stop, "invalid_record")], nil}
    end
  end

  # A gap is an item like any other: its ID names where its line ends in the
  # session's transcript, the same on every read.
  defp gap(task, stop, reason),
    do: %{
      kind: "gap",
      reason: reason,
      item_id: Protocol.digest(%{task: task.task_id, gap: stop})
    }

  # A helper's rows are its own line, outside its session's turns.
  defp native(row, place, %{helper: use} = task) when is_binary(use),
    do: {nil, HistoryRecord.items(task, row, place), nil}

  defp native(row, place, task),
    do: {row, HistoryRecord.items(task, row, place), ClaudeTranscript.model([row])}

  defp own_row(row, %{helper: use} = task) when is_binary(use),
    do: row |> Map.delete("isSidechain") |> reported(task)

  defp own_row(row, task), do: reported(row, task)

  # Claude Code says whose report it writes by the helper's ID, so the task
  # the helper was given is read from the file it keeps of that helper.
  defp reported(%{"origin" => %{} = origin} = row, task),
    do: %{row | "origin" => for_task(origin, task)}

  defp reported(%{"attachment" => %{"origin" => %{} = origin} = read} = row, task),
    do: %{row | "attachment" => %{read | "origin" => for_task(origin, task)}}

  defp reported(row, _task), do: row

  defp for_task(origin, %{session: session, native_id: id}) do
    case PeerMessage.helper(origin) do
      nil -> origin
      helper -> PeerMessage.for_task(origin, ClaudeTranscript.helper_task(session, id, helper))
    end
  end

  # Open a Claude session's own transcript, or a helper's beside it, under
  # the approved profile and hand it, with its size and checked path, to
  # one read, and the task with the path of its own transcript (`session`).
  defp transcript(task, opts, read) do
    source = ClaudeTranscript.source(opts)

    with {:ok, path} <- path(task, opts),
         {:ok, session} <- checked(source, path, task.native_id),
         {:ok, file} <- own(task, source, session),
         {:ok, %{type: :regular, size: size}} <- File.lstat(file),
         {:ok, io} <- :file.open(file, [:binary, :read, :raw]) do
      try do
        read.(io, size, file, Map.put(task, :session, session))
      after
        :ok = :file.close(io)
      end
    else
      _ -> {:error, :history_unavailable}
    end
  end

  defp checked(source, path, name) do
    with {:ok, %{type: :regular}} <- File.lstat(path),
         {:ok, physical} <- Watcher.check(source, path),
         true <- Path.basename(physical, ".jsonl") == name do
      {:ok, physical}
    else
      _ -> {:error, :history_unavailable}
    end
  end

  defp own(%{helper: use, native_id: id}, source, session) when is_binary(use) do
    with {:ok, file} <- ClaudeTranscript.helper(session, id, use),
         do: checked(source, file, Path.basename(file, ".jsonl"))
  end

  defp own(_, _, session), do: {:ok, session}

  defp path(%{source_path: nil, native_id: id, cwd: cwd} = task, opts)
       when is_binary(id) and is_binary(cwd),
       do: ClaudeTranscript.resolve(task, opts)

  defp path(%{source_path: path}, _) when is_binary(path), do: {:ok, path}
  defp path(_, _), do: {:error, :history_unavailable}

  # The way back through a transcript: the page it fills, where the last line
  # taken starts (`low`), whether a reply follows it that could answer a command
  # there, and how many of the first line's items are still to come (`part`).
  defp walked(fd, task, from, limit) do
    way = %{page: HistoryPage.new(), low: from.at, answered?: from.answered?, part: from.part}

    case ClaudeBranch.back(fd, from.at, @page_bytes, way, &take_line(&1, &2, task, limit)) do
      {:halt, {way, next}} -> closed(fd, task, way, next, from.turn)
      {:start, way} -> closed(fd, task, %{way | low: 0}, nil, from.turn)
      {:more, at, way} -> closed(fd, task, %{way | low: at}, {at, nil, way.answered?}, from.turn)
      {:error, reason} -> {:error, reason}
    end
  end

  # A record's last items can fill the page: its first ones open the next.
  defp take_line(line, %{answered?: after?} = way, task, limit) do
    {row, items, model} = taken(line, task)
    items = if way.part, do: Enum.take(items, way.part), else: items
    {turn, answered?} = opens(row, after?, task)
    items = if turn == :none, do: HistoryPage.outside(items), else: items
    {left, page} = HistoryPage.take(way.page, items, model, limit)
    page = with {:turn, ref} <- turn, do: HistoryPage.met(page, ref), else: (_ -> page)
    way = %{way | page: page, low: start(line), answered?: answered?, part: nil}
    if left == 0, do: {:cont, way}, else: {:halt, {way, {stop(line), left, after?}}}
  end

  # The turn a row opens, nil for one inside a turn and `:none` for a command
  # nobody answered and for what one printed, which are in no turn and end none.
  defp opens(:lost, _answered?, _task), do: {{:turn, nil}, false}
  defp opens(nil, answered?, _task), do: {nil, answered?}

  defp opens(row, answered?, task) do
    case ClaudeTranscript.opens(row, answered?) do
      {true, answered?} -> {{:turn, turn_ref(row, task)}, answered?}
      {false, answered?} -> {if(aside?(row), do: :none), answered?}
    end
  end

  defp aside?(row), do: ClaudeTranscript.prompt?(row) or Items.printed?(row)

  defp start({:long, stop}), do: stop
  defp start({start, _stop, _line}), do: start

  defp closed(fd, task, way, next, known) do
    with {:ok, turn} <- turn_at(fd, task, way, known) do
      ref = with {_from, _until, ref} <- turn, do: ref
      {:ok, HistoryPage.met(way.page, ref), next, turn}
    end
  end

  # The turn the page's oldest line is in: the one an earlier search found,
  # while no line it did not cover lies between, or a new search's. A page
  # whose items all have theirs looks for none, and a helper has none.
  defp turn_at(_fd, %{helper: use}, _page, _known) when is_binary(use), do: {:ok, nil}

  defp turn_at(_fd, _task, %{low: low}, {from, until, _ref} = known)
       when from <= low and low <= until,
       do: {:ok, known}

  defp turn_at(_fd, _task, %{page: %{open: []}}, _known), do: {:ok, nil}

  defp turn_at(fd, task, %{low: low, answered?: answered?}, _known) do
    with {:ok, %{from: from, id: id}} <-
           ClaudeTranscript.turn_before(fd, low, task.native_id, answered?),
         do: {:ok, {from, low, Segments.reference(task.task_id, id)}}
  end
end
