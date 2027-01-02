defmodule FermixCore.Coding.Executor.CodexSource do
  @moduledoc """
  The sessions Codex lists (`FermixCore.Coding.Harness.Codex`). A scan asks Codex for
  them, page by page. A rollout, the file it keeps each in, is a sign that its session
  changed, and Codex is asked for that session: only its account-scoped index gives a
  rollout an identity.

  A session taken back to an earlier message goes on in a rollout of its own: Codex names
  it `rollout-<time>-<thread>_<part>.jsonl` and never writes the one before it again. Its
  index names the newest.
  """
  require Logger

  alias FermixCore.Coding.Executor.CodexEvidence
  alias FermixCore.Coding.Executor.CodexRPC
  alias FermixCore.Coding.Executor.Discovery
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.SessionFile
  alias FermixCore.Coding.Executor.Sources
  alias FermixCore.Coding.Executor.Title
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Coding.Harness

  @uuid "[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}"
  @rollout Regex.compile!("\\Arollout-(?:.*-)?(#{@uuid})(?:_#{@uuid})?\\.jsonl\\z")
  @kinds ~w(cli vscode exec appServer subAgent subAgentReview subAgentCompact subAgentThreadSpawn subAgentOther unknown)

  @doc "Every session of the account, archived ones too."
  @spec scan(map(), Harness.keep(), keyword()) :: {:ok, map()} | {:error, term()}
  def scan(source, keep, opts) when is_map(source) and is_map(keep) and is_list(opts) do
    with {:ok, conn} <- open(opts, Discovery.pages()) do
      try do
        keep.pages.(&listed(conn, source, params(&1), opts), nil)
      after
        CodexRPC.close(conn)
      end
    end
  end

  defp listed(conn, source, params, opts) do
    id = System.unique_integer([:positive, :monotonic]) + 1

    with {:ok, result, _} <- CodexRPC.call(conn, id, "thread/list", params),
         do: page(source, params, result, opts)
  end

  # `exchanges` is how many calls the session makes after its initialize.
  defp open(opts, exchanges) do
    with {:ok, exe} <- Sources.program("codex", opts) do
      case CodexRPC.open(exe, Keyword.put(opts, :timeout_ms, CodexRPC.session_ms(exchanges))) do
        {:ok, conn} ->
          {:ok, conn}

        {:error, why} ->
          Logger.warning("Codex could not start to list its sessions: #{inspect(why)}")
          {:error, :agent_unavailable}
      end
    end
  end

  @doc "The folders of its rollouts. It moves an archived session's to the second."
  @spec folders(Path.t()) :: [Path.t(), ...]
  def folders(dir) when is_binary(dir),
    do: Enum.map(["sessions", "archived_sessions"], &Path.join(dir, &1))

  @doc "The rollouts after `file`, 51 at most."
  @spec files(Path.t(), Path.t() | nil) :: {:ok, [Path.t()]}
  def files(dir, file) when is_binary(dir) and (is_nil(file) or is_binary(file)) do
    {:ok,
     dir
     |> folders()
     |> Enum.sort()
     |> Stream.flat_map(&rollouts(&1, 4))
     |> Stream.filter(&(is_nil(file) or &1 > file))
     |> Enum.take(51)}
  end

  defp rollouts(dir, depth) do
    with {:ok, %{type: :directory}} <- File.lstat(dir), {:ok, names} <- File.ls(dir) do
      names |> Enum.sort() |> Stream.flat_map(&children(dir, &1, depth))
    else
      _ -> []
    end
  end

  defp children(dir, name, depth) do
    cond do
      String.ends_with?(name, ".jsonl") -> [Path.join(dir, name)]
      depth > 0 and Regex.match?(~r/^\d{2,4}$/, name) -> rollouts(Path.join(dir, name), depth - 1)
      true -> []
    end
  end

  @doc "What a page of the list is asked for with, from the place the last one gave."
  @spec params(nil | map()) :: map()
  def params(nil), do: params(%{"archived" => false})

  def params(%{"archived" => archive} = position) when is_boolean(archive) do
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
  same file can register it, or one for the file its session went on in; the
  stamp it carries is the file as Codex answered, so a rollout still being
  written registers on the first look. The rollouts its session went on from
  are its `earlier` ones, each with its stamp: what they say is over, and they
  need no second look.
  """
  @spec changes(map(), list(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def changes(s, files, opts)
      when is_map(s) and is_list(files) and length(files) <= 50 and is_list(opts) do
    groups =
      for {path, stamp} <- files, id = rollout_id(path), is_binary(id), reduce: %{} do
        acc ->
          archive = String.starts_with?(path, Path.join(s.dir, "archived_sessions") <> "/")
          file = {path, stamp}

          Map.update(
            acc,
            archive,
            %{id => [file]},
            &Map.update(&1, id, [file], fn f -> [file | f] end)
          )
      end

    fetch_changes(groups, s, opts)
  end

  # The thread a rollout belongs to, by its name.
  defp rollout_id(path) do
    case Regex.run(@rollout, Path.basename(path)) do
      [_name, id] -> id
      nil -> nil
    end
  end

  defp fetch_changes(groups, _, _) when map_size(groups) == 0, do: {:ok, []}

  # One thread/list per archive state the files are in: at most two.
  defp fetch_changes(groups, s, opts) do
    with {:ok, conn} <- open(opts, map_size(groups)) do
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
      params(%{"archived" => archive}) |> Map.put("includedThreadIds", Map.keys(files))

    id = if archive, do: 3, else: 2

    with {:ok, reply, next} <- CodexRPC.call(conn, id, "thread/list", params),
         {:ok, entries, _} <- page(s, params, reply, opts) do
      accepted =
        for %{native_id: key, source_path: path} = row <- entries,
            files = Map.get(files, key, []),
            earlier = Enum.filter(files, &earlier?(&1, path)),
            earlier != [] or List.keymember?(files, path, 0),
            do: Map.put(row, :earlier, earlier)

      {:cont, {:ok, Enum.uniq_by(accepted, & &1.native_id) ++ prior, next}}
    else
      {:error, why} -> {:halt, {:error, why}}
    end
  end

  # A rollout's name opens with the time it was begun at, so they sort as they follow.
  defp earlier?({file, _stamp}, path), do: Path.basename(file) < Path.basename(path)

  @doc """
  One page of Codex's answer. A row it sent malformed is left out, and never buries the
  others.
  """
  @spec page(map(), map(), map(), keyword()) ::
          {:ok, list(), map() | nil} | {:error, term()}
  def page(source, params, %{"data" => rows} = reply, opts)
      when is_list(rows) and length(rows) <= 50 do
    archive = params["archived"]
    next = continuation(archive, reply["nextCursor"])
    page_opts = Folders.for_scan(opts)

    entries =
      for row <- rows, item = entry(row, archive, source, page_opts), item != :invalid, do: item

    skipped = length(rows) - length(entries)
    if skipped > 0, do: Logger.debug("Code left out #{skipped} malformed Codex rows")
    {:ok, entries, next}
  end

  def page(_, _, _, _), do: {:error, :invalid_page}

  defp continuation(true, nil), do: nil
  defp continuation(false, nil), do: %{"archived" => true}
  defp continuation(archive, cursor), do: %{"archived" => archive, "cursor" => cursor}

  defp entry(%{"id" => id, "cwd" => cwd, "updatedAt" => at} = row, archive, source, opts)
       when is_binary(id) and byte_size(id) in 1..256 and is_binary(cwd) and is_integer(at) do
    location = Sources.location(cwd, source, opts)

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

  defp entry(_row, _, _, _), do: :invalid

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
      Map.merge(entry, %{source_path: path, stamp: SessionFile.stamp(stat), native_turn: id})
    else
      _ -> entry
    end
  end

  defp stamped(entry, _, _), do: entry

  defp marker(id, path, stat) do
    if rollout_id(path) == id, do: CodexEvidence.marker(path, stat)
  end

  defp label(value) when is_binary(value) and value != "", do: String.slice(value, 0, 160)
  defp label(_), do: nil
end
