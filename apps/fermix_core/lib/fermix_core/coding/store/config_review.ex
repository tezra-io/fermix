defmodule FermixCore.Coding.Store.ConfigReview do
  @moduledoc """
  The executing computer checks project startup files, independently of
  the personal sandbox. Keep only fingerprints. The baseline is committed
  with admission and the comparison with settlement. In between, a running
  turn moves its baseline only to settings that differ by no more than the
  rule its owner confirmed (`Harness.VendorConfig`). A turn that got lost
  has no final comparison: its check stays pending with nothing observed
  (`uncompared/1`), which no row shows, until the next launch in the folder
  makes that comparison (`:lost`, `:compared`). This module is the records,
  run inside `Harness.MachineStore`; the executor's launch guard and the
  review a person answers are `Coding.Executor.ConfigReview`.
  """
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Admission
  alias FermixCore.Coding.Store.Catalog
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Harness.Workspace
  alias FermixCore.StoreSql, as: DB

  @limit 128
  @under """
  FROM coding_config_reviews c
  WHERE state IN ('pending','watching') AND EXISTS (
    SELECT 1 FROM json_each(?1) p WHERE c.directory=p.value
       OR substr(c.directory,1,length(p.value)+1)=p.value||'/' OR p.value='/'
  )
  """

  # The folder the turn of check `c` ran in.
  @ran_in """
  COALESCE((SELECT t.worktree_root FROM coding_turns v JOIN coding_tasks t ON t.task_id=v.task_id
    WHERE v.turn_id=c.operation),c.directory)
  """

  @doc """
  SQL: whether nobody has looked yet at what the turn of the pending check
  `name` left. Only a Code turn's own comparison is ever missing.
  """
  @spec uncompared(String.t()) :: String.t()
  def uncompared(name) when is_binary(name),
    do: "(#{name}.source='code' AND #{name}.state='pending' AND #{name}.observed IS NULL)"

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

  @doc "A watching check locks the workspace; a pending one refuses the launch."
  @spec guard([map()]) :: :ok | {:error, :workspace_locked | :vendor_config_changed}
  def guard([]), do: :ok

  def guard(rows) when is_list(rows) do
    if Enum.any?(rows, &(&1["state"] == "watching")),
      do: {:error, :workspace_locked},
      else: {:error, :vendor_config_changed}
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
  def finish(conn, %{turn_id: id} = r) when is_binary(id),
    do: finish(conn, r, "c.source='code' AND c.state='watching' AND c.operation=?", [id])

  defp finish(conn, r, waiting, args) do
    sql = "SELECT c.directory,c.baseline FROM coding_config_reviews c WHERE #{waiting}"

    with {:ok, rows} <- DB.query_all(conn, sql, args) do
      Enum.reduce_while(rows, :ok, &compare(&1, r, &2, conn))
    end
  end

  defp compared(conn, [id, dir, _root], files, done) do
    waiting = uncompared("c") <> " AND c.operation=? AND c.directory=?"

    case finish(conn, %{turn_id: id, after_config: files}, waiting, [id, dir]) do
      :ok -> {:cont, done}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp compare([dir, json], r, :ok, conn) do
    with {:ok, before} <- Jason.decode(json),
         :ok <- record(conn, [r.turn_id, dir], before, seen(r[:after_config], dir)) do
      {:cont, :ok}
    else
      {:error, why} -> {:halt, {:error, why}}
    end
  end

  # What a directory held after the turn: its files, `:unverified` when they
  # could not be read, nil while nobody has looked.
  defp seen(nil, _dir), do: nil
  defp seen(%{} = files, dir), do: Map.get(files, dir, :unverified)
  defp seen({:unverified, _reason}, _dir), do: :unverified

  defp record(conn, args, before, before) do
    DB.execute(
      conn,
      "DELETE FROM coding_config_reviews WHERE source='code' AND operation=? AND directory=?",
      args
    )
  end

  defp record(conn, [_id, dir] = args, _, after_files) do
    sql =
      "UPDATE coding_config_reviews SET state='pending',observed=? WHERE source='code' AND operation=? AND directory=?"

    with :ok <- DB.execute(conn, sql, [observed(after_files) | args]),
         do: held_rows(conn, [dir])
  end

  defp observed(nil), do: nil
  defp observed(:unverified), do: "unverified"
  defp observed(files), do: Protocol.digest(files)

  # The row of a session whose folder is or holds one of these directories
  # says that its settings wait for a review, so it moves as one begins to
  # wait or stops.
  defp held_rows(conn, dirs) do
    sql = """
    SELECT DISTINCT t.task_id FROM coding_tasks t JOIN json_each(?) d ON d.value=t.worktree_root
      OR substr(d.value,1,length(t.worktree_root)+1)=t.worktree_root||'/'
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [Jason.encode!(dirs)]),
         {:ok, _} <- Pages.touch(conn, List.flatten(rows)),
         do: :ok
  end

  @spec one_shot(term(), String.t(), map() | nil) :: :ok | {:error, term()}
  def one_shot(_conn, _id, nil), do: :ok

  def one_shot(conn, id, changes) when is_binary(id) and is_map(changes) do
    sql = """
    INSERT INTO coding_config_reviews(source,operation,directory,baseline,state)
    SELECT 'one_shot',?,key,value,'pending' FROM json_each(?)
    """

    with {:ok, data} <- Jason.encode(changes),
         :ok <- DB.execute(conn, sql, [id, data]),
         do: held_rows(conn, Map.keys(changes))
  end

  @spec execute(term(), tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:pending, root}), do: execute(conn, {:pending, root, nil})

  def execute(conn, {:pending, root, thread}) when is_binary(root) do
    with :ok <- Admission.quiescent(conn, root, thread), do: pending(conn, [root])
  end

  # Every check under `root`, "found" for a change that waits for a review and
  # "open" for one nobody has compared yet, each with the folder its turn ran in
  # and what its directory held before that turn, whoever works there now.
  def execute(conn, {:checks, root}) when is_binary(root) do
    sql = """
    SELECT CASE WHEN c.state='watching' OR #{uncompared("c")} THEN 'open' ELSE 'found' END,
      c.directory,#{@ran_in},c.baseline #{@under} ORDER BY c.directory LIMIT ?2
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [Jason.encode!([root]), @limit + 1]) do
      if length(rows) <= @limit,
        do: {:ok, Enum.map(rows, &List.update_at(&1, 3, fn json -> Jason.decode!(json) end))},
        else: {:error, :config_too_large}
    end
  end

  # The checks under `root` nobody has compared, each with the folder its
  # turn ran in. A lost turn holds that folder until its process is proven
  # gone, whether or not its session is still listed, and until then the
  # process may still write there.
  def execute(conn, {:lost, root}) when is_binary(root) do
    sql = """
    SELECT c.operation,c.directory,#{@ran_in} #{@under} AND #{uncompared("c")} AND NOT EXISTS (SELECT 1 FROM coding_writes w
      WHERE w.root='/' OR w.root=c.directory OR substr(c.directory,1,length(w.root)+1)=w.root||'/')
    ORDER BY c.directory,c.operation LIMIT ?2
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [Jason.encode!([root]), @limit + 1]) do
      if length(rows) <= @limit, do: {:ok, rows}, else: {:error, :config_too_large}
    end
  end

  # The comparison lost turns never made: each check `:lost` named against
  # what its directory holds now.
  def execute(conn, {:compared, lost, files}) when is_list(lost) do
    DB.in_transaction(conn, fn ->
      Enum.reduce_while(lost, {:ok, :compared}, &compared(conn, &1, files, &2))
    end)
  end

  # A running turn takes the settings that hold only the rule its owner
  # confirmed as its own (`Harness.VendorConfig.rule_saved?/3`): its watch
  # on that one directory moves from what it saw to them, so settlement
  # compares from there. A watch that saw anything else moves nothing.
  def execute(conn, {:absorb, id, dir, from, to})
      when is_binary(id) and is_binary(dir) and is_map(from) and is_map(to) do
    watch = " WHERE source='code' AND operation=? AND directory=? AND state='watching'"
    seen = "SELECT baseline FROM coding_config_reviews" <> watch
    move = "UPDATE coding_config_reviews SET baseline=?" <> watch

    DB.in_transaction(conn, fn ->
      with {:ok, [[json]]} <- DB.query_all(conn, seen, [id, dir]),
           {:ok, ^from} <- Jason.decode(json),
           {:ok, data} <- Jason.encode(to),
           {:ok, 1} <- DB.execute_changes(conn, move, [data, id, dir]) do
        {:ok, :absorbed}
      else
        {:error, %Jason.DecodeError{}} -> {:error, :invalid_config_check}
        {:error, reason} -> {:error, reason}
        _ -> {:error, :stale_config}
      end
    end)
  end

  def execute(conn, {:resolve_run, id, state})
      when is_binary(id) and state in [:accepted, :reverted] do
    sql = """
    UPDATE coding_config_reviews SET state=?,baseline=NULL,actor='main',decision='harness',
      resolved_at=unixepoch() WHERE source='one_shot' AND operation=? AND state='pending'
      RETURNING directory
    """

    DB.in_transaction(conn, fn ->
      with {:ok, rows} <- DB.query_all(conn, sql, [Atom.to_string(state), id]),
           :ok <- held_rows(conn, List.flatten(rows)),
           do: {:ok, length(rows)}
    end)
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
        @under <> " ORDER BY directory,source,operation LIMIT ?2"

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
