defmodule FermixCore.Coding.Executor.ClaudeTranscript do
  @moduledoc """
  Bounded Claude transcript headers. A transcript of up to 128 KiB is read
  whole, a longer one as its first and last 64 KiB, which are independent
  windows. A session's title is the one its transcript names, the owner's
  before the one Claude Code made. One that names none offers its first
  prompt's (`Title`), never read from the last window, so a later prompt is
  never taken for the first. Its folder is the one its first record names, read
  on past the first window when a picture there is longer: a later record names
  wherever a command's `cd` had moved to. Its latest turn is the last one
  opened in the last window (`opens/2`): a turn that wrote more than that hides
  its own prompt, and then none is named, never an earlier one. A prompt its owner
  took back (`ClaudeBranch`) is neither the first nor the last, as far as the
  window it is in tells of that.
  """
  alias FermixCoding.Claude.Items
  alias FermixCoding.Claude.PeerMessage
  alias FermixCoding.SessionMessage
  alias FermixCore.Coding.Executor.ClaudeBranch
  alias FermixCore.Coding.Executor.LineReader
  alias FermixCore.Coding.Executor.SessionFile
  alias FermixCore.Coding.Executor.Title
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.RawFile
  alias FermixCore.Sandbox.PathPolicy
  @window 65_536
  # How far past the first window the folder is looked for, in windows: 32 MiB,
  # more than the pictures of one message.
  @opening_windows 512
  # How far back the prompt that opened a turn is looked for: a turn longer
  # than 64 MiB is one in hundreds of the longest sessions'.
  @turn_bytes 67_108_864
  @helper_meta ~r/\Aagent-(a[0-9a-f]{16})\.meta\.json\z/

  @doc "Resolve an exact native session during the window before discovery has stored its path."
  @spec resolve(map(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  def resolve(%{native_id: id, cwd: cwd} = task, opts)
      when is_binary(id) and is_binary(cwd) and is_list(opts) do
    source = source(opts)

    with true <- SessionFile.name?(id <> ".jsonl"),
         {:ok, path} <- location(source, task[:source_path], id),
         {:ok, physical} <- Watcher.check(source, path),
         {:ok, %{native_id: ^id, cwd: recorded}} <- header(physical),
         {:ok, canonical} <- PathPolicy.resolve_links(recorded),
         {:ok, ^canonical} <- PathPolicy.resolve_links(cwd) do
      {:ok, physical}
    else
      _ -> {:error, :history_unavailable}
    end
  end

  defp location(_, path, _) when is_binary(path), do: {:ok, path}

  defp location(source, nil, id) do
    with {:ok, dirs} when length(dirs) <= 2048 <- RawFile.ls(source.dir) do
      matches =
        for dir <- dirs,
            path = Path.join([source.dir, dir, id <> ".jsonl"]),
            {:ok, %{type: :regular}} <- [RawFile.lstat(path)],
            do: path

      case matches do
        [path] -> {:ok, path}
        _ -> {:error, :missing_or_ambiguous}
      end
    else
      _unreadable_or_too_many -> {:error, :missing_or_ambiguous}
    end
  end

  @doc """
  Whether Claude Code has yet to write a session's transcript: nothing of
  any kind bears its name in a project folder of the approved profile, or
  the profile has no project folders yet. Any other answer, more folders
  than `resolve/2` looks through among them, is that it may be there.
  """
  @spec absent?(map(), keyword()) :: boolean()
  def absent?(%{native_id: id}, opts) when is_binary(id) and is_list(opts) do
    source = source(opts)
    name = id <> ".jsonl"

    with true <- SessionFile.name?(name),
         {:ok, dirs} when length(dirs) <= 2048 <- projects(source.dir) do
      Enum.all?(dirs, &missing?(Path.join([source.dir, &1, name])))
    else
      _ -> false
    end
  end

  defp projects(dir) do
    case RawFile.ls(dir) do
      {:error, :enoent} -> {:ok, []}
      listed -> listed
    end
  end

  defp missing?(path),
    do: match?({:error, reason} when reason in [:enoent, :enotdir], RawFile.lstat(path))

  @spec source(keyword()) :: map()
  def source(opts) when is_list(opts), do: Watcher.source(%{vendor: "claude"}, opts)

  @spec header(String.t()) :: {:ok, map()} | {:error, term()}
  def header(path) when is_binary(path) do
    with true <- SessionFile.name?(Path.basename(path)),
         {:ok, %{type: :regular} = stat} <- File.lstat(path, time: :posix),
         {:ok, fd} <- :file.open(path, [:read, :binary, :raw]) do
      try do
        read(fd, stat, path)
      after
        :ok = :file.close(fd)
      end
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_transcript}
    end
  end

  defp read(fd, stat, path) do
    with {:ok, head, tail, n} <- windows(fd, stat.size),
         {:ok, opening, rows, ending} <- parse(head, tail),
         :ok <- identity(path, rows),
         {:ok, folder, more} <- folder(fd, head, opening, stat.size),
         {:ok, meta} <- metadata(path, opening, rows, folder, stat) do
      last = Enum.reverse(ending)
      reach = if tail == :whole, do: :whole, else: :end
      said = ending |> ClaudeBranch.live(reach) |> Enum.reverse()
      turn = last_turn(said, Path.basename(path, ".jsonl"))

      seen = %{
        native_turn: turn,
        turn_model: turn_model(said, turn),
        updated_at: active_at(last, stat.mtime),
        written_at: stat.mtime,
        read_bytes: n + more
      }

      {:ok, Map.merge(meta, seen)}
    end
  end

  # The folder the session opened in and the bytes read past the first window
  # to find it, or no folder when no record names one yet.
  defp folder(fd, head, opening, size) do
    case named(opening) do
      nil -> folder_past(fd, consumed(head), size, 0, @opening_windows)
      folder -> {:ok, folder, 0}
    end
  end

  defp folder_past(_fd, at, size, read, left) when at >= size or left == 0, do: {:ok, nil, read}

  # A window inside a long record holds no whole line, and the one its end is
  # in begins with a piece of it, which is no JSON.
  defp folder_past(fd, at, size, read, left) do
    with {:ok, data} <- read_at(fd, at, min(@window, size - at)) do
      lines = complete(data)
      read = read + byte_size(data)
      next = if lines == [], do: byte_size(data), else: consumed(lines)

      case named(records(lines)) do
        nil -> folder_past(fd, at + next, size, read, left - 1)
        folder -> {:ok, folder, read}
      end
    end
  end

  defp named(rows), do: Enum.find_value(rows, & &1["cwd"])
  defp consumed(lines), do: Enum.sum_by(lines, &(byte_size(&1) + 1))

  defp windows(fd, n) when n <= 2 * @window do
    with {:ok, data} <- read_at(fd, 0, n), do: {:ok, complete(data), :whole, n}
  end

  defp windows(fd, n) do
    with {:ok, head} <- read_at(fd, 0, @window),
         {:ok, tail} <- read_at(fd, n - @window, @window) do
      {:ok, complete(head), Enum.drop(complete(tail), 1), 2 * @window}
    end
  end

  defp read_at(fd, offset, size) do
    case :file.pread(fd, offset, size) do
      {:ok, data} when byte_size(data) == size -> {:ok, data}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :partial}
    end
  end

  defp complete(bytes), do: bytes |> :binary.split("\n", [:global]) |> Enum.drop(-1)

  # The rows of the first window, or of a transcript read whole, then every
  # row read, then the rows of the last window.
  defp parse([], tail) when tail in [[], :whole], do: {:error, :partial}

  defp parse(head, tail) do
    opening = records(head)
    ending = if tail == :whole, do: opening, else: records(tail)
    rows = if tail == :whole, do: ending, else: opening ++ ending
    if rows == [], do: {:error, :invalid_transcript}, else: {:ok, opening, rows, ending}
  end

  defp records(lines),
    do: for(line <- lines, {:ok, row} <- [Jason.decode(line)], is_map(row), do: row)

  defp identity(path, rows) do
    id = Path.basename(path, ".jsonl")

    case Enum.find_value(rows, & &1["sessionId"]) do
      ^id -> :ok
      nil -> {:error, :partial}
      _ -> {:error, :session_mismatch}
    end
  end

  @doc """
  A message the agent was sent: the owner's, a command among them, or another
  session's, never a tool's reply or an internal record.
  """
  @spec prompt?(term()) :: boolean()
  def prompt?(%{"isSidechain" => true}), do: false

  # Claude Code marks another session's message as a record of its own, though
  # the agent answers it as it does the owner's. One read while a turn ran is
  # no row of this type.
  def prompt?(%{"type" => "user", "origin" => %{"kind" => "peer"} = origin}),
    do: PeerMessage.read(origin) != :error

  def prompt?(%{"isMeta" => true}), do: false
  def prompt?(%{"isCompactSummary" => true}), do: false
  def prompt?(%{"origin" => %{"kind" => "task-notification"}}), do: false

  def prompt?(%{"type" => "user", "message" => %{"content" => text}}) when is_binary(text),
    do: Items.typed(text) != nil

  def prompt?(%{"type" => "user", "message" => %{"content" => [%{"type" => "text"} | _] = body}}),
    do: Enum.any?(body, &(Items.typed(&1) != nil))

  # Fermix's driver sends a turn's pictures before its words.
  def prompt?(%{"type" => "user", "message" => %{"content" => [%{"type" => "image"} | _]}} = row) do
    words = &Enum.drop_while(&1, fn block -> match?(%{"type" => "image"}, block) end)
    row |> update_in(["message", "content"], words) |> prompt?()
  end

  def prompt?(_), do: false

  @doc """
  Whether `row` opens a turn, met on the way back through a transcript, and
  whether a command met before it was answered. A prompt opens one. A command
  opens one only when Claude answered it: `answered?` says that a reply was
  met since the last row one could answer. A command nobody answered, such as
  one that only sets a model, leaves the turn it was run in as it was.
  """
  @spec opens(map(), boolean()) :: {boolean(), boolean()}
  def opens(row, answered?) when is_map(row) and is_boolean(answered?) do
    cond do
      reply?(row) -> {false, true}
      report?(row) -> {false, false}
      not prompt?(row) -> {false, answered?}
      command?(row) -> {answered?, false}
      true -> {true, false}
    end
  end

  @doc "Whether Claude answers in `row`, with an error of the API's too, never Claude Code itself."
  @spec reply?(map()) :: boolean()
  def reply?(%{"isSidechain" => true}), do: false
  def reply?(%{"type" => "assistant", "isApiErrorMessage" => true}), do: true
  def reply?(%{"type" => "assistant"} = row), do: not Items.synthetic?(row)
  def reply?(_row), do: false

  @doc "Whether `row` is a helper's report, which Claude answers in the turn that started it."
  @spec report?(map()) :: boolean()
  def report?(row), do: match?(%{"origin" => %{"kind" => "task-notification"}}, row)

  @doc "Whether `row`, a prompt, is a command."
  @spec command?(map()) :: boolean()
  def command?(%{"message" => %{"content" => body}}),
    do: body |> List.wrap() |> Enum.any?(&Items.command?/1)

  @doc "The ID of the newest turn opened in `rows`, newest first, nil when none of them opens one."
  @spec latest_turn([map()]) :: String.t() | nil
  def latest_turn(rows) when is_list(rows) do
    Enum.reduce_while(rows, false, fn row, answered? ->
      case opens(row, answered?) do
        {true, _} when is_map_key(row, "uuid") -> {:halt, row["uuid"]}
        {_, answered?} -> {:cont, answered?}
      end
    end)
    |> then(&if is_binary(&1), do: &1)
  end

  @typedoc """
  The turn a place is in: the ID of the prompt that opened it, and `from`,
  how far back that holds. `asked` is a command after it, the last thing the
  transcript holds before the place, which a reply can still answer.
  """
  @type turn :: %{from: LineReader.place(), id: String.t() | nil, asked: LineReader.line() | nil}

  @doc """
  The turn a place in session `id`'s transcript is in, never one that was taken back
  (`ClaudeBranch`). `answered?` is what `opens/2` said of the row after it, false at
  the end. The turn has no ID past a line no read can take, which can have opened one,
  at the start of the file and after 64 MiB.
  """
  @spec turn_before(:file.fd(), LineReader.place(), String.t(), boolean()) ::
          {:ok, turn()} | {:error, :history_unavailable}
  def turn_before(fd, at, id, answered?)
      when is_integer(at) and at >= 0 and is_binary(id) and is_boolean(answered?) do
    seen = %{answered?: answered?, asked: nil, open?: not answered?}

    case ClaudeBranch.back(fd, at, @turn_bytes, seen, &look(&1, &2, id)) do
      {:halt, turn} -> {:ok, turn}
      {:start, seen} -> {:ok, %{from: 0, id: nil, asked: seen.asked}}
      {:more, place, seen} -> {:ok, %{from: place, id: nil, asked: seen.asked}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp look({:long, stop}, seen, _id), do: {:halt, %{from: stop, id: nil, asked: seen.asked}}

  # Only a line that can open a turn, or answer a command, is decoded. The
  # rest of a long turn, its results above all, is told by its bytes, and need
  # only look like a record.
  defp look({start, _stop, line} = place, seen, id) do
    cond do
      said?(line) or (not seen.answered? and answer?(line)) ->
        looked(Jason.decode(line), place, seen, id)

      record?(line) ->
        {:cont, seen}

      true ->
        {:halt, %{from: start, id: nil, asked: seen.asked}}
    end
  end

  defp looked({:ok, %{"sessionId" => id} = row}, {start, _stop, _line} = place, seen, id) do
    {opens?, answered?} = opens(row, seen.answered?)
    asked = if seen.open? and prompt?(row) and not opens?, do: place, else: seen.asked
    met? = prompt?(row) or reply?(row) or report?(row)

    if opens?,
      do: {:halt, %{from: start, id: row["uuid"], asked: seen.asked}},
      else: {:cont, %{answered?: answered?, asked: asked, open?: seen.open? and not met?}}
  end

  defp looked({:ok, _row}, _place, seen, _id), do: {:cont, seen}

  defp looked({:error, _reason}, {start, _stop, _line}, seen, _id),
    do: {:halt, %{from: start, id: nil, asked: seen.asked}}

  @doc "Whether `line` may be a prompt (`prompt?/1`), told by its bytes without decoding it."
  @spec said?(binary()) :: boolean()
  def said?(line) when is_binary(line) do
    has?(line, ~s("user")) and
      (has?(line, ~s("text")) or not has?(line, ~s("type":"tool_result")))
  end

  defp answer?(line), do: has?(line, ~s("assistant"))
  defp has?(line, text), do: :binary.match(line, text) != :nomatch
  defp record?(line), do: String.starts_with?(line, "{") and String.ends_with?(line, "}")

  @doc """
  A helper's own transcript beside its session's. Claude Code keeps each in
  `<session>/subagents/agent-<id>.jsonl`, with a meta file naming the call
  that started it; exactly one must name the call.
  """
  @spec helper(String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, :history_unavailable}
  def helper(session, id, use) when is_binary(session) and is_binary(id) and is_binary(use) do
    dir = Path.join([Path.dirname(session), id, "subagents"])

    with {:ok, names} when length(names) <= 1024 <- File.ls(dir),
         [agent] <-
           for(
             name <- names,
             [agent] <- [Regex.run(@helper_meta, name, capture: :all_but_first)],
             started?(Path.join(dir, name), use),
             do: agent
           ) do
      {:ok, Path.join(dir, "agent-#{agent}.jsonl")}
    else
      _ -> {:error, :history_unavailable}
    end
  end

  defp started?(meta, use), do: match?({:ok, %{"toolUseId" => ^use}}, about(meta))

  @doc "The task that session `id` gave its helper `agent`, nil where Claude Code keeps none."
  @spec helper_task(String.t(), String.t(), String.t()) :: String.t() | nil
  def helper_task(session, id, agent)
      when is_binary(session) and is_binary(id) and is_binary(agent) do
    name = "agent-#{agent}.meta.json"

    with true <- Regex.match?(@helper_meta, name),
         path = Path.join([Path.dirname(session), id, "subagents", name]),
         {:ok, %{"description" => task}} when is_binary(task) <- about(path) do
      task
    else
      _ -> nil
    end
  end

  # What Claude Code keeps of a helper beside its transcript.
  defp about(path) do
    with {:ok, %{type: :regular, size: size}} when size <= 16_384 <- File.lstat(path),
         {:ok, body} <- File.read(path),
         do: Jason.decode(body)
  end

  defp last_turn(rows, id), do: rows |> Enum.filter(&(&1["sessionId"] == id)) |> latest_turn()

  # The model that answers the newest turn, nil until one does: past its prompt
  # is the turn before's. A turn whose prompt is not in `rows` wrote the last of
  # them.
  defp turn_model(rows, nil), do: model(rows)
  defp turn_model(rows, turn), do: rows |> Enum.take_while(&(&1["uuid"] != turn)) |> model()

  defp metadata(path, opening, rows, folder, stat) do
    last = Enum.reverse(rows)
    cwd = Enum.find_value(last, & &1["relocatedCwd"]) || folder
    custom = label(Enum.find_value(last, & &1["customTitle"]))
    title = custom || label(Enum.find_value(last, & &1["aiTitle"]))

    if is_binary(cwd) and Path.type(cwd) == :absolute do
      {:ok,
       %{
         native_id: Path.basename(path, ".jsonl"),
         cwd: cwd,
         title: title,
         # Whether Claude Code made the title.
         generated: is_binary(title) and is_nil(custom),
         prompt_title: if(is_nil(title), do: first_prompt(opening)),
         source_path: path,
         model: model(last),
         stamp: SessionFile.stamp(stat),
         source: origin(rows)
       }}
    else
      {:error, :partial}
    end
  end

  # When the session was last worked in: the time of the newest record a turn
  # wrote. Claude Code also dates what it writes beside its turns, such as its
  # own recap for an owner who is away, and writes undated records, and touches
  # the file, when the session is only opened or closed. An end of the file
  # that holds nothing of a turn's gives its newest date, and one that dates
  # nothing, such as inside a long reply, says no more than the file does; a
  # date from its opening would be the session's oldest.
  defp active_at(last, written) do
    worked = Enum.find_value(last, &if(worked?(&1), do: dated(&1)))
    min(worked || Enum.find_value(last, written, &dated/1), written)
  end

  # A command is none: the reply it may bring is.
  defp worked?(%{"isSidechain" => true}), do: true

  defp worked?(row),
    do: reply?(row) or report?(row) or within?(row) or (prompt?(row) and not command?(row))

  # A tool's result, or the line of a stop, in the owner's voice.
  defp within?(%{"type" => "user", "message" => %{"content" => body}}) do
    body
    |> List.wrap()
    |> Enum.any?(&(match?(%{"type" => "tool_result"}, &1) or Items.interrupt?(&1)))
  end

  defp within?(_row), do: false

  defp dated(%{"timestamp" => text}) when is_binary(text) do
    with {:ok, at, _offset} <- DateTime.from_iso8601(text),
         do: DateTime.to_unix(at),
         else: (_ -> nil)
  end

  defp dated(_row), do: nil

  # The title of the first prompt that holds words to show, the owner's or
  # another session's, never what was written around those for the agent.
  defp first_prompt(rows) do
    rows
    |> ClaudeBranch.live(:whole)
    |> Enum.find_value(fn row -> if prompt?(row), do: Title.from_prompt(said(row)) end)
  end

  # A command is no title.
  defp said(%{"origin" => %{"kind" => "peer"} = origin}) do
    {:ok, %{text: words}} = PeerMessage.read(origin)
    words
  end

  defp said(%{"message" => %{"content" => body}}) do
    words =
      for part <- List.wrap(body), not Items.command?(part), text = text(part), do: text

    Enum.join(words, "\n")
  end

  defp text(part) do
    case Items.typed(part) do
      %{"type" => "text", "text" => text} -> words(text)
      text when is_binary(text) -> words(text)
      _ -> nil
    end
  end

  defp words(text) do
    case SessionMessage.read(text) do
      {:ok, message} -> message.text
      :error -> text
    end
  end

  @doc "The model that wrote the first of `rows` that a model wrote."
  @spec model([map()]) :: String.t() | nil
  def model(rows) when is_list(rows) do
    Enum.find_value(rows, fn
      %{"message" => %{"model" => value}} = row when is_binary(value) ->
        if not Items.synthetic?(row), do: label(value)

      _ ->
        nil
    end)
  end

  defp label(text) when is_binary(text) do
    shown = String.slice(String.trim(text), 0, 160)
    if shown != "", do: shown
  end

  defp label(_), do: nil

  defp origin(rows) do
    case Enum.find_value(rows, & &1["entrypoint"]) do
      entry when entry in ["sdk-cli", "sdk-ts", "sdk-py"] -> "automation"
      entry when entry in ["vscode", "jetbrains"] -> "ide"
      _ -> "cli"
    end
  end
end
