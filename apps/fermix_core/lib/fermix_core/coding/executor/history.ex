defmodule FermixCore.Coding.Executor.History do
  @moduledoc """
  A session's native history, a page at a time from its newest item back.
  Without a cursor a page ends at the session's last item; inside a page
  items are in the order they ran. Claude Code's is read from the end of its
  transcript, so a page costs the same however long the session is; Codex
  reads its own thread back. This interface has no launch or approval
  actions.
  """
  alias FermixCoding.Change
  alias FermixCoding.Items
  alias FermixCore.Coding.Executor.CodexItems
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.HistoryPage
  alias FermixCore.Coding.Executor.LineReader
  alias FermixCore.Coding.Executor.Reference
  alias FermixCore.Coding.Executor.Transcript
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Segments

  # What a page reads of a transcript to fill itself.
  @page_bytes 2_097_152
  # How many steps of a Codex thread a page reads to fill itself: most of what
  # an agent does shows something, but nothing says that any of a step does.
  @page_steps 8
  # How long a line the agent is still writing can be when a tail starts.
  @unfinished 16_777_216

  @typedoc """
  Where a tail reads on from: how far the file it watches was read, with what
  the Codex thread ended at then (`t:CodexItems.mark/0`), or with the turn that
  place in a transcript is in (`turn`), a command after it nobody answered yet
  (`asked`) and whether it is inside a line past the longest a read takes
  (`line`).
  """
  @type position :: {non_neg_integer(), map() | CodexItems.mark()}
  @typedoc """
  What an anchor read that the page after it need not read again: a place in
  a transcript with the place it holds for and its turn, or a Codex thread
  with its newest step.
  """
  @type read ::
          {:turn, {LineReader.place(), LineReader.place(), String.t() | nil}}
          | {:codex, {CodexItems.thread(), CodexItems.step()}}
  @type page :: %{
          task_id: String.t(),
          items: [map()],
          next_cursor: String.t() | nil,
          turns: [%{turn_ref: String.t(), model: String.t() | nil}]
        }

  @doc """
  One page of `task`'s history. `turns` names the turns its items ran in, in
  their order, each with the model that wrote the last of its replies read
  here, which only a transcript says. `opts` holds the vendor's options,
  `reference`, `copies` and, for the first page after an anchor, `read`.
  """
  @spec page(map(), :phone | :desktop, map(), keyword()) :: {:ok, page()} | {:error, term()}
  def page(task, client, request, opts)
      when is_map(task) and client in [:phone, :desktop] and is_map(request) and is_list(opts) do
    with {:ok, task} <- reader(task, client, request["subagent"], opts),
         {:ok, from} <- cursor(task, request["cursor"]) do
      case filled(task, from, Map.get(request, "limit", 50), opts) do
        {:ok, page} -> {:ok, page}
        {:error, reason} -> unwritten(task, reason, opts)
      end
    end
  end

  # What a read needs of its session: who reads, and a helper's own ID.
  defp reader(task, client, helper, opts) do
    case Keyword.fetch(opts, :reference) do
      {:ok, ref} when is_map(ref) ->
        reader = %{reference: ref, audience: client, copies: opts[:copies], helper: helper}
        {:ok, Map.merge(task, reader)}

      _ ->
        {:error, :invalid_reference}
    end
  end

  # A session Fermix started has no native history until its first turn
  # runs: Fermix learns a Claude session's ID only once Claude Code opened
  # it, Claude Code writes the transcript once it reads the prompt, and
  # Codex reads a new thread back only once it wrote the thread's rollout.
  # Until then the page is empty with no cursor, as the page of a transcript
  # whose first line is still being written is, and the turn's live view shows
  # what follows. History there to read and not verifiable, or missing
  # anywhere else, is `history_unavailable`.
  defp unwritten(task, reason, opts) when reason in [:history_unavailable, :unwritten] do
    if pending?(task) and absent?(task, reason, opts),
      do: {:ok, %{task_id: task.task_id, items: [], next_cursor: nil, turns: []}},
      else: {:error, :history_unavailable}
  end

  defp unwritten(_task, reason, _opts), do: {:error, reason}

  # The turn a terminal's request waits in is none Fermix started.
  defp pending?(%{terminal_cards: true}), do: false

  defp pending?(%{source: "code", active_turn_id: turn, last_result: nil, helper: nil})
       when is_binary(turn),
       do: true

  defp pending?(_task), do: false

  defp absent?(%{native_id: nil}, _reason, _opts), do: true
  defp absent?(%{agent: "codex"}, reason, _opts), do: reason == :unwritten

  defp absent?(%{agent: "claude", source_path: nil} = task, _reason, opts),
    do: Transcript.absent?(task, opts)

  defp absent?(_task, _reason, _opts), do: false

  @doc "Read again only the native record that advertised this output. Never splice a revised item."
  @spec output(map(), map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def output(task, ctx, id, opts)
      when is_map(task) and is_map(ctx) and is_binary(id) and is_list(opts),
      do: again(task, ctx, id, opts, "text/plain", fn row, _ref -> output_bytes(row) end)

  @doc "The whole change of a file a step named, read again as `output/4` reads an output."
  @spec change(map(), map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def change(task, ctx, id, opts)
      when is_map(task) and is_map(ctx) and is_binary(id) and is_list(opts) do
    again(task, ctx, id, opts, "text/x-diff", fn
      row, %{"file" => n} -> change_bytes(row, Enum.at(changed(task, row), n))
      _row, _output -> nil
    end)
  end

  defp again(task, ctx, id, opts, mime, read) do
    with {:ok, %{"position" => place, "item" => item, "sha" => hash} = ref} <-
           Reference.open(ctx, id),
         {:ok, row} <- native_row(Map.put(task, :helper, ref["helper"]), place, opts),
         {^item, bytes} <- read.(row, ref),
         ^hash <- Files.sha256(bytes) do
      {:ok,
       %{
         bytes: bytes,
         native_id: task.native_id,
         sha256: hash,
         size: byte_size(bytes),
         mime: mime
       }}
    else
      _ -> {:error, :output_changed}
    end
  end

  # A transcript only grows, so a record stays where it was read; a Codex
  # item keeps its turn and its ID.
  defp native_row(%{agent: "claude", native_id: id} = task, [start, length], opts) do
    transcript(task, opts, fn fd, _size, _path ->
      with {:ok, line} <- :file.pread(fd, start, length),
           {:ok, %{"sessionId" => ^id} = row} <- Jason.decode(line),
           do: {:ok, own_row(row, task)}
    end)
  end

  defp native_row(%{agent: "codex"} = task, [_cursor, _turn, _id] = place, opts) do
    with {:ok, thread} <- CodexItems.open(task, opts),
         {:ok, %{items: [{_place, item} | _]}} <- CodexItems.from(thread, place),
         do: {:ok, item}
  end

  defp native_row(_task, _place, _opts), do: {:error, :stale_page}

  @doc """
  Where a tail on a session starts, the checked path of the file it watches
  from then on, and what was read to find it, which a page read after it
  takes as `read`. A Claude tail starts after the last whole line of the
  transcript, in the turn that place is in. A Codex tail starts at the end
  of the rollout, the file Codex appends to as each step finishes, and after
  the thread's newest item.
  """
  @spec anchor(map(), :phone | :desktop, keyword()) ::
          {:ok, position(), String.t(), read() | nil} | {:error, term()}
  def anchor(%{agent: "claude", task_id: id} = task, client, opts)
      when is_binary(id) and client in [:phone, :desktop] and is_list(opts) do
    with {:ok, task} <- reader(task, client, nil, opts),
         do: transcript(task, opts, &anchored(&1, task, &2, &3))
  end

  def anchor(%{agent: "codex", source_path: path} = task, client, opts)
      when is_binary(path) and client in [:phone, :desktop] and is_list(opts) do
    with {:ok, rollout} <- rollout(path, opts),
         {:ok, %{size: size}} <- File.lstat(rollout),
         {:ok, task} <- reader(task, client, nil, opts),
         {:ok, thread} <- CodexItems.open(task, opts),
         {:ok, step} <- CodexItems.newest(thread) do
      {:ok, {size, CodexItems.mark(thread, step)}, rollout, {:codex, {thread, step}}}
    end
  end

  def anchor(task, client, opts) when is_map(task) and is_atom(client) and is_list(opts),
    do: {:error, :history_unavailable}

  defp anchored(fd, task, size, path) do
    with {:ok, ending} <- ending(fd, size),
         {:ok, found} <- Transcript.turn_before(fd, ending, task.native_id, false) do
      turn = Segments.reference(task.task_id, found.id)
      asked = if found.asked, do: asked(record(found.asked, task), task)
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
  What a session wrote after `position`, each item as this client's
  history page shows it, and the position to read on from, which
  `anchor/3` or an earlier read gave. A Claude read is one bounded read to
  the last whole line, and a line still being written waits for the next
  read. A Codex read goes back from the newest item to the last one read.
  """
  @spec since(map(), :phone | :desktop, position(), keyword()) ::
          {:ok, [map()], position()} | {:error, term()}
  def since(%{agent: "claude"} = task, client, {offset, _} = position, opts)
      when client in [:phone, :desktop] and is_integer(offset) and offset >= 0 and is_list(opts) do
    with {:ok, task} <- reader(task, client, nil, opts),
         do: transcript(task, opts, fn fd, size, _path -> tail(fd, task, position, size) end)
  end

  # Another app-server reads a turn still running elsewhere as
  # interrupted, so a Codex read keeps a turn's items, never its status.
  def since(%{agent: "codex", source_path: path} = task, client, {offset, mark}, opts)
      when client in [:phone, :desktop] and is_integer(offset) and is_list(opts) do
    with {:ok, %{size: size}} <- File.lstat(path),
         {:ok, task} <- reader(task, client, nil, opts),
         {:ok, thread} <- CodexItems.open(task, opts),
         {:ok, new, mark} <- CodexItems.since(thread, mark) do
      {:ok, new |> Enum.reverse() |> Enum.flat_map(&codex_shown(task, &1)), {size, mark}}
    end
  end

  defp rollout(path, opts) do
    with {:ok, physical} <- Watcher.check(Watcher.source(%{vendor: "codex"}, opts), path),
         {:ok, %{type: :regular}} <- File.lstat(physical) do
      {:ok, physical}
    else
      _ -> {:error, :history_unavailable}
    end
  end

  defp tail(_fd, _task, {offset, _}, size) when offset > size, do: {:error, :stale_page}

  defp tail(fd, task, {offset, at}, size) do
    with {:ok, lines, {next, line}} <- LineReader.ahead(fd, {offset, at.line}, size) do
      {items, at} = Enum.flat_map_reduce(lines, at, &follow(record(&1, task), &2, task))
      {:ok, items, {next, %{at | line: line}}}
    end
  end

  # One line's items in the turn it stands in, and the turn after it. A
  # command opens its turn once Claude answers it, and comes again with it.
  defp follow({:lost, items, _}, at, _task), do: {items, %{at | turn: nil, asked: nil}}
  defp follow({nil, items, _}, at, _task), do: {HistoryPage.in_turn(items, at.turn), at}

  defp follow({row, items, _} = record, at, task) do
    cond do
      Transcript.reply?(row) and at.asked != nil ->
        {turn, command} = at.asked
        {HistoryPage.in_turn(command ++ items, turn), %{at | turn: turn, asked: nil}}

      Transcript.report?(row) ->
        {HistoryPage.in_turn(items, at.turn), %{at | asked: nil}}

      not Transcript.prompt?(row) ->
        {HistoryPage.in_turn(items, at.turn), at}

      Transcript.command?(row) ->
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
  defp record({:long, stop}, task), do: {:lost, [gap(task, stop, "item_too_large")], nil}

  defp record({start, stop, line}, %{native_id: id} = task) do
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
    do: {nil, project(task, row, place), nil}

  defp native(row, place, task), do: {row, project(task, row, place), Transcript.model([row])}

  defp own_row(row, %{helper: use}) when is_binary(use), do: Map.delete(row, "isSidechain")
  defp own_row(row, _task), do: row

  defp project(task, row, position) do
    place = %{copies: task.copies, dir: task.cwd}

    items =
      if task.agent == "claude",
        do: row |> Items.claude(task.audience, place) |> Enum.map(&Protocol.worded/1),
        else: Items.codex(row, task.audience, place)

    case items do
      [entry] ->
        [entry |> output_handle(task, row, position) |> change_handles(task, row, position)]

      _ ->
        items
    end
  end

  defp output_handle(entry, task, row, position) do
    case handle(task, position, output_bytes(row), %{}) do
      nil -> entry
      id -> Map.put(entry, :output_id, id)
    end
  end

  # A file a step shows only a part of opens whole. The step names its first
  # files in their order (`Change.shown/1`).
  defp change_handles(%{change: change} = entry, task, row, position) do
    files =
      for {{shown, file}, n} <- change.files |> Enum.zip(changed(task, row)) |> Enum.with_index() do
        id = if shown[:more], do: handle(task, position, change_bytes(row, file), %{file: n})
        if id, do: Map.put(shown, :file_id, id), else: shown
      end

    %{entry | change: %{change | files: files}}
  end

  defp change_handles(entry, _task, _row, _position), do: entry

  # Names a part of a native record by where it is and what it said.
  defp handle(_task, _position, nil, _part), do: nil

  defp handle(task, position, {item, bytes}, part) do
    said = %{position: position, item: item, sha: Files.sha256(bytes), helper: task.helper}
    id = Reference.issue(task.reference, Map.merge(said, part))
    if byte_size(id) <= 2048, do: id
  end

  defp changed(%{agent: "claude", cwd: dir}, row), do: Change.claude(row, dir)
  defp changed(%{agent: "codex", cwd: dir}, item), do: Change.codex(item, dir)

  defp change_bytes(_row, nil), do: nil
  defp change_bytes(%{"type" => "fileChange", "id" => id}, file), do: text(id, Change.diff(file))

  defp change_bytes(%{"message" => %{"content" => [%{"tool_use_id" => id}]}}, file),
    do: text(id, Change.diff(file))

  defp output_bytes(%{"type" => "commandExecution", "id" => id, "aggregatedOutput" => bytes}),
    do: text(id, bytes)

  defp output_bytes(
         %{
           "type" => "user",
           "message" => %{
             "content" => [
               %{"type" => "tool_result", "tool_use_id" => id, "content" => bytes}
             ]
           }
         } = row
       ) do
    unless row["isMeta"] == true or row["isSidechain"] == true, do: text(id, bytes)
  end

  defp output_bytes(_), do: nil

  defp text(id, bytes)
       when is_binary(id) and is_binary(bytes) and byte_size(bytes) in 1..1_048_576 do
    if String.valid?(bytes) and not String.contains?(bytes, <<0>>), do: {id, bytes}
  end

  defp text(_, _), do: nil

  # A cursor names the place its page ends at: in the transcript it was read
  # from (`file`), a byte offset, which writing on leaves where it is; in a
  # Codex thread, an item's place, or the cursor of the step to go on with. `part` is
  # how many of the last record's items are still to come, `answered` whether a
  # reply follows that place, and `turn` the turn it is in, once that was looked
  # for, with how far back it holds.
  defp cursor(_task, nil),
    do: {:ok, %{at: nil, part: nil, answered?: false, turn: nil, file: nil}}

  defp cursor(task, token) when is_binary(token) and byte_size(token) <= 1024 do
    scope = page_scope(task)

    with {:ok, %{"at" => at, "part" => part, "scope" => ^scope} = place} <-
           Reference.open(task.reference, token),
         true <- place?(task.agent, at) and (is_nil(part) or is_integer(part)) do
      turn = turn(place["turn"], at)
      answered? = place["answered"] == true
      {:ok, %{at: at, part: part, answered?: answered?, turn: turn, file: place["file"]}}
    else
      _ -> {:error, :stale_page}
    end
  end

  defp cursor(_, _), do: {:error, :stale_page}

  defp place?("claude", at), do: is_integer(at) and at >= 0
  defp place?("codex", [cursor]), do: is_binary(cursor)
  defp place?("codex", [_cursor, turn, id]), do: is_binary(turn) and is_binary(id)
  defp place?(_, _), do: false

  defp turn([from, ref], at) when is_integer(from), do: {from, at, ref}
  defp turn(_, _), do: nil

  defp token(_task, nil, _turn), do: {:ok, nil}

  defp token(task, {at, part, answered?}, turn) do
    turn = with {from, _until, ref} <- turn, do: [from, ref]
    place = %{at: at, part: part, answered: answered?, turn: turn}
    of = %{scope: page_scope(task), file: task[:file]}
    handle = Reference.issue(task.reference, Map.merge(place, of))

    if byte_size(handle) <= 1024, do: {:ok, handle}, else: {:error, :invalid_native_cursor}
  end

  defp page_scope(task) do
    Protocol.digest(%{
      id: task.native_id,
      task: task.task_id,
      client: task.audience,
      helper: task.helper
    })
  end

  # A Claude page names the transcript it read, so a cursor from another
  # file at the same path, one written anew, is `stale_page`.
  defp filled(%{agent: "claude"} = task, from, limit, opts) do
    transcript(task, opts, fn fd, size, path ->
      with {:ok, file} <- same_file(path, from.file),
           {:ok, at} <- within(from.at, size),
           from = %{from | at: at, turn: from.turn || known(opts[:read])},
           {:ok, page, next, turn} <- walked(fd, task, from, limit),
           do: shaped(Map.put(task, :file, file), page, next, turn)
    end)
  end

  defp filled(%{agent: "codex"} = task, from, limit, opts) do
    with {:ok, thread, step} <- codex_from(task, from.at, opts),
         {:ok, page, next} <-
           codex_page(thread, step, task, {HistoryPage.new(), from.part}, limit),
         do: shaped(task, page, next, nil)
  end

  defp filled(_, _, _, _), do: {:error, :history_unavailable}

  defp within(nil, size), do: {:ok, size}
  defp within(at, size) when at <= size, do: {:ok, at}
  defp within(_, _), do: {:error, :stale_page}

  defp known({:turn, turn}), do: turn
  defp known(nil), do: nil

  defp same_file(path, file) do
    case File.lstat(path) do
      {:ok, %{inode: inode}} ->
        id = Protocol.digest(%{path: path, inode: inode})
        if file in [nil, id], do: {:ok, id}, else: {:error, :stale_page}

      {:error, _} ->
        {:error, :history_unavailable}
    end
  end

  # Open a Claude session's own transcript, or a helper's beside it, under
  # the approved profile and hand it, with its size and checked path, to
  # one read.
  defp transcript(task, opts, read) do
    source = Transcript.source(opts)

    with {:ok, path} <- path(task, opts),
         {:ok, session} <- checked(source, path, task.native_id),
         {:ok, file} <- own(task, source, session),
         {:ok, %{type: :regular, size: size}} <- File.lstat(file),
         {:ok, io} <- :file.open(file, [:binary, :read, :raw]) do
      try do
        read.(io, size, file)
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
    with {:ok, file} <- Transcript.helper(session, id, use),
         do: checked(source, file, Path.basename(file, ".jsonl"))
  end

  defp own(_, _, session), do: {:ok, session}

  defp path(%{source_path: nil, native_id: id, cwd: cwd} = task, opts)
       when is_binary(id) and is_binary(cwd),
       do: Transcript.resolve(task, opts)

  defp path(%{source_path: path}, _) when is_binary(path), do: {:ok, path}
  defp path(_, _), do: {:error, :history_unavailable}

  # The way back through a transcript: the page it fills, where the last line
  # taken starts (`low`), whether a reply follows it that could answer a command
  # there, and how many of the first line's items are still to come (`part`).
  defp walked(fd, task, from, limit) do
    way = %{page: HistoryPage.new(), low: from.at, answered?: from.answered?, part: from.part}

    case LineReader.back(fd, from.at, @page_bytes, way, &take_line(&1, &2, task, limit)) do
      {:halt, {way, next}} -> closed(fd, task, way, next, from.turn)
      {:start, way} -> closed(fd, task, %{way | low: 0}, nil, from.turn)
      {:more, at, way} -> closed(fd, task, %{way | low: at}, {at, nil, way.answered?}, from.turn)
      {:error, reason} -> {:error, reason}
    end
  end

  # A record's last items can fill the page: its first ones open the next.
  defp take_line(line, %{answered?: after?} = way, task, limit) do
    {row, items, model} = record(line, task)
    items = if way.part, do: Enum.take(items, way.part), else: items
    {turn, answered?} = opens(row, after?, task)
    items = if turn == :none, do: HistoryPage.outside(items), else: items
    {left, page} = HistoryPage.take(way.page, items, model, limit)
    page = with {:turn, ref} <- turn, do: HistoryPage.met(page, ref), else: (_ -> page)
    way = %{way | page: page, low: start(line), answered?: answered?, part: nil}
    if left == 0, do: {:cont, way}, else: {:halt, {way, {stop(line), left, after?}}}
  end

  # The turn a row opens, nil for one inside a turn and `:none` for a command
  # nobody answered, which is in no turn and ends none.
  defp opens(:lost, _answered?, _task), do: {{:turn, nil}, false}
  defp opens(nil, answered?, _task), do: {nil, answered?}

  defp opens(row, answered?, task) do
    case Transcript.opens(row, answered?) do
      {true, answered?} -> {{:turn, turn_ref(row, task)}, answered?}
      {false, answered?} -> {if(Transcript.prompt?(row), do: :none), answered?}
    end
  end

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
           Transcript.turn_before(fd, low, task.native_id, answered?),
         do: {:ok, {from, low, Segments.reference(task.task_id, id)}}
  end

  defp codex_from(task, at, opts) do
    case {at, opts[:read]} do
      {nil, {:codex, {thread, step}}} -> {:ok, thread, step}
      _ -> codex_at(task, at, opts)
    end
  end

  defp codex_at(task, at, opts) do
    with {:ok, thread} <- CodexItems.open(task, opts),
         {:ok, step} <- codex_step(thread, at),
         do: {:ok, thread, step}
  end

  defp codex_step(thread, nil), do: CodexItems.newest(thread)
  defp codex_step(thread, [cursor]), do: CodexItems.older(thread, cursor)
  defp codex_step(thread, place), do: CodexItems.from(thread, place)

  # The way back through a Codex thread: a step at a time until the page is
  # full, the thread starts or `@page_steps` were read. Of the first item only
  # its first `part` items are still to come.
  defp codex_page(thread, step, task, filled, limit, steps \\ 1) do
    {next, page} = codex_take(step.items, task, filled, limit)

    cond do
      next ->
        {:ok, page, next}

      is_nil(step.older) ->
        {:ok, page, nil}

      steps == @page_steps or page.count >= limit ->
        {:ok, page, {[step.older], nil, false}}

      true ->
        with {:ok, step} <- CodexItems.older(thread, step.older),
             do: codex_page(thread, step, task, {page, nil}, limit, steps + 1)
    end
  end

  defp codex_take([], _task, {page, _part}, _limit), do: {nil, page}

  defp codex_take([{place, _item} = entry | older], task, {page, part}, limit) do
    shown = codex_shown(task, entry)
    shown = if part, do: Enum.take(shown, part), else: shown

    case HistoryPage.take(page, shown, nil, limit) do
      {0, page} -> codex_take(older, task, {page, nil}, limit)
      {left, page} -> {{place, left, false}, page}
    end
  end

  # One Codex item as this client's history page shows it, in its turn.
  defp codex_shown(task, {[_cursor, turn, _id] = place, item}),
    do: task |> project(item, place) |> HistoryPage.in_turn(codex_turn(task, turn))

  defp codex_turn(%{helper: use}, _) when is_binary(use), do: nil
  defp codex_turn(task, turn), do: Segments.reference(task.task_id, turn)

  defp shaped(task, page, next, turn) do
    {items, turns} = HistoryPage.shown(page)

    with {:ok, token} <- token(task, next, turn),
         do: {:ok, %{task_id: task.task_id, items: items, next_cursor: token, turns: turns}}
  end
end
