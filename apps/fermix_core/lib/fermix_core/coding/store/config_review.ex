defmodule FermixCore.Coding.Store.ConfigReview do
  @moduledoc """
  The executing computer checks project startup files, independently of
  the personal sandbox. Keep only fingerprints. The baseline is committed
  with admission and the comparison with settlement. Recovery without a
  final comparison leaves a pending check, even after the writer exits.
  """
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Admission
  alias FermixCore.Coding.Store.Catalog
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Workspace
  alias FermixCore.StoreSql, as: DB

  @limit 128
  @matching """
  FROM coding_config_reviews c
  WHERE state IN ('pending','watching') AND EXISTS (
    SELECT 1 FROM json_each(?1) p WHERE c.directory=p.value
       OR substr(c.directory,1,length(p.value)+1)=p.value||'/' OR p.value='/'
  )
  """

  @doc "Use the same physical directory spelling as the workspace reservation."
  @spec physical(map()) :: {:ok, map()} | {:error, term()}
  def physical(entries) when is_map(entries) and map_size(entries) <= @limit do
    Enum.reduce_while(entries, {:ok, %{}}, fn {dir, files}, {:ok, acc} ->
      with {:ok, [root]} <- Workspace.physical_roots([dir]),
           true <- is_nil(acc[root]) or acc[root] == files do
        {:cont, {:ok, Map.put(acc, root, files)}}
      else
        false -> {:halt, {:error, :ambiguous_config}}
        {:error, why} -> {:halt, {:error, why}}
      end
    end)
  end

  def physical(_), do: {:error, :config_too_large}

  @spec before_launch(map(), map()) :: :ok | {:error, term()}
  def before_launch(s, %{root: root} = task) when is_map(s) and is_binary(root) do
    with {:ok, records} <- command(s, {:pending, root, task[:thread_id]}), do: guard(records)
  end

  defp guard([]), do: :ok

  defp guard(rows) do
    if Enum.any?(rows, &(&1["state"] == "watching")),
      do: {:error, :workspace_locked},
      else: {:error, :vendor_config_changed}
  end

  @spec call(map(), map()) :: {:ok, map()} | {:error, term()}
  def call(s, %{"folder_id" => id} = req) when is_map(s) and is_binary(id) do
    with {:ok, %{approved: true} = folder} <-
           MachineStore.operation({:catalog, {:folder, s, id}}, server: s.store),
         {:ok, %{folder_id: ^id} = dir} <- Folders.folder(folder.cwd, s, s.opts),
         {:ok, rows} <- command(s, {:pending, dir.root}),
         {:ok, review} <- prepare(s, folder, dir.root, rows),
         true <- s.authorized?.() do
      decide(s, dir.root, review, req)
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :access_required}
    end
  end

  defp command(s, op), do: MachineStore.operation({:config_review, op}, server: s.store)

  defp prepare(s, folder, root, rows) do
    if Enum.any?(rows, &(&1["state"] == "watching")) do
      {:error, :workspace_locked}
    else
      summarize(s, folder, root, rows)
    end
  end

  defp summarize(s, folder, root, rows) do
    directories = rows |> Enum.map(& &1["directory"]) |> Enum.uniq()

    with {:ok, current} <- VendorConfig.project(root, directories) do
      review(s, folder, root, rows, current)
    end
  end

  defp review(s, folder, root, rows, current) do
    changes = Enum.flat_map(rows, &changes(&1, current, root)) |> Enum.uniq() |> Enum.sort()
    principal = Map.take(s, [:actor, :owner, :home, :executor_id, :binding_revision])

    input = %{
      principal: principal,
      folder: folder.folder_id,
      grant: folder.revision,
      records: rows,
      current: current
    }

    view = %{
      folder_id: folder.folder_id,
      revision: folder.revision,
      pending: rows != [],
      changes: changes,
      digest: Protocol.digest(input)
    }

    if byte_size(Jason.encode!(view)) <= 28_000,
      do: {:ok, %{rows: rows, view: view}},
      else: {:error, :config_too_large}
  end

  defp changes(%{"directory" => dir, "baseline" => baseline, "source" => source}, current, root) do
    before =
      if source == "code",
        do: baseline,
        else: Map.new(baseline, fn {key, c} -> {key, c["before"]} end)

    now = if source == "code", do: current[dir], else: Map.take(current[dir], Map.keys(before))

    for name <- Enum.uniq(Map.keys(before) ++ Map.keys(now)), before[name] != now[name] do
      relative = Path.relative_to(Path.join(dir, name), root)

      path =
        if String.starts_with?(name, ".agents/"),
          do: Path.relative_to(Path.join(dir, ".agents"), root),
          else: relative

      %{name: path, change: difference(before[name], now[name]), source: source}
    end
  end

  defp difference(nil, _), do: "created"
  defp difference(_, nil), do: "removed"
  defp difference(_, _), do: "modified"

  defp decide(s, root, %{rows: [_ | _] = rows, view: %{changes: []} = view}, %{
         "type" => "coding_configuration"
       }) do
    with {:ok, %{accepted: true}} <- command(s, {:accept, s, root, rows, view}),
         do: {:ok, %{view | pending: false}}
  end

  defp decide(_, _, review, %{"type" => "coding_configuration"}), do: {:ok, review.view}

  defp decide(s, root, %{rows: rows, view: v}, %{"type" => "coding_acknowledge"} = req) do
    cond do
      v.revision != req["expected_rev"] -> {:error, {:stale_revision, v.revision}}
      rows == [] or v.digest != req["digest"] -> {:error, :stale_config}
      true -> command(s, {:accept, s, root, rows, v})
    end
  end

  @doc "Inside the same transaction as the reservation for either path."
  @spec eligible(term(), map()) :: :ok | {:error, term()}
  def eligible(conn, %{source: source, roots: roots}) when source in [:one_shot, :code] do
    with {:ok, rows} <- pending(conn, roots), do: guard(rows)
  end

  @spec watch(term(), map()) :: :ok | {:error, term()}
  def watch(conn, %{turn_id: id, vendor_config: baseline})
      when is_binary(id) and is_map(baseline) do
    sql = """
    INSERT INTO coding_config_reviews(source,operation,directory,baseline,state)
    SELECT 'code',?,key,value,'watching' FROM json_each(?)
    """

    with {:ok, data} <- Jason.encode(baseline), do: DB.execute(conn, sql, [id, data])
  end

  def watch(_, _), do: {:error, :missing_config_check}

  @spec finish(term(), map()) :: :ok | {:error, term()}
  def finish(conn, %{turn_id: id} = r) when is_binary(id) do
    sql =
      "SELECT directory,baseline FROM coding_config_reviews WHERE source='code' AND operation=? AND state='watching'"

    with {:ok, rows} <- DB.query_all(conn, sql, [id]) do
      Enum.reduce_while(rows, :ok, &compare(&1, r, &2, conn))
    end
  end

  defp compare([dir, json], r, :ok, conn) do
    after_files = if is_map(r[:after_config]), do: r.after_config[dir]

    with {:ok, before} <- Jason.decode(json),
         :ok <- record(conn, [r.turn_id, dir], before, after_files) do
      {:cont, :ok}
    else
      {:error, why} -> {:halt, {:error, why}}
    end
  end

  defp record(conn, args, before, before) do
    DB.execute(
      conn,
      "DELETE FROM coding_config_reviews WHERE source='code' AND operation=? AND directory=?",
      args
    )
  end

  defp record(conn, args, _, after_files) do
    digest = if is_map(after_files), do: Protocol.digest(after_files)

    sql =
      "UPDATE coding_config_reviews SET state='pending',observed=? WHERE source='code' AND operation=? AND directory=?"

    DB.execute(conn, sql, [digest | args])
  end

  @spec one_shot(term(), String.t(), map() | nil) :: :ok | {:error, term()}
  def one_shot(_conn, _id, nil), do: :ok

  def one_shot(conn, id, changes) when is_binary(id) and is_map(changes) do
    sql = """
    INSERT INTO coding_config_reviews(source,operation,directory,baseline,state)
    SELECT 'one_shot',?,key,value,'pending' FROM json_each(?)
    """

    with {:ok, data} <- Jason.encode(changes), do: DB.execute(conn, sql, [id, data])
  end

  @spec execute(term(), tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:pending, root}), do: execute(conn, {:pending, root, nil})

  def execute(conn, {:pending, root, thread}) when is_binary(root) do
    with :ok <- Admission.quiescent(conn, root, thread), do: pending(conn, [root])
  end

  def execute(conn, {:resolve_run, id, state})
      when is_binary(id) and state in [:accepted, :reverted] do
    sql = """
    UPDATE coding_config_reviews SET state=?,baseline=NULL,actor='main',decision='harness',
      resolved_at=unixepoch() WHERE source='one_shot' AND operation=? AND state='pending'
    """

    DB.execute_changes(conn, sql, [Atom.to_string(state), id])
  end

  def execute(conn, {:resolved_runs, ids}) when is_list(ids) do
    sql = """
    SELECT operation FROM coding_config_reviews
    WHERE source='one_shot' AND operation IN (SELECT value FROM json_each(?))
    GROUP BY operation HAVING MIN(state IN ('accepted','reverted'))=1
    """

    with {:ok, json} <- Jason.encode(ids),
         {:ok, rows} <- DB.query_all(conn, sql, [json]),
         do: {:ok, MapSet.new(rows, fn [operation] -> operation end)}
  end

  def execute(conn, {:accept, s, root, rows, view}) when is_binary(root) and is_list(rows) do
    DB.in_transaction(conn, fn ->
      with {:ok, %{approved: true, revision: rev}} when rev == view.revision <-
             Catalog.execute(conn, {:folder, s, view.folder_id}),
           {:ok, ^rows} <- execute(conn, {:pending, root}),
           :ok <- resolve(conn, rows, s.actor, view),
           :ok <- DB.execute(conn, "UPDATE coding_index SET revision=revision+1", []) do
        {:ok, %{accepted: true}}
      else
        {:error, reason} -> {:error, reason}
        _ -> {:error, :stale_config}
      end
    end)
  end

  defp pending(conn, roots) do
    sql =
      "SELECT source,operation,directory,baseline,state " <>
        @matching <> " ORDER BY directory,source,operation LIMIT ?2"

    with {:ok, json} <- Jason.encode(roots),
         {:ok, rows} <- DB.query_all(conn, sql, [json, @limit + 1]) do
      if length(rows) <= @limit, do: decode(rows), else: {:error, :config_too_large}
    end
  end

  defp decode(rows) do
    Enum.reduce_while(rows, {:ok, []}, fn [source, op, dir, json, state], {:ok, all} ->
      case Jason.decode(json) do
        {:ok, files} when is_map(files) ->
          {:cont,
           {:ok,
            [
              %{
                "source" => source,
                "operation" => op,
                "directory" => dir,
                "baseline" => files,
                "state" => state
              }
              | all
            ]}}

        _ ->
          {:halt, {:error, :invalid_config_check}}
      end
    end)
  end

  defp resolve(conn, rows, actor, view) do
    status = if view.changes == [], do: "reverted", else: "accepted"

    sql = """
    UPDATE coding_config_reviews SET state=?,baseline=NULL,actor=?,decision=?,resolved_at=unixepoch()
    WHERE source=? AND operation=? AND directory=? AND state='pending'
    """

    Enum.reduce_while(rows, :ok, fn row, :ok ->
      args = [status, actor, view.digest, row["source"], row["operation"], row["directory"]]

      case DB.execute_changes(conn, sql, args) do
        {:ok, 1} -> {:cont, :ok}
        {:ok, _} -> {:halt, {:error, :stale_config}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end
end
