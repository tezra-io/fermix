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

  Work in a linked worktree has a check on the repository's main checkout too, for
  its personal settings alone (`Harness.VendorConfig`). So a launch in a worktree
  goes by the checks of that checkout as well, whoever's they are, as far as they
  say something of that one file (`changed/2`). A session's further folders have
  checks as its own folder has (`Executor.ExtraFolders`), and a change in one is
  that folder's to review.

  Open checks go on from what the owner takes: the settings of a review they
  accepted (`:accept`), a run's change they confirmed in the chat
  (`:resolve_run`), and a rule they told Claude Code to always allow, which is
  kept with the checks of that directory before Claude Code hears of it
  (`:confirm`, `:absorb`). Whoever works there is not asked about them again.

  This module is the records, run inside `Harness.MachineStore`; the executor's
  launch guard and the review a person answers are
  `Coding.Executor.ConfigReview`.
  """
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Catalog
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Workspace
  alias FermixCore.StoreSql, as: DB

  @limit 128
  # Checks of one folder, each worker there times the directories it watches.
  @checks 1_024
  # The checks under the folders `?1`, and those of the checkouts `?2` themselves.
  @under """
  FROM coding_config_reviews c
  WHERE state IN ('pending','watching') AND (EXISTS (
    SELECT 1 FROM json_each(?1) p WHERE c.directory=p.value
       OR substr(c.directory,1,length(p.value)+1)=p.value||'/' OR p.value='/'
  ) OR c.directory IN (SELECT value FROM json_each(?2)))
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

  # SQL: the sessions whose folder is or holds one of the directories `?1`.
  @in_reach """
  FROM coding_tasks t JOIN json_each(?1) d ON d.value=t.worktree_root
    OR substr(d.value,1,length(t.worktree_root)+1)=t.worktree_root||'/'
  """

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
  (`Coding.Executor.ConfigReview.check/2`). Of a main checkout's own changes only
  one of the file that the launch was admitted on counts, as its claim read it.
  """
  @spec eligible(term(), map()) :: :ok | {:error, term()}
  def eligible(conn, %{source: source, roots: roots} = claim)
      when source in [:one_shot, :code] do
    files = claim[:vendor_config] || %{}
    beside = for {dir, _} <- files, not Enum.any?(roots, &VendorConfig.inside?(dir, &1)), do: dir

    with {:ok, rows} <- checks(conn, roots, beside) do
      if Enum.any?(rows, &waits?(&1, files)),
        do: {:error, :vendor_config_changed},
        else: :ok
    end
  end

  defp waits?(%{"open" => true}, _files), do: false
  defp waits?(%{"own" => true}, _files), do: true
  defp waits?(%{"directory" => dir} = row, files), do: changed(row, files[dir]) != []

  @doc """
  The files that check `row` saw otherwise than they are `now`, each as it was and as
  it is: of those that both the check and `now` are about. Pure.
  """
  @spec changed(map(), VendorConfig.files()) ::
          [{String.t(), String.t() | nil, String.t() | nil}]
  def changed(%{"baseline" => _} = row, now) when is_map(now) do
    {before, now} = seen(row, now)

    for name <- Enum.uniq(Map.keys(before) ++ Map.keys(now)), before[name] != now[name] do
      {name, before[name], now[name]}
    end
  end

  # A run that ended left only the files it changed, each as it was before.
  defp seen(%{"source" => "one_shot", "open" => false, "baseline" => left}, now) do
    before = Map.new(left, fn {key, change} -> {key, change["before"]} end)
    before = VendorConfig.as_seen(before, now)
    {before, Map.take(now, Map.keys(before))}
  end

  defp seen(%{"baseline" => baseline}, now),
    do: {VendorConfig.as_seen(baseline, now), VendorConfig.as_seen(now, baseline)}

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

  @doc """
  The directories in which the work `id`, a turn or a run that is over, left a change that
  waits, and the folder a turn ran in. They are those whose rows moved as its end was recorded
  (`held_rows/2`). What a lost turn left nobody knows yet, and no row shows.
  """
  @spec found(term(), String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def found(conn, id) when is_binary(id), do: found(conn, "c.operation=?", [id])

  defp found(conn, these, args) do
    sql = """
    SELECT c.directory,#{@ran_in} FROM coding_config_reviews c
    WHERE c.state='pending' AND NOT #{uncompared("c")} AND #{these}
    """

    with {:ok, rows} <- DB.query_all(conn, sql, args),
         do: {:ok, rows |> List.flatten() |> Enum.uniq()}
  end

  @spec finish(term(), map()) :: :ok | {:error, term()}
  def finish(conn, %{turn_id: id} = r) when is_binary(id),
    do: finish(conn, r, "c.source='code' AND c.state='watching' AND c.operation=?", [id])

  defp finish(conn, r, waiting, args) do
    sql = "SELECT c.directory,#{@ran_in},c.baseline FROM coding_config_reviews c WHERE #{waiting}"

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

  defp compare([dir, root, json], r, :ok, conn) do
    with {:ok, before} <- Jason.decode(json),
         left = after_turn(r[:after_config], dir, before),
         :ok <- record(conn, {r.turn_id, dir, root}, before, left) do
      {:cont, :ok}
    else
      {:error, why} -> {:halt, {:error, why}}
    end
  end

  # What a directory held after the turn: its files, of which a check counts those
  # it was about, `:unverified` when they could not be read, nil while nobody has
  # looked.
  defp after_turn(nil, _dir, _seen), do: nil
  defp after_turn({:unverified, _reason}, _dir, _seen), do: :unverified

  defp after_turn(%{} = files, dir, seen) do
    case files do
      %{^dir => left} -> VendorConfig.as_seen(left, seen)
      _unread -> :unverified
    end
  end

  defp record(conn, {id, dir, _root}, before, before) do
    DB.execute(
      conn,
      "DELETE FROM coding_config_reviews WHERE source='code' AND operation=? AND directory=?",
      [id, dir]
    )
  end

  defp record(conn, {id, dir, root}, _, after_files) do
    sql =
      "UPDATE coding_config_reviews SET state='pending',observed=? WHERE source='code' AND operation=? AND directory=?"

    with :ok <- DB.execute(conn, sql, [observed(after_files), id, dir]),
         do: held_rows(conn, [dir, root])
  end

  defp observed(nil), do: nil
  defp observed(:unverified), do: "unverified"
  defp observed(files), do: Protocol.digest(files)

  # The row of a session whose folder is or holds one of these directories
  # says that its settings wait for a review, so it moves as one begins to
  # wait or stops. A turn's own folder is one of them, whatever it changed.
  defp held_rows(conn, dirs) do
    sql = "SELECT DISTINCT t.task_id #{@in_reach}"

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
  # Every check under `root` and of the checkouts `beside` it, the open ones too:
  # what its directory held before that work, whoever works there now, and the
  # folder a turn ran in. It is the folder's own (`own`) by that, or by its directory.
  # Any other counts there only for what it says of that checkout's personal settings
  # (`changed/2`).
  def execute(conn, {:checks, {root, beside}}) when is_binary(root) and is_list(beside),
    do: checks(conn, [root], beside)

  # The checks there nobody has compared and whose turn's own process
  # is proven gone, each with the folder that turn ran in. Until then the
  # process may still write there, whether or not its session is still listed.
  def execute(conn, {:lost, {root, beside}}) when is_binary(root) and is_list(beside) do
    sql = """
    SELECT c.operation,c.directory,#{@ran_in} #{@under} AND #{uncompared("c")} AND NOT EXISTS (
      SELECT 1 FROM coding_requests q JOIN coding_reservations g
        ON g.holder=q.holder AND g.generation=q.generation WHERE q.turn_id=c.operation)
    ORDER BY c.directory,c.operation LIMIT ?3
    """

    args = [Jason.encode!([root]), Jason.encode!(beside), @limit + 1]

    with {:ok, rows} <- DB.query_all(conn, sql, args) do
      if length(rows) <= @limit, do: {:ok, rows}, else: {:error, :config_too_large}
    end
  end

  # The comparison lost turns never made: each check `:lost` named against
  # what its directory holds now. Answers what moved by it (`found/2`).
  def execute(conn, {:compared, lost, files}) when is_list(lost) do
    these = """
    EXISTS (SELECT 1 FROM json_each(?) l WHERE json_extract(l.value,'$[0]')=c.operation
      AND json_extract(l.value,'$[1]')=c.directory)
    """

    DB.in_transaction(conn, fn ->
      with :ok <- Enum.reduce_while(lost, :ok, &compared(conn, &1, files, &2)),
           do: found(conn, these, [Jason.encode!(lost)])
    end)
  end

  # An owner told Claude Code to always allow a rule: what a file in `dir` holds
  # before and once it is saved (`VendorConfig.saved_rule/4`). Kept with every open
  # check there, whoever's it is, before the answer goes out, so that nobody meets
  # the saved rule first. With none open there is nobody to ask, and nothing is
  # kept: whoever starts there next is admitted on the file as it then is.
  def execute(conn, {:confirm, dir, %{file: _, before: _, holds: _} = rule})
      when is_binary(dir) do
    sql = """
    UPDATE coding_config_reviews AS c
    SET confirmed=json_insert(COALESCE(c.confirmed,'[]'),'$[#]',json(?))
    WHERE c.directory=? AND #{open("c")}
    """

    DB.execute_changes(conn, sql, [Jason.encode!(rule), dir])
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

  # What run `id`, which is over, changed in each directory and nobody reviewed yet.
  def execute(conn, {:left, id}) when is_binary(id) do
    sql = """
    SELECT directory,baseline FROM coding_config_reviews
    WHERE source='one_shot' AND operation=? AND state='pending'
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

  # The home and the owner of each list with a row that `held_rows/2` moves for `dirs`.
  def execute(conn, {:lists, dirs}) when is_list(dirs) do
    sql = "SELECT DISTINCT t.home,t.owner #{@in_reach}"

    with {:ok, rows} <- DB.query_all(conn, sql, [Jason.encode!(dirs)]),
         do: {:ok, Enum.map(rows, &List.to_tuple/1)}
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

  # The owner takes the settings they were shown. `left` is what that leaves of each
  # check it is about: the files one goes on from, or nil for a change that waited and
  # is resolved whole. So a turn still at work is not asked about them again, and what
  # a check found beside them waits on. `rows` are the checks there as they were read.
  def execute(conn, {:accept, s, {root, beside}, rows, left, view})
      when is_binary(root) and is_list(beside) and is_list(rows) and is_list(left) do
    {resolved, moved} = Enum.split_with(left, fn {_row, files} -> is_nil(files) end)

    DB.in_transaction(conn, fn ->
      with {:ok, %{approved: true, revision: rev}} when rev == view.revision <-
             Catalog.execute(conn, {:folder, s, view.folder_id}),
           {:ok, ^rows} <- checks(conn, [root], beside),
           :ok <- resolve(conn, Enum.map(resolved, &elem(&1, 0)), s.actor, view),
           :ok <- move_all(conn, moved),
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

  defp checks(conn, roots, beside \\ []) do
    sql = """
    SELECT c.source,c.operation,c.directory,c.baseline,c.confirmed,#{open("c")},#{@ran_in}
    #{@under} ORDER BY c.directory,c.source,c.operation LIMIT ?3
    """

    args = [Jason.encode!(roots), Jason.encode!(beside), @checks + 1]

    with {:ok, rows} <- DB.query_all(conn, sql, args) do
      if length(rows) <= @checks, do: decode(rows, roots), else: {:error, :config_too_large}
    end
  end

  defp decode(rows, roots) do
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
            "root" => root,
            "own" => own?(files, dir, root, roots)
          }

          {:cont, {:ok, [row | all]}}

        _ ->
          {:halt, {:error, :invalid_config_check}}
      end
    end)
  end

  # A check is a folder's own by its directory. By the folder its turn ran in, only the
  # one of the main checkout beside that folder is: a further folder that the turn's
  # session had is a place of its own.
  defp own?(files, dir, ran_in, roots) do
    Enum.any?(roots, &VendorConfig.inside?(dir, &1)) or
      (ran_in in roots and VendorConfig.personal?(files))
  end

  # Checks go on, each from the files it is given, with its row's rules: read in the
  # same transaction, so each is as it was read.
  defp move_all(conn, moves) do
    sql = """
    UPDATE coding_config_reviews AS c SET baseline=?,confirmed=?
    WHERE c.source=? AND c.operation=? AND c.directory=? AND c.state IN ('pending','watching')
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
