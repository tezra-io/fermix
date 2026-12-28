defmodule FermixCore.Coding.Store.ConfigReview do
  @moduledoc """
  The executing computer checks project startup files, independently of
  the personal sandbox. Keep only fingerprints.

  Whatever works in a folder, a Code turn or a chat's or job's run, has a check
  on each directory it watches: what that directory held when it was admitted,
  committed with the admission, compared as it ends. Any number may work in one
  folder at once. A check is open until it was compared, and found once it holds
  a change that waits for a review. A turn that got lost has no final
  comparison: its check stays pending with nothing observed (`uncompared/1`),
  which no row shows, until the next launch in the folder makes that comparison
  (`:lost`, `:compared`).

  Open checks go on from what the owner takes: the settings of a review they
  accepted (`:accept`), a run's change they confirmed in the chat
  (`:resolve_run`), and a rule they told Claude Code to always allow, which is
  kept with the turn's check before Claude Code hears of it (`:confirm`,
  `:absorb`). Whoever else works there is not asked about them again.

  This module is the records, run inside `Harness.MachineStore`; the executor's
  launch guard and the review a person answers are
  `Coding.Executor.ConfigReview`.
  """
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Catalog
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Harness.Workspace
  alias FermixCore.StoreSql, as: DB

  @limit 128
  # Checks of one folder, each worker there times the directories it watches.
  @checks 1_024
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

  # SQL: whether nobody has compared check `name`: its work goes on, or got lost.
  defp open(name), do: "(#{name}.state='watching' OR #{uncompared(name)})"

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

  @doc """
  Inside the same transaction as the reservation for either path: a change
  that waits for a review refuses the launch. What work still going on has
  made of the files is the executor's to read, just before
  (`Coding.Executor.ConfigReview.check/2`).
  """
  @spec eligible(term(), map()) :: :ok | {:error, term()}
  def eligible(conn, %{source: source, roots: roots}) when source in [:one_shot, :code] do
    with {:ok, rows} <- checks(conn, roots) do
      if Enum.all?(rows, & &1["open"]), do: :ok, else: {:error, :vendor_config_changed}
    end
  end

  @doc "Open the checks of a Code turn or of a run, on what each directory holds."
  @spec watch(term(), :code | :one_shot, String.t(), map()) :: :ok | {:error, term()}
  def watch(conn, source, id, baseline)
      when source in [:code, :one_shot] and is_binary(id) and is_map(baseline),
      do: add(conn, source, id, baseline, "watching")

  defp add(conn, source, id, entries, state) do
    sql = """
    INSERT INTO coding_config_reviews(source,operation,directory,baseline,state)
    SELECT ?,?,key,value,? FROM json_each(?)
    """

    with {:ok, data} <- Jason.encode(entries),
         do: DB.execute(conn, sql, [Atom.to_string(source), id, state, data])
  end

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

  @doc """
  A run ended: its open checks go, and what it changed (nil for nothing) waits
  for the owner, each file as it was before the run and as the run left it.
  """
  @spec one_shot(term(), String.t(), map() | nil) :: :ok | {:error, term()}
  def one_shot(conn, id, changes) when is_binary(id) and (is_map(changes) or is_nil(changes)) do
    sql = """
    DELETE FROM coding_config_reviews
    WHERE source='one_shot' AND operation=? AND state='watching'
    """

    with :ok <- DB.execute(conn, sql, [id]), do: left(conn, id, changes)
  end

  defp left(_conn, _id, nil), do: :ok

  defp left(conn, id, changes) do
    with :ok <- add(conn, :one_shot, id, changes, "pending"),
         do: held_rows(conn, Map.keys(changes))
  end

  @spec execute(term(), tuple()) :: {:ok, term()} | {:error, term()}
  # Every check under `root`, the open ones too: what its directory held
  # before that work, whoever works there now, and the folder a turn ran in.
  def execute(conn, {:checks, root}) when is_binary(root), do: checks(conn, [root])

  # The checks under `root` nobody has compared and whose turn's own process
  # is proven gone, each with the folder that turn ran in. Until then the
  # process may still write there, whether or not its session is still listed.
  def execute(conn, {:lost, root}) when is_binary(root) do
    sql = """
    SELECT c.operation,c.directory,#{@ran_in} #{@under} AND #{uncompared("c")} AND NOT EXISTS (
      SELECT 1 FROM coding_requests q JOIN coding_reservations g
        ON g.holder=q.holder AND g.generation=q.generation WHERE q.turn_id=c.operation)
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

  # The owner of the running turn `id` told Claude Code to always allow a rule:
  # what `file` in `dir` holds once it is saved (`VendorConfig.saved_rule/4`).
  # Kept before the answer goes out, so that nobody meets the saved rule first.
  def execute(conn, {:confirm, id, dir, %{file: _, holds: _} = rule})
      when is_binary(id) and is_binary(dir) do
    sql = """
    UPDATE coding_config_reviews SET confirmed=json_insert(COALESCE(confirmed,'[]'),'$[#]',json(?))
    WHERE source='code' AND operation=? AND directory=? AND state='watching'
    """

    case DB.execute_changes(conn, sql, [Jason.encode!(rule), id, dir]) do
      {:ok, 1} -> {:ok, :confirmed}
      {:ok, _} -> {:error, :stale_config}
      {:error, reason} -> {:error, reason}
    end
  end

  # `dir` was read to hold `to`, which is what checks there saw (`from`) and one
  # of `rules`: every open check that saw that goes on from `to`, whoever's it
  # is, since the owner's word on a rule is good for the folder. It is good for
  # one save: put back after it was taken out, the rule is a change like any.
  def execute(conn, {:absorb, dir, from, to, rules})
      when is_binary(dir) and is_list(from) and is_map(to) and is_list(rules) do
    DB.in_transaction(conn, fn ->
      with {:ok, rows} <- checks(conn, [dir]),
           {same, others} =
             rows |> Enum.filter(&open_on?(&1, dir)) |> Enum.split_with(&(&1["baseline"] in from)),
           :ok <- move_all(conn, Enum.map(same, &{used(&1, rules), to})),
           :ok <- move_all(conn, Enum.map(others, &{used(&1, rules), &1["baseline"]})),
           do: {:ok, length(same)}
    end)
  end

  # What the open checks of run `id` hold by now, for each directory.
  def execute(conn, {:held, id}) when is_binary(id) do
    sql = """
    SELECT directory,baseline FROM coding_config_reviews
    WHERE source='one_shot' AND operation=? AND state='watching'
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [id]), do: baselines(rows)
  end

  # Whether the check of the running turn `id` now holds exactly `files`: the
  # owner accepted them, or a rule confirmed in another session of the folder
  # moved it, while the turn went on with what it had read itself.
  def execute(conn, {:holds, id, files}) when is_binary(id) and is_map(files) do
    sql = """
    SELECT directory,baseline FROM coding_config_reviews
    WHERE source='code' AND operation=? AND state='watching'
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [id]),
         {:ok, held} <- baselines(rows),
         do: {:ok, held == files}
  end

  # The owner confirmed what run `id` changed, in the chat, or it is undone.
  def execute(conn, {:resolve_run, id, state})
      when is_binary(id) and state in [:accepted, :reverted] do
    waiting = "source='one_shot' AND operation=? AND state='pending'"

    sql = """
    UPDATE coding_config_reviews SET state=?,baseline=NULL,actor='main',decision='harness',
      resolved_at=unixepoch() WHERE #{waiting}
    """

    changed = "SELECT directory,baseline FROM coding_config_reviews WHERE #{waiting}"

    DB.in_transaction(conn, fn ->
      with {:ok, rows} <- DB.query_all(conn, changed, [id]),
           {:ok, changes} <- baselines(rows),
           :ok <- DB.execute(conn, sql, [Atom.to_string(state), id]),
           :ok <- take(conn, state, changes),
           :ok <- held_rows(conn, Map.keys(changes)),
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

  # The owner takes the settings `now` holds, each directory's files as read
  # for the view they saw. A change that waited is resolved. An open check
  # goes on from them, so a turn still at work is not asked about them again.
  def execute(conn, {:accept, s, root, rows, now, view})
      when is_binary(root) and is_list(rows) and is_map(now) do
    DB.in_transaction(conn, fn ->
      with {:ok, %{approved: true, revision: rev}} when rev == view.revision <-
             Catalog.execute(conn, {:folder, s, view.folder_id}),
           {:ok, ^rows} <- checks(conn, [root]),
           {open, found} = Enum.split_with(rows, & &1["open"]),
           :ok <- resolve(conn, found, s.actor, view),
           :ok <- move_all(conn, Enum.map(open, &{&1, Map.fetch!(now, &1["directory"])})),
           :ok <- DB.execute(conn, "UPDATE coding_index SET revision=revision+1", []) do
        {:ok, %{accepted: true}}
      else
        {:error, reason} -> {:error, reason}
        _ -> {:error, :stale_config}
      end
    end)
  end

  defp open_on?(row, dir), do: row["open"] and row["directory"] == dir

  defp used(row, rules),
    do: Map.update!(row, "confirmed", &Enum.reject(&1, fn r -> r in rules end))

  # Open checks go on from what a run made of the files they saw as the run
  # found them. One that saw a file otherwise still differs, and still asks.
  defp take(conn, :accepted, changes) do
    Enum.reduce_while(changes, :ok, fn {dir, files}, :ok ->
      with {:ok, rows} <- checks(conn, [dir]),
           open = Enum.filter(rows, &open_on?(&1, dir)),
           :ok <- move_all(conn, Enum.map(open, &{&1, after_run(&1["baseline"], files)})) do
        {:cont, :ok}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp take(_conn, _undone, _changes), do: :ok

  defp after_run(held, changes) do
    Enum.reduce(changes, held, fn {file, %{"before" => before, "after" => left}}, held ->
      cond do
        held[file] != before -> held
        is_nil(left) -> Map.delete(held, file)
        true -> Map.put(held, file, left)
      end
    end)
  end

  defp baselines(rows) do
    Enum.reduce_while(rows, {:ok, %{}}, fn [dir, json], {:ok, all} ->
      case Jason.decode(json) do
        {:ok, files} -> {:cont, {:ok, Map.put(all, dir, files)}}
        {:error, _} -> {:halt, {:error, :invalid_config_check}}
      end
    end)
  end

  defp checks(conn, roots) do
    sql = """
    SELECT c.source,c.operation,c.directory,c.baseline,c.confirmed,#{open("c")},#{@ran_in}
    #{@under} ORDER BY c.directory,c.source,c.operation LIMIT ?2
    """

    with {:ok, json} <- Jason.encode(roots),
         {:ok, rows} <- DB.query_all(conn, sql, [json, @checks + 1]) do
      if length(rows) <= @checks, do: decode(rows), else: {:error, :config_too_large}
    end
  end

  defp decode(rows) do
    Enum.reduce_while(rows, {:ok, []}, fn [source, op, dir, json, rules, open, root],
                                          {:ok, all} ->
      case {Jason.decode(json), Jason.decode(rules || "[]")} do
        {{:ok, files}, {:ok, confirmed}} when is_map(files) and is_list(confirmed) ->
          row = %{
            "source" => source,
            "operation" => op,
            "directory" => dir,
            "baseline" => files,
            "confirmed" => confirmed,
            "open" => open == 1,
            "root" => root
          }

          {:cont, {:ok, [row | all]}}

        _ ->
          {:halt, {:error, :invalid_config_check}}
      end
    end)
  end

  # Open checks go on, each from the files it is given, with its row's rules.
  defp move_all(conn, moves) do
    sql = """
    UPDATE coding_config_reviews AS c SET baseline=?,confirmed=?
    WHERE c.source=? AND c.operation=? AND c.directory=? AND #{open("c")}
    """

    Enum.reduce_while(moves, :ok, fn {row, files}, :ok ->
      held = [Jason.encode!(files), Jason.encode!(row["confirmed"])]

      case DB.execute_changes(
             conn,
             sql,
             held ++ [row["source"], row["operation"], row["directory"]]
           ) do
        {:ok, 1} -> {:cont, :ok}
        {:ok, _} -> {:halt, {:error, :stale_config}}
        {:error, reason} -> {:halt, {:error, reason}}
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
