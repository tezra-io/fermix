defmodule FermixCore.Coding.Transcript do
  @moduledoc """
  Bounded Claude transcript headers. The first and last 64 KiB are
  independent windows. Only explicit titles qualify for the session list.
  A prompt or the vendor's preview never becomes a title.
  """
  alias FermixCore.Coding.Watcher
  alias FermixCore.Sandbox.PathPolicy
  @window 65_536
  @filename ~r/\A[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\.jsonl\z/
  @interrupts ["[Request interrupted by user]", "[Request interrupted by user for tool use]"]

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
    with {:ok, records, n} <- windows(fd, stat.size),
         {:ok, rows} <- parse(records),
         :ok <- identity(path, rows),
         {:ok, meta} <- metadata(path, rows, stat) do
      {:ok, Map.put(meta, :read_bytes, n)}
    end
  end

  defp windows(fd, n) when n <= 2 * @window do
    with {:ok, data} <- read_at(fd, 0, n), do: {:ok, complete(data), n}
  end

  defp windows(fd, n) do
    with {:ok, head} <- read_at(fd, 0, @window),
         {:ok, tail} <- read_at(fd, n - @window, @window) do
      {:ok, complete(head) ++ Enum.drop(complete(tail), 1), 2 * @window}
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

  defp parse([]), do: {:error, :partial}

  defp parse(lines) do
    records = for line <- lines, {:ok, row} <- [Jason.decode(line)], is_map(row), do: row
    if records == [], do: {:error, :invalid_transcript}, else: {:ok, records}
  end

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
  def prompt?(%{"origin" => %{"kind" => "task-notification"}}), do: false

  def prompt?(%{"type" => "user", "message" => %{"content" => text}}) when is_binary(text),
    do: not interrupt?(text)

  def prompt?(%{"type" => "user", "message" => %{"content" => [%{"type" => "text"} | _] = body}}),
    do: not Enum.all?(body, &interrupt?/1)

  # Fermix's driver sends a turn's pictures before its words.
  def prompt?(%{"type" => "user", "message" => %{"content" => [%{"type" => "image"} | _]}} = row) do
    words = &Enum.drop_while(&1, fn block -> match?(%{"type" => "image"}, block) end)
    row |> update_in(["message", "content"], words) |> prompt?()
  end

  def prompt?(_), do: false

  @doc """
  The line Claude Code writes after an interrupt, in the owner's voice
  though nobody typed it: neither a prompt nor a message to show.
  """
  @spec interrupt?(term()) :: boolean()
  def interrupt?(%{"type" => "text", "text" => text}), do: text in @interrupts
  def interrupt?(text) when is_binary(text), do: text in @interrupts
  def interrupt?(_), do: false

  @doc "A reply Claude Code wrote itself, after a stop or for an API error. No model said it."
  @spec synthetic?(term()) :: boolean()
  def synthetic?(%{"type" => "assistant", "message" => %{"model" => "<synthetic>"}}), do: true
  def synthetic?(_), do: false

  defp last_user(rows, id) do
    Enum.find_value(rows, fn row ->
      if row["sessionId"] == id and prompt?(row) and is_binary(row["uuid"]), do: row["uuid"]
    end)
  end

  defp metadata(path, rows, stat) do
    last = Enum.reverse(rows)
    cwd = Enum.find_value(last, & &1["relocatedCwd"]) || Enum.find_value(rows, & &1["cwd"])
    title = Enum.find_value(last, & &1["customTitle"]) || Enum.find_value(last, & &1["aiTitle"])

    if is_binary(cwd) and Path.type(cwd) == :absolute do
      {:ok,
       %{
         native_id: Path.basename(path, ".jsonl"),
         native_turn: last_user(last, Path.basename(path, ".jsonl")),
         cwd: cwd,
         title: label(title),
         source_path: path,
         model: model(last),
         updated_at: stat.mtime,
         stamp: stamp(stat),
         source: origin(rows)
       }}
    else
      {:error, :partial}
    end
  end

  defp model(rows) do
    Enum.find_value(rows, fn
      %{"message" => %{"model" => value}} = row when is_binary(value) ->
        if not synthetic?(row), do: label(value)

      _ ->
        nil
    end)
  end

  defp label(text) when is_binary(text), do: String.slice(String.trim(text), 0, 160)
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
