defmodule FermixCore.Coding.Executor.Sources do
  @moduledoc """
  Native discovery adapters. An explicit refresh uses a short-lived worker.
  File repair only reads local metadata. Neither route issues a model turn.
  """
  require Logger

  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.CodexRPC
  alias FermixCore.Coding.Executor.Discovery
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.NativeEvidence
  alias FermixCore.Coding.Executor.Title
  alias FermixCore.Coding.Executor.Transcript
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Coding.Store.Inventory
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Vendors

  @kinds ~w(cli vscode exec appServer subAgent subAgentReview subAgentCompact subAgentThreadSpawn subAgentOther unknown)

  @spec scan(map(), GenServer.server(), keyword()) :: {:ok, map()} | {:error, term()}
  def scan(%{vendor: "codex"} = source, store, opts) when is_list(opts) do
    with {:ok, conn} <- codex_app(opts, Discovery.pages()) do
      try do
        Discovery.batch(
          source,
          store,
          fn cursor ->
            params = codex_params(cursor)
            id = System.unique_integer([:positive, :monotonic]) + 1

            with {:ok, result, _} <- CodexRPC.call(conn, id, "thread/list", params),
                 do: codex_page(source, params, result, opts)
          end,
          current(opts)
        )
      after
        CodexRPC.close(conn)
      end
    end
  end

  # Claude Code's list of running sessions says who holds each one. A scan
  # that read it reads again only the transcripts that changed since it last
  # looked, and the list moves every other session's hold, as it does for an
  # open one (Shown). Without it every transcript is read again, the holds
  # unknown until the list is read again, and the list says why it is
  # incomplete.
  def scan(%{vendor: "claude"} = source, store, opts) when is_list(opts) do
    with {:ok, binary} <- cli("claude", opts) do
      case listed(binary, opts) do
        {:ok, list} ->
          claude_scan(source, store, list, Keyword.put(opts, :claude, binary))

        {:error, why} ->
          Logger.warning("Claude Code's list of running sessions is unreadable: #{inspect(why)}")
          fetch = &claude_page(source, &1, :passive, opts)
          Discovery.batch(source, store, fetch, current(opts), "agent_list_unavailable")
      end
    end
  end

  defp listed(binary, opts) do
    read_at = Keyword.get(opts, :clock, fn -> System.os_time(:second) end).()
    with {:ok, list} <- ClaudeHost.agents(binary, opts), do: {:ok, {list, read_at}}
  end

  defp claude_scan(source, store, {list, read_at}, opts) do
    known = &catalog(store, {:settled, source, &1})

    # A row's holder is as old as the list: a session Fermix closed since
    # is named there for its own process (`Inventory`).
    fetch = fn cursor ->
      with {:ok, rows, next} <- claude_page(source, cursor, list, opts, known),
           do: {:ok, Enum.map(rows, &Map.put(&1, :listed_at, read_at)), next}
    end

    with {:ok, result} <- Discovery.batch(source, store, fetch, current(opts)),
         true <- current(opts).() or {:error, :profile_changed},
         {:ok, moved} <- holds(source, store, {list, read_at}, opts),
         do: {:ok, %{result | changed: result.changed + length(moved)}}
  end

  # A newer list taken in while the scan went on came before the sessions the
  # scan found, so the list is read once more for those. One newer still knew
  # them all.
  defp holds(source, store, list, opts) do
    with {:error, :older_list} <- take(source, store, list),
         {:ok, list} <- listed(opts[:claude], opts),
         {:error, :older_list} <- take(source, store, list),
         do: {:ok, []}
  end

  defp take(source, store, {list, read_at}),
    do: catalog(store, {:holders, source, ClaudeHost.live(list), read_at})

  # `exchanges` is how many calls the session makes after its initialize.
  defp codex_app(opts, exchanges) do
    with {:ok, exe} <- cli("codex", opts) do
      case CodexRPC.open(exe, Keyword.put(opts, :timeout_ms, CodexRPC.session_ms(exchanges))) do
        {:ok, conn} ->
          {:ok, conn}

        {:error, why} ->
          Logger.warning("Codex could not start to list its sessions: #{inspect(why)}")
          {:error, :agent_unavailable}
      end
    end
  end

  defp cli(vendor, opts) do
    case Vendors.binary(vendor, opts) do
      {:ok, path} ->
        {:ok, path}

      {:error, why} ->
        Logger.warning("The #{vendor} CLI is unavailable to list its sessions: #{inspect(why)}")
        {:error, :agent_unavailable}
    end
  end

  @spec current(keyword()) :: (-> boolean())
  def current(opts) when is_list(opts), do: Keyword.get(opts, :profile_current?, fn -> true end)

  @spec codex_params(nil | map()) :: map()
  def codex_params(nil), do: codex_params(%{"archived" => false})

  def codex_params(%{"archived" => archive} = position) when is_boolean(archive) do
    %{
      "archived" => archive,
      "limit" => 50,
      "currentAccountOnly" => true,
      "sourceKinds" => @kinds,
      "cursor" => position["cursor"],
      "useStateDbOnly" => true
    }
  end

  @doc """
  A rollout name narrows the lookup. Only an account-scoped result for the
  same file can register it; the stamp it carries is the file as Codex
  answered, so a rollout still being written registers on the first look.
  """
  @spec codex_changes(map(), list(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def codex_changes(s, files, opts)
      when is_map(s) and is_list(files) and length(files) <= 50 and is_list(opts) do
    groups =
      for {path, stamp} <- files, id = rollout_id(path), is_binary(id), reduce: %{} do
        acc ->
          archive = String.starts_with?(path, Path.join(s.dir, "archived_sessions") <> "/")
          Map.update(acc, archive, %{id => {path, stamp}}, &Map.put(&1, id, {path, stamp}))
      end

    fetch_changes(groups, s, opts)
  end

  defp rollout_id(path) do
    name = Path.basename(path)

    if String.starts_with?(name, "rollout-") and byte_size(name) >= 50 do
      suffix = binary_part(name, byte_size(name) - 42, 42)
      if Transcript.name?(suffix), do: Path.rootname(suffix)
    end
  end

  defp fetch_changes(groups, _, _) when map_size(groups) == 0, do: {:ok, []}

  # One thread/list per archive state the files are in: at most two.
  defp fetch_changes(groups, s, opts) do
    with {:ok, conn} <- codex_app(opts, map_size(groups)) do
      try do
        with {:ok, rows, _} <-
               Enum.reduce_while(groups, {:ok, [], conn}, &changed_page(s, opts, &1, &2)),
             do: {:ok, rows}
      after
        CodexRPC.close(conn)
      end
    end
  end

  defp changed_page(s, opts, {archive, files}, {:ok, prior, conn}) do
    params =
      codex_params(%{"archived" => archive}) |> Map.put("includedThreadIds", Map.keys(files))

    id = if archive, do: 3, else: 2

    with {:ok, reply, next} <- CodexRPC.call(conn, id, "thread/list", params),
         {:ok, entries, _} <- codex_page(s, params, reply, opts) do
      accepted =
        for %{native_id: key, source_path: path} = row <- entries,
            match?({^path, _hint}, files[key]),
            do: row

      {:cont, {:ok, Enum.uniq_by(accepted, & &1.native_id) ++ prior, next}}
    else
      {:error, why} -> {:halt, {:error, why}}
    end
  end

  # A row Codex sent malformed is left out; it never buries the others.
  @spec codex_page(map(), map(), map(), keyword()) ::
          {:ok, list(), map() | nil} | {:error, term()}
  def codex_page(source, params, %{"data" => rows} = reply, opts)
      when is_list(rows) and length(rows) <= 50 do
    archive = params["archived"]
    next = continuation(archive, reply["nextCursor"])
    page_opts = Folders.for_scan(opts)

    entries =
      for row <- rows, item = codex(row, archive, source, page_opts), item != :invalid, do: item

    skipped = length(rows) - length(entries)
    if skipped > 0, do: Logger.debug("Code left out #{skipped} malformed Codex rows")
    {:ok, entries, next}
  end

  def codex_page(_, _, _, _), do: {:error, :invalid_page}

  defp continuation(true, nil), do: nil
  defp continuation(false, nil), do: %{"archived" => true}
  defp continuation(archive, cursor), do: %{"archived" => archive, "cursor" => cursor}

  defp codex(%{"id" => id, "cwd" => cwd, "updatedAt" => at} = row, archive, source, opts)
       when is_binary(id) and byte_size(id) in 1..256 and is_binary(cwd) and is_integer(at) do
    location = location(cwd, source, opts)

    # Another app-server reads a thread a terminal or editor has open as
    # not loaded, so neither that nor idle shows a hold: Codex's locks do
    # (`CodexWatch`), and its refusal of a second writer.
    status =
      case row["status"] do
        %{"type" => "active"} -> "external"
        %{"type" => type} when type in ["idle", "notLoaded"] -> "idle"
        _ -> "unknown"
      end

    {origin, parent} = origin(row["source"])
    title = label(row["name"])
    model = label(row["model"])

    Map.merge(location, %{
      native_id: id,
      native_turn: latest_turn(row["turns"]),
      updated_at: at,
      title: title,
      prompt_title: if(is_nil(title), do: first_prompt(row["preview"])),
      source: origin,
      parent_id: label(row["parentThreadId"]) || label(parent),
      agent: "codex",
      model: model,
      turn_model: model,
      model_provider: label(row["modelProvider"]),
      holder: status,
      archived: archive
    })
    |> stamped(source, row["path"])
  end

  defp codex(_row, _, _, _), do: :invalid

  # Codex lists a thread with its first message, its `preview`.
  defp first_prompt(preview) when is_binary(preview), do: Title.from_prompt(preview)
  defp first_prompt(_preview), do: nil

  # A thread a session started for itself names its kind, and a spawned
  # one its parent, inside an object; only plain kinds are strings.
  defp origin(kind) when kind in ~w(cli vscode exec appServer unknown), do: {kind, nil}
  defp origin(%{"subAgent" => "review"}), do: {"subAgentReview", nil}
  defp origin(%{"subAgent" => "compact"}), do: {"subAgentCompact", nil}

  defp origin(%{"subAgent" => %{"thread_spawn" => %{"parent_thread_id" => parent}}}),
    do: {"subAgentThreadSpawn", parent}

  defp origin(%{"subAgent" => _}), do: {"subAgentOther", nil}
  defp origin(_), do: {"unknown", nil}

  defp latest_turn(turns) when is_list(turns) do
    case List.last(turns) do
      %{"id" => id} when is_binary(id) -> id
      _ -> nil
    end
  end

  defp latest_turn(_), do: nil

  defp stamped(entry, %{dir: _} = source, path) when is_binary(path) do
    with {:ok, actual} <- Watcher.check(source, path),
         {:ok, %{type: :regular} = stat} <- File.lstat(actual, time: :posix) do
      id = entry.native_turn || marker(entry.native_id, actual, stat)
      Map.merge(entry, %{source_path: path, stamp: Transcript.stamp(stat), native_turn: id})
    else
      _ -> entry
    end
  end

  defp stamped(entry, _, _), do: entry

  defp marker(id, path, stat) do
    if rollout_id(path) == id, do: NativeEvidence.codex_marker(path, stat)
  end

  # A transcript the computer cannot read yet, such as one still being
  # written, is left for the next pass; it never fails the page. `known`
  # gives the marks of the page's transcripts that need no new look; one
  # whose mark is unchanged is not read.
  @spec claude_page(map(), String.t() | nil, list() | :passive, keyword(), function()) ::
          {:ok, list(), String.t() | nil} | {:error, term()}
  def claude_page(%{dir: dir} = source, cursor, active, opts, known \\ fn _ -> {:ok, %{}} end)
      when is_binary(dir) and (is_list(active) or active == :passive) and is_function(known, 1) do
    with {:ok, files} <- files(dir, cursor),
         page = Enum.take(files, 50),
         {:ok, marks} <- known.(page) do
      opts = Folders.for_scan(opts)
      next = if length(files) > 50, do: Enum.at(files, 49)

      results =
        for path <- page, changed?(path, marks), do: claude_entry(path, source, active, opts)

      rows = for {:ok, row} <- results, do: row
      pending = length(results) - length(rows)
      if pending > 0, do: Logger.debug("Code left #{pending} Claude transcripts pending")
      {:ok, rows, next}
    end
  end

  defp changed?(path, marks) when is_map_key(marks, path) do
    case File.lstat(path, time: :posix) do
      {:ok, stat} -> Transcript.stamp(stat) != marks[path]
      {:error, _} -> true
    end
  end

  defp changed?(_path, _marks), do: true

  defp catalog(store, op), do: MachineStore.operation({:catalog, op}, server: store)

  @spec files(String.t(), String.t() | nil) :: {:ok, [String.t()]} | {:error, term()}
  def files(dir, cursor) when is_binary(dir) and (is_nil(cursor) or is_binary(cursor)) do
    case File.ls(dir) do
      {:ok, names} ->
        files =
          names
          # The cursor is a path. Include its separator when sorting prefix siblings.
          |> Enum.sort_by(&(&1 <> "/"))
          |> Stream.flat_map(&project_files(dir, &1))
          |> Stream.filter(&(is_nil(cursor) or &1 > cursor))
          |> Enum.take(51)

        {:ok, files}

      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp project_files(dir, project) do
    folder = Path.join(dir, project)

    with {:ok, %{type: :directory}} <- File.lstat(folder), {:ok, names} <- File.ls(folder) do
      for name <- Enum.sort(names), Transcript.name?(name), do: Path.join(folder, name)
    else
      _ -> []
    end
  end

  @spec claude_entry(String.t(), map(), list() | :passive, keyword()) ::
          {:ok, map()} | {:error, term()}
  def claude_entry(path, source, active, opts)
      when is_binary(path) and is_map(source) and (is_list(active) or active == :passive) do
    with {:ok, header} <- Transcript.header(path) do
      {holder, quiet} = claude_holder(active, header.native_id)
      attrs = %{holder: holder, quiet: quiet, agent: "claude", archived: false}
      {:ok, header |> Map.merge(location(header.cwd, source, opts)) |> Map.merge(attrs)}
    end
  end

  defp claude_holder(:passive, _id), do: {nil, nil}

  # Claude Code lists every live process on this computer, so a session it
  # does not list is held by none and can be resumed, and one another app has
  # open takes no turn (`Store.Pages.hold/1`). The resume itself still confirms
  # that no other app has it right before sending (`ClaudeHost.claim/4`).
  defp claude_holder(active, id) do
    case Map.get(ClaudeHost.live(active), id) do
      nil -> {"idle", false}
      :working -> {"external", false}
      :quiet -> {"external", true}
    end
  end

  defp location(cwd, source, opts) do
    case Folders.folder(cwd, source, opts) do
      {:ok, folder} ->
        folder

      {:error, reason} ->
        %{folder_id: Inventory.refused(cwd, reason), root: cwd, cwd: cwd, project_id: nil}
    end
  end

  defp label(value) when is_binary(value) and value != "", do: String.slice(value, 0, 160)
  defp label(_), do: nil
end
