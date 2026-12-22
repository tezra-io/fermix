defmodule FermixCore.Coding.Executor.Transcript do
  @moduledoc """
  Bounded Claude transcript headers. A transcript of up to 128 KiB is read
  whole, a longer one as its first and last 64 KiB, which are independent
  windows. A session's title is the one its transcript names, the owner's
  before the one Claude Code made. One that names none offers its first
  prompt's (`Title`), never read from the last window, so a later prompt is
  never taken for the first. Its folder is the one its first record names, read
  on past the first window when a picture there is longer: a later record names
  wherever a command's `cd` had moved to. Its latest turn is the last prompt of
  the last window: a turn that wrote more than that hides its own prompt, and
  then none is named, never an earlier one.
  """
  alias FermixCoding.Items
  alias FermixCore.Coding.Executor.Title
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Sandbox.PathPolicy
  @window 65_536
  # How far past the first window the folder is looked for, in windows: 32 MiB,
  # more than the pictures of one message.
  @opening_windows 512
  @filename ~r/\A[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\.jsonl\z/
  # What Claude Code puts before the owner's own words in a prompt: a command
  # and its output, an editor's context, a reminder. Each is an element whose
  # name has a hyphen or an underscore, as no HTML the owner writes about has.
  @added ~r/\A(?:\s*<([a-z]+(?:[-_][a-z]+)+)(?:\s[^>]*)?>.*?<\/\1>)+/s
  @helper_meta ~r/\Aagent-(a[0-9a-f]{16})\.meta\.json\z/
  @spec name?(String.t()) :: boolean()
  def name?(name) when is_binary(name), do: Regex.match?(@filename, name)

  @doc "Resolve an exact native session during the window before discovery has stored its path."
  @spec resolve(map(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  def resolve(%{native_id: id, cwd: cwd} = task, opts)
      when is_binary(id) and is_binary(cwd) and is_list(opts) do
    source = source(opts)

    with true <- name?(id <> ".jsonl"),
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
    with {:ok, dirs} when length(dirs) <= 2048 <- File.ls(source.dir) do
      matches =
        for dir <- dirs,
            path = Path.join([source.dir, dir, id <> ".jsonl"]),
            {:ok, %{type: :regular}} <- [File.lstat(path)],
            do: path

      case matches do
        [path] -> {:ok, path}
        _ -> {:error, :missing_or_ambiguous}
      end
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

    with true <- name?(name),
         {:ok, dirs} when length(dirs) <= 2048 <- projects(source.dir) do
      Enum.all?(dirs, &missing?(Path.join([source.dir, &1, name])))
    else
      _ -> false
    end
  end

  defp projects(dir) do
    case File.ls(dir) do
      {:error, :enoent} -> {:ok, []}
      listed -> listed
    end
  end

  defp missing?(path),
    do: match?({:error, reason} when reason in [:enoent, :enotdir], File.lstat(path))

  @spec source(keyword()) :: map()
  def source(opts) when is_list(opts), do: Watcher.source(%{vendor: "claude"}, opts)

  @spec header(String.t()) :: {:ok, map()} | {:error, term()}
  def header(path) when is_binary(path) do
    with true <- name?(Path.basename(path)),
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

      seen = %{
        native_turn: last_user(last, Path.basename(path, ".jsonl")),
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

  @doc "A user instruction, excluding tool replies and internal records."
  @spec prompt?(term()) :: boolean()
  def prompt?(%{"isMeta" => true}), do: false
  def prompt?(%{"isSidechain" => true}), do: false
  def prompt?(%{"isCompactSummary" => true}), do: false
  def prompt?(%{"origin" => %{"kind" => "task-notification"}}), do: false

  def prompt?(%{"type" => "user", "message" => %{"content" => text}}) when is_binary(text),
    do: not Items.interrupt?(text)

  def prompt?(%{"type" => "user", "message" => %{"content" => [%{"type" => "text"} | _] = body}}),
    do: not Enum.all?(body, &Items.interrupt?/1)

  # Fermix's driver sends a turn's pictures before its words.
  def prompt?(%{"type" => "user", "message" => %{"content" => [%{"type" => "image"} | _]}} = row) do
    words = &Enum.drop_while(&1, fn block -> match?(%{"type" => "image"}, block) end)
    row |> update_in(["message", "content"], words) |> prompt?()
  end

  def prompt?(_), do: false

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

  defp started?(meta, use) do
    with {:ok, %{type: :regular, size: size}} when size <= 16_384 <- File.lstat(meta),
         {:ok, body} <- File.read(meta),
         {:ok, %{"toolUseId" => ^use}} <- Jason.decode(body) do
      true
    else
      _ -> false
    end
  end

  defp last_user(rows, id) do
    Enum.find_value(rows, fn row ->
      if row["sessionId"] == id and prompt?(row) and is_binary(row["uuid"]), do: row["uuid"]
    end)
  end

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
         stamp: stamp(stat),
         source: origin(rows)
       }}
    else
      {:error, :partial}
    end
  end

  # When the session was last worked in: the time of its newest dated record.
  # Claude Code also writes undated ones, and touches the file, when the
  # session is only opened or closed. An end of the file that dates none,
  # such as inside a long reply, says no more than the file does; a date from
  # its opening would be the session's oldest.
  defp active_at(last, written), do: min(Enum.find_value(last, written, &dated/1), written)

  defp dated(%{"timestamp" => text}) when is_binary(text) do
    with {:ok, at, _offset} <- DateTime.from_iso8601(text),
         do: DateTime.to_unix(at),
         else: (_ -> nil)
  end

  defp dated(_row), do: nil

  # The title of the first prompt that holds words of the owner's to show.
  defp first_prompt(rows) do
    Enum.find_value(rows, fn row -> if prompt?(row), do: Title.from_prompt(said(row)) end)
  end

  defp said(%{"message" => %{"content" => text}}) when is_binary(text), do: own(text)

  defp said(%{"message" => %{"content" => blocks}}) do
    words =
      for %{"type" => "text", "text" => text} when is_binary(text) <- blocks,
          not Items.interrupt?(text),
          do: own(text)

    Enum.join(words, "\n")
  end

  defp own(text), do: Regex.replace(@added, text, "")

  defp model(rows) do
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

  @spec stamp(File.Stat.t()) :: String.t()
  def stamp(%File.Stat{} = stat), do: "#{stat.inode}:#{stat.size}:#{stat.mtime}"
end
