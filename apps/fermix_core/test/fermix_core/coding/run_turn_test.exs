defmodule FermixCore.Coding.RunTurnTest do
  @moduledoc """
  A chat's or a job's run whose work is a turn of a session in Code: the turn
  takes over the run's place, and the run ends with it. A run that goes through
  an adapter, and the owner's own turn, leave the rows they always did.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Run
  alias FermixCore.Harness.Workspace
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  @home "home"
  @file_name ".mcp.json"
  # What the store writes from its own clock, and what it makes up.
  @times ~w(updated_at started_at ended_at last_activity observed_at closing_at closed_at
            turn_at due at)
  @made_up ~w(secret event_id)

  setup do
    dir = SafeRm.make_tmp_dir!("run-turn")
    on_exit(fn -> SafeRm.rm_rf!(dir) end)
    for name <- ~w(orchard cellar), do: File.mkdir_p!(Path.join(dir, name))
    paths = Enum.map(~w(orchard cellar), &Path.join(dir, &1))
    {:ok, [orchard, cellar]} = Workspace.physical_roots(paths)
    # The test answers the process-group probe: present until it says otherwise.
    proofs = start_supervised!({Agent, fn -> %{} end})
    check = fn id -> Agent.get(proofs, &Map.get(&1, id, :ok)) end
    store = CodingStore.start!(group_check: check)
    ctx = %{store: store, check: check, proofs: proofs, orchard: orchard, cellar: cellar}
    {:ok, executor} = machine(ctx, :executor_id)
    source = List.last(for agent <- ~w(claude codex), do: source(ctx, agent))

    for id <- ~w(orchard cellar),
        do: {:ok, :approved} = machine(ctx, {:catalog, {:grant, source, id, 1}})

    # The home keeps the project, so a turn of the owner's in it is owed a recap.
    {:ok, :kept} = machine(ctx, {:recaps, {:projects, source, %{"project" => 1}}})
    ctx = Map.merge(ctx, %{executor: executor, source: source})
    Map.put(ctx, :base, rows(ctx))
  end

  # A harness that lists both folders.
  defp source(ctx, agent) do
    source = %{home: @home, owner: "owner", vendor: agent, account_id: "a", generation: "profile"}
    {:ok, :active} = machine(ctx, {:catalog, {:activate, source}})

    folders =
      for name <- [:orchard, :cellar],
          do: %{folder_id: to_string(name), project_id: "project", cwd: ctx[name]}

    {:ok, [_, _]} = machine(ctx, {:catalog, {:folders, source, folders}})
    source
  end

  defp machine(ctx, op), do: MachineStore.operation(op, server: ctx.store)
  defp one_shot(ctx, op), do: machine(ctx, {:one_shot, ctx.executor, op})

  # A run of the main chat as the home admits one, in `place`.
  defp run(ctx, id, place \\ :orchard, attrs \\ %{}) do
    root = Map.fetch!(ctx, place)

    run = %{
      id: id,
      vendor: "codex",
      status: "starting",
      worktree_root: root,
      lock_roots: [root],
      origin_kind: "chat",
      origin_session_id: "main-1",
      created_at: ~U[2027-01-02 03:04:05Z],
      vendor_config: held(root)
    }

    Map.merge(run, attrs)
  end

  defp held(root), do: %{root => %{@file_name => "before"}}
  defp changes(root), do: %{root => %{@file_name => %{"before" => "before", "after" => "after"}}}

  defp start(ctx, run) do
    claim = %{OneShot.claim(run, @home, 2) | digest: "digest-" <> run.id}
    one_shot(ctx, {:start, run, claim})
  end

  defp started(ctx, id, place \\ :orchard, attrs \\ %{}) do
    run = run(ctx, id, place, attrs)
    assert {:ok, :reserved} = start(ctx, run)
    run
  end

  # The owner's own Send in `place`.
  defp code(ctx, name, place, attrs \\ %{}) do
    root = Map.fetch!(ctx, place)

    claim = %{
      actor: "phone",
      home: @home,
      owner: "owner",
      source: :code,
      action: "start",
      request_id: "send-" <> name,
      digest: "digest-" <> name,
      holder: "thread-" <> name,
      generation: "lease-" <> name,
      limit: 8,
      expected_rev: 0,
      roots: [root],
      cwd: root,
      folder_id: to_string(place),
      folder_revision: 2,
      project_id: "project",
      profile: "profile",
      agent: "codex",
      task_id: "task-" <> name,
      turn_id: "turn-" <> name,
      title: "A small task",
      vendor_config: held(root),
      fingerprint: "fingerprint"
    }

    Map.merge(claim, attrs)
  end

  # The begin of `run`'s turn, in a session named as the run is.
  defp turn(ctx, run, attrs \\ %{}) do
    place = if run.worktree_root == ctx.cellar, do: :cellar, else: :orchard

    own = %{
      source: :one_shot,
      run_id: run.id,
      actor: OneShot.lineage(run),
      request_id: "turn." <> run.id,
      limit: 2
    }

    code(ctx, run.id, place, Map.merge(own, attrs))
  end

  # The same in the session that the turn `r` left.
  defp follow(ctx, run, r, attrs \\ %{}) do
    session = %{action: "continue", holder: r.thread_id, task_id: r.task_id}
    turn(ctx, run, session |> Map.put(:expected_rev, revision(ctx, r)) |> Map.merge(attrs))
  end

  # The owner's next message in it.
  defp write(ctx, name, r) do
    session = %{action: "continue", holder: r.thread_id, task_id: r.task_id}
    begin(ctx, code(ctx, name, :orchard, Map.put(session, :expected_rev, revision(ctx, r))))
  end

  defp revision(ctx, r) do
    [%{"revision" => rev}] = query(ctx, "coding_tasks WHERE task_id='#{r.task_id}'")
    rev
  end

  defp begin(ctx, claim), do: machine(ctx, {:turn, {:begin, claim}})

  defp begun(ctx, claim) do
    assert {:ok, {:new, r}} = begin(ctx, claim)
    r
  end

  defp dispatch(ctx, r, group),
    do: machine(ctx, {:dispatch, r.thread_id, r.generation, "worker", group})

  defp bind(ctx, r, native),
    do: machine(ctx, {:turn, {:transition, r, {:bound, native, "model", nil, %{}}}})

  # How a run ends with its turn, as its owner says it.
  defp ending(attrs \\ %{}) do
    Map.merge(
      %{status: "completed", outcome: nil, changes: nil, report: %{"text" => "Done."}},
      attrs
    )
  end

  defp settle(ctx, r, ending, result \\ "completed", release \\ :release),
    do: machine(ctx, {:turn, {:settle, Map.put(r, :run_end, ending), result, release}})

  # A run that worked in Code from its start to `status`.
  defp worked(ctx, id, status \\ "completed", attrs \\ %{}, now \\ %{}) do
    r = begun(ctx, turn(ctx, started(ctx, id, :orchard, attrs), now))
    assert {:ok, :dispatching} = dispatch(ctx, r, 411)
    assert {:ok, :running} = bind(ctx, r, "native-" <> id)
    assert {:ok, _} = settle(ctx, r, ending(%{status: status}))
    assert {:ok, _} = machine(ctx, {:reaped, r.thread_id, r.generation, "worker", 411})
    r
  end

  defp query(ctx, from) do
    {:ok, conn} = Sqlite3.open(:sys.get_state(ctx.store).path, mode: :readonly)

    try do
      select(conn, "SELECT * FROM #{from}")
    after
      :ok = Sqlite3.close(conn)
    end
  end

  # As a change made by an engine this test has no other way to be.
  defp raw(ctx, sql) do
    {:ok, conn} = Sqlite3.open(:sys.get_state(ctx.store).path)

    try do
      :ok = Sqlite3.execute(conn, "PRAGMA busy_timeout=5000;")
      :ok = Sqlite3.execute(conn, sql)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  defp select(conn, sql) do
    {:ok, stmt} = Sqlite3.prepare(conn, sql)
    {:ok, names} = Sqlite3.columns(conn, stmt)
    {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
    :ok = Sqlite3.release(conn, stmt)
    for row <- rows, do: names |> Enum.zip(row) |> Map.new()
  end

  # Every row of the store, one a line with its table first and its empty columns
  # left out: folders by their names, and `now` for what the store's clock says.
  defp rows(ctx) do
    tables = query(ctx, "sqlite_master WHERE type='table' AND name LIKE 'coding_%'")

    for %{"name" => "coding_" <> name} <- tables, row <- query(ctx, "coding_" <> name) do
      columns = for {column, value} <- Enum.sort(row), not is_nil(value), do: {column, value}
      Enum.map_join([name | columns], " ", &plain(ctx, &1))
    end
    |> Enum.sort()
  end

  defp plain(_ctx, table) when is_binary(table), do: table
  defp plain(_ctx, {name, _}) when name in @made_up, do: name <> "=any"
  defp plain(_ctx, {name, value}) when name in @times and is_integer(value), do: name <> "=now"
  defp plain(_ctx, {"created_at", value}) when is_integer(value), do: "created_at=now"

  defp plain(ctx, {name, value}) do
    value = value |> to_string() |> String.replace(ctx.orchard, "/orchard")
    name <> "=" <> String.replace(value, ctx.cellar, "/cellar")
  end

  # What came to be since the test began.
  defp left(ctx), do: Enum.map_join(rows(ctx) -- ctx.base, &(&1 <> "\n"))

  # The one row of a table, its empty columns too.
  defp row(ctx, from) do
    assert [row] = query(ctx, from)
    row
  end

  defp run_row(ctx, id), do: row(ctx, "coding_runs WHERE run_id='#{id}'")
  defp thread(ctx, r), do: row(ctx, "coding_threads WHERE thread_id='#{r.thread_id}'")
  defp checks(ctx), do: query(ctx, "coding_config_reviews")

  defp receipts(ctx),
    do: for(q <- query(ctx, "coding_requests"), into: %{}, do: {q["request_id"], q["phase"]})

  # Every place taken, with what its holder is and how far it got.
  defp places(ctx) do
    for(p <- query(ctx, "coding_reservations"), do: {p["holder"], p["source"], p["state"]})
    |> Enum.sort()
  end

  defp loaded(ctx), do: Map.values(Map.get(:sys.get_state(ctx.store), :loaded, %{}))
  defp locks(ctx), do: for(w <- query(ctx, "coding_writes"), do: {w["root"], w["holder"]})
  defp prove(ctx, group), do: Agent.update(ctx.proofs, &Map.put(&1, group, {:error, :esrch}))

  # A row's line goes on in the lines set in below it.
  defp unwrapped(rows), do: String.replace(rows, "\n  ", " ")

  # The rows of the code as it was before a run could have a turn.
  @run_started ~S"""
  config_reviews baseline={".mcp.json":"before"} directory=/orchard operation=hr_pear
    source=one_shot state=watching
  requests action=run actor=chat:main-1 created_at=now digest=digest-hr_pear expected_rev=0
    generation=hr_pear holder=hr_pear home=home phase=reserved request_id=hr_pear
  reservations generation=hr_pear holder=hr_pear request_id=hr_pear source=one_shot
    state=starting updated_at=now
  runs created_at=2027-01-02T03:04:05Z lineage=chat:main-1 lock_roots_json=["/orchard"]
    run_id=hr_pear status=starting transferred=0 vendor=codex worktree_root=/orchard
  writes holder=hr_pear root=/orchard
  """

  @run_finished ~S"""
  config_reviews baseline={".mcp.json":{"after":"after","before":"before"}} directory=/orchard
    operation=hr_pear source=one_shot state=pending
  requests action=run actor=chat:main-1 created_at=now digest=digest-hr_pear expected_rev=0
    generation=hr_pear holder=hr_pear home=home phase=settled request_id=hr_pear
  reservations boot_id=test-boot generation=hr_pear holder=hr_pear process_group=411
    request_id=hr_pear source=one_shot state=fenced updated_at=now worker_generation=worker
  runs created_at=2027-01-02T03:04:05Z lineage=chat:main-1 lock_roots_json=["/orchard"]
    native_id=native-pear outcome=done run_id=hr_pear status=completed transferred=0
    vendor=codex worktree_root=/orchard
  writes holder=hr_pear root=/orchard
  """

  @turn_begun ~S"""
  changes agent=codex at=now created_at=now event_id=any home=home kind=recap owner=owner
    recap={"title":"A small task","project_id":"project","drops":1} revision=1 seq=1
    subject=recap task_id=task-fig
  config_reviews baseline={".mcp.json":"before"} directory=/orchard operation=turn-fig
    source=code state=watching
  index revision=4 secret=any singleton=1
  offsets ack=0 home=home last_seq=1
  recaps attempts=0 task_id=task-fig turn_at=now
  requests action=start actor=phone created_at=now digest=digest-fig expected_rev=0
    generation=lease-fig holder=thread-fig home=home phase=reserved project_id=project
    request_id=send-fig task_id=task-fig turn_id=turn-fig
  reservations generation=lease-fig holder=thread-fig request_id=send-fig source=code
    state=starting updated_at=now
  row_changes home=home owner=owner removed=0 revision=1 seq=4 task_id=task-fig
  tasks archived=0 folder_id=orchard home=home membership=explicit named=0 owner=owner pinned=0
    primary_thread=thread-fig project_id=project purpose=start revision=1 task_id=task-fig
    title=A small task updated_at=now worktree_root=/orchard
  threads exclusive=0 holder=unknown quiet=0 role=primary source=code task_id=task-fig
    thread_id=thread-fig vendor=codex
  turns actor=phone depth=0 fingerprint=fingerprint intent=start requested_policy={} seq=1
    started_at=now status=reserved steer=1 stopped=0 task_id=task-fig thread_id=thread-fig
    turn_id=turn-fig
  """

  @turn_settled ~S"""
  changes agent=codex at=now created_at=now event_id=any home=home kind=recap outcome=completed
    owner=owner recap={"title":"A small task","project_id":"project","drops":1} revision=2 seq=2
    subject=recap task_id=task-fig
  changes agent=codex at=now created_at=now event_id=any home=home kind=recap owner=owner
    recap={"title":"A small task","project_id":"project","drops":1} revision=1 seq=1
    subject=recap task_id=task-fig
  changes agent=codex at=now created_at=now event_id=any home=home kind=result outcome=completed
    owner=owner revision=2 seq=3 subject=result task_id=task-fig turn_id=turn-fig
  config_reviews baseline={".mcp.json":"before"} directory=/orchard
    observed=PZKLl-9sQXvGW5kv-i_nJrenETZFui3mLU-33mwefmg operation=turn-fig source=code
    state=pending
  index revision=7 secret=any singleton=1
  offsets ack=0 home=home last_seq=3
  recaps attempts=0 due=now outcome=completed task_id=task-fig turn_at=now
  requests action=start actor=phone created_at=now digest=digest-fig expected_rev=0
    generation=lease-fig holder=thread-fig home=home phase=settled project_id=project
    request_id=send-fig task_id=task-fig turn_id=turn-fig
  reservations boot_id=test-boot generation=lease-fig holder=thread-fig process_group=412
    request_id=send-fig source=code state=idle updated_at=now worker_generation=worker
  row_changes home=home owner=owner removed=0 revision=1 seq=4 task_id=task-fig
  row_changes home=home owner=owner removed=0 revision=1 seq=5 task_id=task-fig
  row_changes home=home owner=owner removed=0 revision=1 seq=6 task_id=task-fig
  row_changes home=home owner=owner removed=0 revision=2 seq=7 task_id=task-fig
  tasks archived=0 folder_id=orchard home=home membership=explicit named=0 owner=owner pinned=0
    primary_thread=thread-fig project_id=project purpose=start revision=2 task_id=task-fig
    title=A small task updated_at=now worktree_root=/orchard
  threads effective={} exclusive=0 holder=idle model=model native_id=native-fig observed_at=now
    quiet=0 role=primary source=code task_id=task-fig thread_id=thread-fig vendor=codex
  turns actor=phone depth=0 effective_policy={} ended_at=now fingerprint=fingerprint
    intent=start last_activity=now observed_model=model outcome=completed requested_policy={}
    seq=1 started_at=now status=completed steer=1 stopped=0 task_id=task-fig
    thread_id=thread-fig turn_id=turn-fig
  """

  describe "what goes on as before" do
    test "a run that goes through an adapter leaves the rows it always did", ctx do
      started(ctx, "hr_pear")
      assert left(ctx) == unwrapped(@run_started)
      assert {:ok, :dispatching} = machine(ctx, {:dispatch, "hr_pear", "hr_pear", "worker", 411})
      assert {:ok, :recorded} = one_shot(ctx, {:running, "hr_pear"})
      assert {:ok, :recorded} = one_shot(ctx, {:session, "hr_pear", "native-pear"})
      finish = {:finish, "hr_pear", "completed", "done", changes(ctx.orchard)}
      assert {:ok, {:recorded, "completed"}} = one_shot(ctx, finish)
      again = {:finish, "hr_pear", "failed", "late", changes(ctx.orchard)}
      assert {:ok, {:recorded, "completed"}} = one_shot(ctx, again)
      assert left(ctx) == unwrapped(@run_finished)
      assert {:ok, :released} = machine(ctx, {:reaped, "hr_pear", "hr_pear", "worker", 411})
      assert places(ctx) == [] and locks(ctx) == []
    end

    test "the owner's own turn leaves the rows it always did", ctx do
      r = begun(ctx, code(ctx, "fig", :orchard))
      assert left(ctx) == unwrapped(@turn_begun)
      assert {:ok, :dispatching} = dispatch(ctx, r, 412)
      assert {:ok, :running} = bind(ctx, r, "native-fig")
      ended = Map.put(r, :after_config, %{ctx.orchard => %{@file_name => "after"}})
      assert {:ok, _} = machine(ctx, {:turn, {:settle, ended, "completed", :idle}})
      assert left(ctx) == unwrapped(@turn_settled)
    end

    # A session of an adapter's run stays what it is as its owner goes on in it.
    test "the owner's message in a session an adapter's run made moves neither", ctx do
      started(ctx, "hr_pear")
      assert {:ok, :recorded} = one_shot(ctx, {:session, "hr_pear", "native-pear"})
      assert {:ok, _} = one_shot(ctx, {:finish, "hr_pear", "completed", nil})

      found = %{
        native_id: "native-pear",
        source: "exec",
        updated_at: 1_798_859_045,
        title: "Count the pears",
        cwd: ctx.orchard,
        root: ctx.orchard,
        folder_id: "orchard",
        project_id: "project",
        source_path: "/sessions/pear"
      }

      assert {:ok, 1} = machine(ctx, {:catalog, {:delta, ctx.source, [found]}})
      thread = row(ctx, "coding_threads")
      assert thread["source"] == "one_shot"
      r = %{thread_id: thread["thread_id"], task_id: thread["task_id"]}
      assert {:ok, {:new, _}} = write(ctx, "fig", r)
      assert thread(ctx, r)["source"] == "one_shot"
      assert run_row(ctx, "hr_pear")["transferred"] == 0
      assert {:ok, "native-pear"} = one_shot(ctx, {:resume, run(ctx, "hr_plum"), :latest})
    end
  end

  describe "a run's turn begins" do
    test "on the run's own place, under a session of the run's", ctx do
      run = started(ctx, "hr_pear")
      assert places(ctx) == [{"hr_pear", "one_shot", "starting"}]
      assert locks(ctx) == [{ctx.orchard, "hr_pear"}]
      r = begun(ctx, turn(ctx, run))

      assert %{thread_id: "thread-hr_pear", turn_id: "turn-hr_pear", revision: 1} = r
      assert r.actor == "chat:main-1" and r.request_id == "turn.hr_pear"
      assert places(ctx) == [{"thread-hr_pear", "one_shot", "starting"}]
      assert row(ctx, "coding_reservations")["generation"] == "lease-hr_pear"
      assert row(ctx, "coding_reservations")["request_id"] == "turn.hr_pear"
      assert locks(ctx) == [{ctx.orchard, "thread-hr_pear"}]
      assert receipts(ctx) == %{"hr_pear" => "reserved", "turn.hr_pear" => "reserved"}
      assert thread(ctx, r)["source"] == "one_shot"
      assert %{"intent" => "start", "status" => "reserved"} = row(ctx, "coding_turns")

      session = Map.take(run_row(ctx, "hr_pear"), ~w(task_id thread_id turn_id status report))

      assert session == %{
               "task_id" => "task-hr_pear",
               "thread_id" => "thread-hr_pear",
               "turn_id" => "turn-hr_pear",
               "status" => "starting",
               "report" => nil
             }

      # The one check is the run's own, and no recap begins to wait.
      assert [%{"source" => "one_shot", "operation" => "hr_pear"}] = checks(ctx)
      assert query(ctx, "coding_recaps") == [] and query(ctx, "coding_changes") == []
    end

    test "once, however often its begin is sent", ctx do
      claim = turn(ctx, started(ctx, "hr_pear"))
      r = begun(ctx, claim)
      before = rows(ctx)
      assert {:ok, {:duplicate, ^r}} = begin(ctx, claim)
      assert {:error, :request_conflict} = begin(ctx, %{claim | digest: "another"})
      assert rows(ctx) == before
    end

    test "under a key of its own, never the run's", ctx do
      claim = turn(ctx, started(ctx, "hr_pear"))
      before = rows(ctx)
      assert {:error, :invalid_claim} = begin(ctx, %{claim | request_id: "hr_pear"})
      assert {:error, :invalid_claim} = begin(ctx, %{claim | request_id: "turn.hr_plum"})
      assert {:error, :invalid_claim} = begin(ctx, %{claim | actor: "chat:another"})
      assert rows(ctx) == before
      assert {:ok, {:new, _}} = begin(ctx, claim)
    end

    test "to start a session or go on in one, in the run's own folder alone", ctx do
      claim = turn(ctx, started(ctx, "hr_pear"))
      before = rows(ctx)

      for action <- ~w(build fork compact),
          do: assert({:error, :invalid_claim} = begin(ctx, %{claim | action: action}))

      two = %{claim | roots: [ctx.orchard, ctx.cellar]}
      assert {:error, :invalid_claim} = begin(ctx, two)
      assert {:error, :invalid_claim} = begin(ctx, Map.put(claim, :extra_folders, ["cellar"]))
      assert {:error, :invalid_claim} = begin(ctx, Map.delete(claim, :run_id))
      assert rows(ctx) == before
      assert {:ok, {:new, _}} = begin(ctx, Map.put(claim, :extra_folders, []))
    end

    test "only for a run that was admitted there, is at work and has had none", ctx do
      unknown = turn(ctx, run(ctx, "hr_fig"))
      assert {:error, :unknown_run} = begin(ctx, unknown)

      cancelled = started(ctx, "hr_plum")
      assert {:ok, _} = one_shot(ctx, {:finish, "hr_plum", "cancelled", nil})
      assert {:error, :run_ended} = begin(ctx, turn(ctx, cancelled))

      run = started(ctx, "hr_pear")
      other = turn(ctx, run, %{agent: "claude"})
      assert {:error, :binding_mismatch} = begin(ctx, other)
      place = %{roots: [ctx.cellar], cwd: ctx.cellar, folder_id: "cellar"}
      assert {:error, :binding_mismatch} = begin(ctx, turn(ctx, run, place))
      assert query(ctx, "coding_turns") == [] and query(ctx, "coding_tasks") == []
      assert places(ctx) == [{"hr_pear", "one_shot", "starting"}]

      _r = begun(ctx, turn(ctx, run))
      before = rows(ctx)
      names = %{holder: "thread-2", task_id: "task-2", turn_id: "turn-2", actor: "chat:main-2"}
      assert {:error, :run_has_turn} = begin(ctx, turn(ctx, run, names))
      assert rows(ctx) == before
    end

    test "where the owner approved the folder", ctx do
      run = started(ctx, "hr_pear")
      before = rows(ctx)
      assert {:error, :access_required} = begin(ctx, turn(ctx, run, %{folder_revision: 1}))
      assert rows(ctx) == before
    end

    test "on a place no process was started on, in a session nothing holds", ctx do
      r = worked(ctx, "hr_pear")
      assert {:ok, {:new, _}} = write(ctx, "fig", r)
      run = started(ctx, "hr_plum", :cellar)
      held = turn(ctx, run, %{holder: "thread-hr_pear"})
      before = rows(ctx)
      assert {:error, :holder_busy} = begin(ctx, held)
      assert rows(ctx) == before

      assert {:ok, :dispatching} = machine(ctx, {:dispatch, "hr_plum", "hr_plum", "worker", 413})
      before = rows(ctx)
      assert {:error, :stale_generation} = begin(ctx, turn(ctx, run))
      assert rows(ctx) == before
    end

    test "and keeps the folder from another run until its process is gone", ctx do
      locked = {:error, {:workspace_locked, ctx.orchard}}
      second = run(ctx, "hr_plum")
      r = begun(ctx, turn(ctx, started(ctx, "hr_pear")))
      assert start(ctx, second) == locked
      assert {:ok, :dispatching} = dispatch(ctx, r, 411)
      assert start(ctx, second) == locked
      assert {:ok, :running} = bind(ctx, r, "native-pear")
      assert start(ctx, second) == locked
      assert {:ok, _} = settle(ctx, r, ending())
      assert places(ctx) == [{"thread-hr_pear", "one_shot", "fenced"}]
      assert start(ctx, second) == locked
      assert {:ok, :freed} = machine(ctx, {:reaped, r.thread_id, r.generation, "worker", 411})
      assert places(ctx) == [] and locks(ctx) == []
      assert start(ctx, second) == {:ok, :reserved}
    end

    test "and the count of runs stays as it was, as does every place of Code's", ctx do
      kept = begun(ctx, code(ctx, "fig", :orchard, %{limit: 1}))
      assert {:ok, :dispatching} = dispatch(ctx, kept, 412)
      assert {:ok, _} = machine(ctx, {:turn, {:settle, kept, "completed", :idle}})

      [one, two] = [started(ctx, "hr_pear"), started(ctx, "hr_plum", :cellar)]
      File.mkdir_p!(Path.join(ctx.orchard, "../shed"))
      {:ok, [shed]} = Workspace.physical_roots([Path.join(ctx.orchard, "../shed")])
      third = run(Map.put(ctx, :shed, shed), "hr_fig", :shed)
      assert start(ctx, third) == {:error, :max_active}

      for {run, limit} <- [{one, 1}, {two, 2}] do
        assert {:ok, {:new, _}} = begin(ctx, turn(ctx, run, %{limit: limit}))
        assert start(ctx, third) == {:error, :max_active}
      end

      assert places(ctx) == [
               {"thread-fig", "code", "idle"},
               {"thread-hr_pear", "one_shot", "starting"},
               {"thread-hr_plum", "one_shot", "starting"}
             ]
    end

    test "and its dispatch is that of the turn, in the session's name", ctx do
      r = begun(ctx, turn(ctx, started(ctx, "hr_pear")))
      stale = {:dispatch, "hr_pear", "hr_pear", "worker", 411}
      assert {:error, :stale_generation} = machine(ctx, stale)
      assert {:ok, :dispatching} = dispatch(ctx, r, 411)
      assert receipts(ctx) == %{"hr_pear" => "reserved", "turn.hr_pear" => "dispatching"}
      assert row(ctx, "coding_turns")["status"] == "dispatching"
      assert places(ctx) == [{"thread-hr_pear", "one_shot", "running"}]
    end

    test "and the session its harness opens is the run's from then on", ctx do
      r = begun(ctx, turn(ctx, started(ctx, "hr_pear")))
      assert {:ok, :dispatching} = dispatch(ctx, r, 411)
      assert {:ok, :running} = bind(ctx, r, "native-pear")
      assert run_row(ctx, "hr_pear")["native_id"] == "native-pear"
      assert thread(ctx, r)["native_id"] == "native-pear"
    end

    test "and a run admitted to go on in one session binds no other", ctx do
      run = started(ctx, "hr_pear")
      raw(ctx, "UPDATE coding_runs SET native_id='native-plum'")
      r = begun(ctx, turn(ctx, run))
      assert {:ok, :dispatching} = dispatch(ctx, r, 411)
      before = rows(ctx)
      assert {:error, :unknown_thread} = bind(ctx, r, "native-pear")
      assert rows(ctx) == before
    end
  end

  # The owner took back their approval of the orchard, and the cellar's stands.
  describe "in a folder the owner has not approved" do
    setup ctx do
      assert {:ok, {:revoked, ["orchard"]}} =
               machine(ctx, {:catalog, {:ungrant, ctx.source, "orchard", 2}})

      %{now: %{folder_revision: 3}}
    end

    test "a run's turn begins and goes on, and the owner's does not", ctx do
      run = started(ctx, "hr_pear")
      assert may_work_in(ctx, turn(ctx, run, ctx.now)) == {:ok, :its_own}
      r = begun(ctx, turn(ctx, run, ctx.now))
      assert {:ok, :dispatching} = dispatch(ctx, r, 411)
      assert {:ok, :running} = bind(ctx, r, "native-pear")
      assert {:ok, _} = settle(ctx, r, ending())
      prove(ctx, 411)
      assert {:ok, %{released: 1}} = machine(ctx, :recheck_fences)

      before = rows(ctx)
      go_on = %{action: "continue", holder: r.thread_id, task_id: r.task_id}
      go_on = Map.merge(go_on, %{expected_rev: revision(ctx, r), folder_revision: 3})
      assert {:error, :access_required} = begin(ctx, code(ctx, "fig", :orchard, ctx.now))
      assert {:error, :access_required} = begin(ctx, code(ctx, "fig", :orchard, go_on))
      assert rows(ctx) == before
      assert {:ok, {:new, _}} = begin(ctx, follow(ctx, started(ctx, "hr_plum"), r, ctx.now))
    end

    test "a run's turn begins in its own alone, as that is now", ctx do
      run = started(ctx, "hr_pear")
      before = rows(ctx)
      press = ctx.orchard <> "/press"

      for {other, why} <- [
            {%{folder_revision: 2}, :access_required},
            {%{profile: "another"}, :access_required},
            {%{cwd: press}, :access_required},
            {%{folder_id: "shed"}, :access_required}
          ] do
        claim = turn(ctx, run, Map.merge(ctx.now, other))
        assert {other, begin(ctx, claim)} == {other, {:error, why}}
      end

      assert rows(ctx) == before

      # The cellar is listed, whether it is approved or not, and is none of the run's. Its root
      # may say so, or may be the run's own.
      cellar = %{folder_id: "cellar", cwd: ctx.cellar}
      asked = fn now, roots -> turn(ctx, run, Map.merge(cellar, %{now | roots: roots})) end
      approved = %{folder_revision: 2, roots: []}

      for roots <- [[ctx.cellar], [ctx.orchard]],
          do: assert(begin(ctx, asked.(approved, roots)) == {:error, :binding_mismatch})

      take_back = {:catalog, {:ungrant, ctx.source, "cellar", 2}}
      assert {:ok, {:revoked, ["cellar"]}} = machine(ctx, take_back)
      waits = %{approved | folder_revision: 3}

      for roots <- [[ctx.cellar], [ctx.orchard]],
          do: assert(begin(ctx, asked.(waits, roots)) == {:error, :binding_mismatch})

      assert query(ctx, "coding_turns") == []
    end

    test "and before it, the run's row says which that is", ctx do
      own = turn(ctx, started(ctx, "hr_pear"))
      before = rows(ctx)
      assert may_work_in(ctx, own) == {:ok, :its_own}
      assert may_work_in(ctx, %{own | cwd: ctx.orchard <> "/press"}) == {:ok, :its_own}

      for {other, why} <- [
            {%{roots: [ctx.cellar], cwd: ctx.cellar}, :binding_mismatch},
            {%{cwd: ctx.cellar}, :binding_mismatch},
            {%{cwd: ctx.orchard <> "-2"}, :binding_mismatch},
            {%{agent: "claude"}, :binding_mismatch},
            {%{actor: "chat:another"}, :invalid_claim},
            {%{run_id: "hr_fig"}, :unknown_run}
          ],
          do: assert({other, may_work_in(ctx, Map.merge(own, other))} == {other, {:error, why}})

      assert rows(ctx) == before
      begun(ctx, Map.merge(own, ctx.now))
      assert may_work_in(ctx, own) == {:error, :run_has_turn}
      over = turn(ctx, started(ctx, "hr_plum", :cellar))
      assert {:ok, _} = one_shot(ctx, {:finish, "hr_plum", "failed", "timeout"})
      assert may_work_in(ctx, over) == {:error, :run_ended}
    end

    test "a run's session is opened by name, and never where every other one is", ctx do
      r = worked(ctx, "hr_pear", "completed", %{}, ctx.now)
      strict = {:open, ctx.source, r.task_id}
      assert machine(ctx, {:catalog, strict}) == {:error, :access_required}
      assert {:ok, {:unapproved, seen}} = looked_at(ctx, r)
      assert %{of_run: true, restriction: "access_required", folder_revision: 3} = seen
      assert seen.allowed_actions == ~w(open grant forget)

      # Where the folder is approved it is the same one that the strict way opens.
      approve = {:catalog, {:grant, ctx.source, "orchard", 3}}
      assert {:ok, :approved} = machine(ctx, approve)
      assert {:ok, %{restriction: nil} = open} = machine(ctx, {:catalog, strict})
      assert looked_at(ctx, r) == {:ok, open}
    end

    test "no other session is opened by it", ctx do
      r = worked(ctx, "hr_pear", "completed", %{}, ctx.now)
      assert looked_at(ctx, %{task_id: "nobody"}) == {:error, :not_found}
      guest = {:catalog, {:look, %{ctx.source | owner: "guest"}, r.task_id}}
      assert machine(ctx, guest) == {:error, :not_found}

      # One the owner went on in, whatever its row came from.
      raw(ctx, "UPDATE coding_threads SET source='code'")
      assert looked_at(ctx, r) == {:error, :access_required}
      raw(ctx, "UPDATE coding_threads SET source='one_shot'")
      assert {:ok, {:unapproved, _}} = looked_at(ctx, r)

      # And one that an adapter's run left has such a source, and had no turn of a run's.
      raw(ctx, "UPDATE coding_runs SET turn_id=NULL")
      assert thread(ctx, r)["source"] == "one_shot"
      assert looked_at(ctx, r) == {:error, :access_required}
    end
  end

  describe "a run's turn ends" do
    setup ctx do
      r = begun(ctx, turn(ctx, started(ctx, "hr_pear")))
      {:ok, :dispatching} = dispatch(ctx, r, 411)
      {:ok, :running} = bind(ctx, r, "native-pear")
      %{r: r}
    end

    test "and so does the run, with what it changed and what it reports", %{r: r} = ctx do
      # What it changed is said of a folder as the run knew it.
      spelled = Path.join(ctx.cellar, "../orchard-link")
      File.ln_s!(ctx.orchard, spelled)

      ending =
        ending(%{outcome: "no_result", changes: changes(spelled), report: %{"text" => "Done."}})

      assert {:ok, _} = settle(ctx, r, ending)

      assert %{"status" => "completed", "outcome" => "no_result", "transferred" => 0} =
               run_row(ctx, "hr_pear")

      assert receipts(ctx) == %{"hr_pear" => "settled", "turn.hr_pear" => "settled"}
      assert %{"status" => "completed", "outcome" => "completed"} = row(ctx, "coding_turns")
      assert query(ctx, "coding_recaps") == []

      # What it changed waits for the chat's own word, as any run's does.
      assert [%{"source" => "one_shot", "state" => "pending"} = check] = checks(ctx)
      assert check["directory"] == ctx.orchard
      assert check["baseline"] == Jason.encode!(changes(ctx.orchard)[ctx.orchard])
      accept = {:config_review, {:resolve_run, "hr_pear", :accepted}}
      assert {:ok, 1} = machine(ctx, accept)
      assert [%{"state" => "accepted"}] = checks(ctx)
    end

    # A turn that ends where it was asked something, and signed out, would be told of both.
    test "and Code tells the home no outcome of it, and its owner's next as ever",
         %{r: r} = ctx do
      assert {:ok, %{kind: "request"}} = asked(ctx, r, "ask-1")
      assert told(ctx) == [{"request", "turn-hr_pear", "ask-1"}]
      signed_out = Map.put(r, :failure, "signed_out")
      assert {:ok, _} = settle(ctx, signed_out, ending(%{status: "failed"}), "failed")
      assert [withdrawn] = told(ctx) -- [{"request", "turn-hr_pear", "ask-1"}]
      assert withdrawn == {"resolved", "turn-hr_pear", "ask-1"}
      assert row(ctx, "coding_questions")["state"] == "expired"

      assert {:ok, _} = machine(ctx, {:reaped, r.thread_id, r.generation, "worker", 411})
      before = told(ctx)
      assert {:ok, {:new, sent}} = write(ctx, "fig", r)
      own = {:turn, {:settle, Map.put(sent, :failure, "signed_out"), "failed", :release}}
      assert {:ok, %{kind: "result", outcome: "failed"}} = machine(ctx, own)
      told = for {kind, _, _} = one <- told(ctx) -- before, kind != "recap", do: one
      assert told == [{"result", "turn-fig", "result"}, {"login", "turn-fig", "login.codex"}]
    end

    test "and a run that changed nothing leaves no check", %{r: r} = ctx do
      assert {:ok, _} = settle(ctx, r, ending())
      assert checks(ctx) == []
    end

    test "and its place is never kept for a next turn", %{r: r} = ctx do
      assert {:ok, _} = settle(ctx, r, ending(), "completed", :idle)
      assert places(ctx) == [{"thread-hr_pear", "one_shot", "fenced"}]
      prove(ctx, 411)
      assert {:ok, %{released: 1}} = machine(ctx, :recheck_fences)
      assert places(ctx) == [] and locks(ctx) == []

      # One whose process is gone by then has nothing to prove.
      r = begun(ctx, turn(ctx, started(ctx, "hr_plum")))
      assert {:ok, _} = settle(ctx, r, ending(%{status: "failed"}), "failed", :idle)
      assert places(ctx) == []
    end

    # The store knows each session that stays loaded by who owns it, here the test.
    test "and its session is none of those that stay loaded", ctx do
      watched = %{observe: %{}}
      r = begun(ctx, turn(ctx, started(ctx, "hr_plum", :cellar), watched))
      assert {:ok, _} = settle(ctx, r, ending(), "completed", :idle)
      assert loaded(ctx) == []

      sent = begun(ctx, code(ctx, "fig", :cellar, watched))
      assert {:ok, _} = machine(ctx, {:turn, {:settle, sent, "completed", :idle}})
      assert loaded(ctx) == [{"thread-fig", "lease-fig", self()}]
    end

    test "and nothing ends on an end it can't keep", %{r: r} = ctx do
      before = rows(ctx)
      long = %{"text" => String.duplicate("a", 131_072)}
      assert {:error, :report_too_large} = settle(ctx, r, ending(%{report: long}))

      for wrong <- [
            %{status: "running"},
            %{status: nil},
            %{outcome: :done},
            %{changes: []},
            %{report: nil},
            %{report: %{"text" => {:a, :b}}}
          ],
          do: assert({:error, :invalid_run_end} = settle(ctx, r, ending(wrong)))

      assert rows(ctx) == before
      fits = %{"text" => String.duplicate("a", 131_072 - 11)}
      assert {:ok, _} = settle(ctx, r, ending(%{report: fits}))
    end

    # JSON writes some bytes as six, so a text can be within its own size and far over what the
    # store takes. No turn has all of these at once.
    test "and the largest report there can be is one it takes", %{r: r} = ctx do
      wide = &String.duplicate(<<1>>, &1)
      reply = wide.(6_892) <> ~S("") <> String.duplicate("a", Run.result_text_max() - 6_894)
      place = %{model: %{label: wide.(200), names: []}, minutes: 1, used: 100}
      limit = Map.merge(place, %{opens_at: 99_999_999_999, mark: :used_up})
      counts = for key <- ~w(input output cached reasoning total), do: {key, 10 ** 60}

      # Two steps of these sizes are all there is room for.
      step = %{title: wide.(200), detail: wide.(305), by: :nobody}

      known = %{
        reply: reply,
        words: wide.(511) <> "abcd",
        native_id: wide.(256) <> String.duplicate("a", 62),
        model: wide.(266) <> "ab",
        usage: Map.new([{"scope", "thread"} | counts]),
        refused: %{nobody: 10 ** 18, owner: 10 ** 18, steps: [step, step]}
      }

      used_up = Map.merge(known, %{reason: "quota", plan: {:used_up, List.duplicate(limit, 32)}})
      unread = Map.put(known, :plan, :no_answer)
      late = Map.put(known, :reason, "timeout")

      turns = [{"completed", unread}, {"failed", used_up}, {"interrupted", late}]
      [one | more] = for {how, known} <- turns, do: ends(ctx, how, known).report
      report = Enum.reduce(more, one, &Map.merge/2)
      assert Map.take(report, ~w(reply words native_id model usage refused)a) == known
      assert [_, _ | _] = report.limits
      assert %{plan_unread: true, limit_minutes: 30} = report
      assert byte_size(Jason.encode!(report)) in 120_000..131_072
      assert {:ok, _} = settle(ctx, r, ending(%{report: report}))

      # And nothing longer is kept whole.
      longer = Map.new(Map.delete(known, :refused), fn {part, value} -> {part, longer(value)} end)
      %{report: cut} = ends(ctx, "failed", longer)

      for part <- ~w(words native_id model)a,
          do: assert(byte_size(cut[part]) < byte_size(longer[part]))

      refute is_map_key(cut, :usage)
      assert %{report: %{reply: reply}} = ends(ctx, "completed", longer)
      assert byte_size(reply) < 20_000
    end

    # Each of them is from outside for whoever reads the report, and is checked there.
    test "and the refused steps it keeps are ones that a reader of it takes", ctx do
      wide = &String.duplicate(<<1>>, &1)
      widest = %{step: %{title: wide.(200), detail: wide.(400)}}
      short = %{step: %{title: "Run a command", detail: "paper crease"}}

      for {card, kept} <- [{widest, 1}, {short, 32}] do
        refused =
          Enum.reduce(1..40, Executor.OneShot.none_refused(), fn _, so_far ->
            Executor.OneShot.refused(so_far, card, :nobody)
          end)

        known = %{reply: "A folded crane.", refused: refused}
        assert %{report: %{refused: written}} = ends(ctx, "completed", known)
        assert %{nobody: 40, owner: 0, steps: steps} = written
        assert length(steps) == kept
        assert written |> Jason.encode!() |> Jason.decode!() |> Executor.OneShot.refused?()
      end
    end

    test "and a cut reply ends with a whole letter", ctx do
      reply = String.duplicate("\u{20AC}", 30_000)
      assert %{report: %{reply: cut}} = ends(ctx, "completed", %{reply: reply})
      assert cut == String.duplicate("\u{20AC}", div(Run.result_text_max(), 3))
    end

    test "and only a run's turn takes a run's end", ctx do
      r = begun(ctx, code(ctx, "fig", :cellar))
      before = rows(ctx)
      assert {:error, :invalid_run_end} = settle(ctx, r, ending())
      assert rows(ctx) == before
    end

    test "and until then nobody else ends the run", %{r: r} = ctx do
      before = rows(ctx)
      finish = {:finish, "hr_pear", "cancelled", "stopped", changes(ctx.orchard)}
      assert {:error, :turn_open} = one_shot(ctx, finish)
      assert rows(ctx) == before

      assert {:ok, _} = settle(ctx, r, ending())
      ended = rows(ctx)
      assert {:ok, {:recorded, "completed"}} = one_shot(ctx, finish)
      assert rows(ctx) == ended
      assert {:error, :already_terminal} = settle(ctx, r, ending(%{status: "failed"}), "failed")
      assert rows(ctx) == ended
    end

    test "and its end reads the same until the home has the report", %{r: r} = ctx do
      open = %{
        run_id: "hr_pear",
        status: "starting",
        outcome: nil,
        native_id: "native-pear",
        task_id: "task-hr_pear",
        thread_id: "thread-hr_pear",
        turn_id: "turn-hr_pear",
        report: nil
      }

      assert one_shot(ctx, {:read, "hr_pear"}) == {:ok, open}
      assert {:ok, _} = settle(ctx, r, ending(%{status: "blocked", outcome: "policy"}), "failed")
      ended = %{open | status: "blocked", outcome: "policy", report: %{"text" => "Done."}}
      for _ <- 1..2, do: assert(one_shot(ctx, {:read, "hr_pear"}) == {:ok, ended})
      assert one_shot(ctx, :untaken) == {:ok, ["hr_pear"]}
      for _ <- 1..2, do: assert({:ok, :taken} = one_shot(ctx, {:report_taken, "hr_pear"}))
      assert one_shot(ctx, :untaken) == {:ok, []}
      assert one_shot(ctx, {:read, "hr_pear"}) == {:ok, %{ended | report: nil}}
      assert run_row(ctx, "hr_pear")["report"] == nil
      assert {:error, :not_found} = one_shot(ctx, {:read, "hr_fig"})
      assert {:error, :not_found} = one_shot(ctx, {:report_taken, "hr_fig"})
    end
  end

  # The turn of `hr_pear` asks its owner something.
  defp asked(ctx, r, id) do
    question = {:question, id, "digest", "worker"}
    machine(ctx, {:turn, {:transition, r, question}})
  end

  # What waits for the home, as it is to hear it.
  defp told(ctx) do
    for c <- query(ctx, "coding_changes ORDER BY seq"),
        do: {c["kind"], c["turn_id"], c["subject"]}
  end

  # What the turn of `hr_pear` is recorded with, which its live owner asks as it ends.
  defp ends(ctx, how, known) do
    run = %{id: "hr_pear", lineage: "chat:main-1", limit_ms: 30 * 60_000}

    none = %{
      reason: nil,
      reply: nil,
      words: nil,
      native_id: nil,
      model: nil,
      usage: nil,
      plan: nil,
      refused: Executor.OneShot.none_refused()
    }

    Executor.OneShot.ended(%{store: ctx.store, run: run}, %{}, how, Map.merge(none, known))
  end

  defp longer(text) when is_binary(text), do: <<1>> <> text
  defp longer(counts) when is_map(counts), do: Map.put(counts, "input", 10 ** 400)

  test "the end of a run without a turn reads as it is", ctx do
    started(ctx, "hr_pear")
    assert {:ok, _} = one_shot(ctx, {:finish, "hr_pear", "failed", "exit_status"})
    assert {:ok, end_of_run} = one_shot(ctx, {:read, "hr_pear"})
    assert %{status: "failed", outcome: "exit_status", turn_id: nil, report: nil} = end_of_run
  end

  describe "a run's turn that nobody ended" do
    test "was never dispatched: its run is interrupted and its place free", ctx do
      r = begun(ctx, turn(ctx, started(ctx, "hr_pear")))
      assert {:ok, 1} = machine(ctx, {:turn, :recover})
      assert {:ok, "interrupted"} = machine(ctx, {:turn, {:state, r}})
      assert places(ctx) == [] and locks(ctx) == []
      assert_lost(ctx)
    end

    test "was dispatched: its run is interrupted and its place held until proof", ctx do
      r = begun(ctx, turn(ctx, started(ctx, "hr_pear")))
      assert {:ok, :dispatching} = dispatch(ctx, r, 411)
      assert {:ok, 1} = machine(ctx, {:turn, :recover})
      assert {:ok, "unknown"} = machine(ctx, {:turn, {:state, r}})
      assert places(ctx) == [{"thread-hr_pear", "one_shot", "fenced"}]
      assert {:error, {:workspace_locked, _}} = start(ctx, run(ctx, "hr_plum"))
      prove(ctx, 411)
      assert {:ok, %{released: 1}} = machine(ctx, :recheck_fences)
      assert places(ctx) == [] and locks(ctx) == []
      assert_lost(ctx)
    end

    test "lost its owner while Fermix ran", ctx do
      r = begun(ctx, turn(ctx, started(ctx, "hr_pear")))
      assert {:ok, {"interrupted", _}} = machine(ctx, {:turn, {:abandon, r}})
      assert places(ctx) == []
      assert_lost(ctx)
    end

    test "withdraws what it asked, and tells no outcome", ctx do
      r = begun(ctx, turn(ctx, started(ctx, "hr_pear")))
      assert {:ok, :dispatching} = dispatch(ctx, r, 411)
      assert {:ok, :running} = bind(ctx, r, "native-pear")
      assert {:ok, _} = asked(ctx, r, "ask-1")
      assert {:ok, 1} = machine(ctx, {:turn, :recover})
      assert for({kind, _, _} <- told(ctx), do: kind) == ["request", "resolved"]
    end

    # The harness's own record says how it ended, which the computer reads later.
    test "has its outcome learned later, which is told of its owner's turn alone", ctx do
      r = ran(ctx, "hr_pear", "turn-1", "unknown")
      assert learned(ctx, "1:10:1", "completed") == {:ok, 1}
      assert row(ctx, "coding_turns")["status"] == "completed"
      assert run_row(ctx, "hr_pear")["status"] == "interrupted"
      assert told(ctx) == []

      assert {:ok, {:new, sent}} = write(ctx, "fig", r)
      own(ctx, sent, "turn-2", "unknown")
      assert learned(ctx, "1:20:2", "completed") == {:ok, 1}
      told = for {kind, turn, _} <- told(ctx), kind != "recap", do: {kind, turn}
      assert told == [{"result", "turn-fig"}, {"result", "turn-fig"}]
    end

    test "holds back no other when it can't settle", ctx do
      stuck = begun(ctx, turn(ctx, started(ctx, "hr_pear")))
      _r = begun(ctx, turn(ctx, started(ctx, "hr_plum", :cellar)))
      raw(ctx, "DELETE FROM coding_reservations WHERE holder='thread-hr_pear'")
      log = capture_log(fn -> assert {:ok, 1} = machine(ctx, {:turn, :recover}) end)
      assert log =~ "could not settle interrupted request turn.hr_pear"
      assert {:ok, "reserved"} = machine(ctx, {:turn, {:state, stuck}})
      assert run_row(ctx, "hr_pear")["status"] == "starting"
      assert run_row(ctx, "hr_plum")["status"] == "interrupted"
    end

    # An engine without these runs ends the turn as any turn of Code's, and knows of no
    # run to end: that leaves one at work whose turn is over.
    test "was ended by an engine that knows no such runs: the run ends alone", ctx do
      r = begun(ctx, turn(ctx, started(ctx, "hr_pear")))
      assert {:ok, :dispatching} = dispatch(ctx, r, 411)
      raw(ctx, "UPDATE coding_runs SET turn_id=NULL")
      assert {:ok, _} = machine(ctx, {:turn, {:settle, r, "unknown", :fence}})
      raw(ctx, "UPDATE coding_runs SET turn_id='turn-hr_pear'")
      assert %{"hr_pear" => "reserved"} = receipts(ctx)
      _next = started(ctx, "hr_plum", :cellar)

      finish = {:finish, "hr_pear", "interrupted", nil, changes(ctx.orchard)}
      assert {:ok, {:recorded, "interrupted"}} = one_shot(ctx, finish)
      assert %{"status" => "interrupted", "outcome" => nil} = run_row(ctx, "hr_pear")
      assert %{"hr_pear" => "settled", "hr_plum" => "reserved"} = receipts(ctx)
      # What is left of its place is the session's, and stays until the proof.
      assert places(ctx) == [
               {"hr_plum", "one_shot", "starting"},
               {"thread-hr_pear", "one_shot", "fenced"}
             ]

      assert [%{"state" => "pending"}] =
               query(ctx, "coding_config_reviews WHERE operation='hr_pear'")

      ended = rows(ctx)
      assert {:ok, {:recorded, "interrupted"}} = one_shot(ctx, finish)
      assert rows(ctx) == ended
    end
  end

  # As any run that got lost: interrupted, and its check open until the home's own end of
  # it says what changed, which is once.
  defp assert_lost(ctx) do
    lost = %{"status" => "interrupted", "outcome" => nil, "report" => nil}
    assert Map.take(run_row(ctx, "hr_pear"), Map.keys(lost)) == lost
    assert %{"hr_pear" => "settled", "turn.hr_pear" => "settled"} = receipts(ctx)
    assert query(ctx, "coding_recaps") == []
    assert told(ctx) == []
    assert [%{"source" => "one_shot", "state" => "watching"}] = checks(ctx)

    finish = {:finish, "hr_pear", "interrupted", nil, changes(ctx.orchard)}
    assert {:ok, {:recorded, "interrupted"}} = one_shot(ctx, finish)
    assert [%{"state" => "pending", "directory" => dir}] = checks(ctx)
    assert dir == ctx.orchard
    ended = rows(ctx)
    assert {:ok, {:recorded, "interrupted"}} = one_shot(ctx, finish)
    assert rows(ctx) == ended
  end

  describe "a run that follows up" do
    test "goes on in the session its chat's last run left", ctx do
      r = worked(ctx, "hr_pear")
      next = run(ctx, "hr_plum")
      assert {:ok, native} = one_shot(ctx, {:resume, next, :latest})
      assert native == "native-hr_pear"
      next = started(ctx, "hr_plum", :orchard, %{resume: native})
      claim = follow(ctx, next, r)
      assert may_go_on(ctx, claim) == {:ok, :its_own}
      r = begun(ctx, claim)
      assert %{thread_id: "thread-hr_pear", task_id: "task-hr_pear"} = r
      assert places(ctx) == [{"thread-hr_pear", "one_shot", "starting"}]
      assert thread(ctx, r)["source"] == "one_shot"
      assert run_row(ctx, "hr_plum")["thread_id"] == "thread-hr_pear"
      assert {:ok, :dispatching} = dispatch(ctx, r, 412)
      assert {:ok, :running} = bind(ctx, r, "native-hr_pear")
      assert {:ok, _} = settle(ctx, r, ending())
      assert %{"status" => "completed", "turn_id" => "turn-hr_plum"} = run_row(ctx, "hr_plum")
    end

    test "goes on in no session of another chat's", ctx do
      r = worked(ctx, "hr_pear")
      other = started(ctx, "hr_plum", :orchard, %{origin_session_id: "main-2"})
      assert refused_as_not_its_own(ctx, follow(ctx, other, r))
    end

    test "goes on in none whose last run did not complete", ctx do
      r = worked(ctx, "hr_pear", "failed")
      assert refused_as_not_its_own(ctx, follow(ctx, started(ctx, "hr_plum"), r))
    end

    test "goes on in none but the one it was admitted for", ctx do
      r = worked(ctx, "hr_pear")
      next = started(ctx, "hr_plum")
      raw(ctx, "UPDATE coding_runs SET native_id='native-fig' WHERE run_id='hr_plum'")
      assert refused_as_not_its_own(ctx, follow(ctx, next, r))
    end

    test "goes on in none another app worked in since", ctx do
      r = worked(ctx, "hr_pear")

      raw(ctx, """
      INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at,ended_at)
      VALUES('turn-cli','#{r.task_id}',2,'#{r.thread_id}','cli','external','observed',0,0)
      """)

      assert refused_as_not_its_own(ctx, follow(ctx, started(ctx, "hr_plum"), r))
    end

    test "goes on in none that is a run's no more", ctx do
      r = worked(ctx, "hr_pear")
      next = started(ctx, "hr_plum")
      raw(ctx, "UPDATE coding_threads SET source='code'")
      assert refused_as_not_its_own(ctx, follow(ctx, next, r))
      raw(ctx, "UPDATE coding_threads SET source='one_shot'")
      assert {:ok, :transferred} = machine(ctx, {:transfer, "codex", "native-hr_pear"})
      assert refused_as_not_its_own(ctx, follow(ctx, next, r))
      raw(ctx, "UPDATE coding_runs SET transferred=0")
      assert {:ok, {:new, _}} = begin(ctx, follow(ctx, next, r))
    end

    test "goes on in none of the owner's, nor in one that is not there", ctx do
      own = begun(ctx, code(ctx, "fig", :orchard))
      assert {:ok, _} = machine(ctx, {:turn, {:settle, own, "completed", :release}})
      r = worked(ctx, "hr_pear")
      next = started(ctx, "hr_plum")
      assert refused_as_not_its_own(ctx, follow(ctx, next, own))

      claim = follow(ctx, next, r)
      assert may_go_on(ctx, claim) == {:ok, :its_own}

      for other <- [%{task_id: "task-lime"}, %{owner: "guest"}, %{home: "elsewhere"}],
          do: assert(may_go_on(ctx, Map.merge(claim, other)) == {:error, :resume_not_owned})
    end

    # Its harness can write the last of a turn to the session's file after the turn ended.
    test "goes on in one whose file was written once more, but by nobody else", ctx do
      worked = worked(ctx, "hr_pear")
      assert {:ok, _} = look(ctx, %{stamp: "1:10:1"})
      assert {:ok, _} = look(ctx, %{stamp: "1:20:2"})
      assert [%{"intent" => "start"}] = query(ctx, "coding_turns")
      next = started(ctx, "hr_plum", :orchard, %{resume: "native-hr_pear"})
      assert may_go_on(ctx, follow(ctx, next, worked)) == {:ok, :its_own}

      # A terminal that has it open wrote that.
      assert {:ok, _} = look(ctx, %{stamp: "1:30:3", holder: "external"})
      assert [_, %{"intent" => "external", "actor" => "cli"}] = query(ctx, "coding_turns")
      assert refused_as_not_its_own(ctx, follow(ctx, next, worked))
      # Its run's turn has no name there, so whose this one was is not told.
      assert whose(ctx, worked) == {"one_shot", 0}
    end

    test "goes on in none the owner wrote in since", ctx do
      r = worked(ctx, "hr_pear")
      # Admitted before the owner wrote, it finds that out as its turn begins.
      waiting = started(ctx, "hr_plum", :orchard, %{resume: "native-hr_pear"})
      assert {:ok, {:new, sent}} = write(ctx, "fig", r)
      assert {:ok, _} = machine(ctx, {:turn, {:settle, sent, "completed", :release}})
      assert refused_as_not_its_own(ctx, follow(ctx, waiting, r))

      late = run(ctx, "hr_fig", :cellar, %{worktree_root: ctx.orchard, resume: "native-hr_pear"})
      assert {:error, :resume_not_owned} = one_shot(ctx, {:resume, late, :latest})
      assert {:error, :resume_not_owned} = start(ctx, late)
    end
  end

  # Before its begin and in it, by one rule.
  defp refused_as_not_its_own(ctx, claim) do
    before = rows(ctx)
    assert {:error, :resume_not_owned} = may_go_on(ctx, claim)
    assert {:error, :resume_not_owned} = begin(ctx, claim)
    rows(ctx) == before
  end

  defp may_go_on(ctx, claim),
    do: one_shot(ctx, {:may_go_on, Map.take(claim, [:run_id, :home, :owner, :task_id])})

  # As the run's start asks before it names a folder to Code.
  defp may_work_in(ctx, claim) do
    own = Map.take(claim, [:run_id, :actor, :agent, :roots, :cwd])
    one_shot(ctx, {:may_work_in, own})
  end

  # A request that looks at the session of `r`, as the store answers it.
  defp looked_at(ctx, r), do: machine(ctx, {:catalog, {:look, ctx.source, r.task_id}})

  # Where the session of `r` comes from, and whether its run gave it up.
  defp whose(ctx, %{turn_id: turn} = r) do
    run = row(ctx, "coding_runs WHERE turn_id='#{turn}'")
    {thread(ctx, r)["source"], run["transferred"]}
  end

  # The computer looks at the session of `hr_pear`, as its harness's files have it then.
  defp look(ctx, found) do
    row = %{
      native_id: "native-hr_pear",
      title: "A small task",
      cwd: ctx.orchard,
      root: ctx.orchard,
      agent: "codex",
      source: "cli",
      source_path: "rollout",
      model: "model",
      holder: "unknown",
      updated_at: 1_800_000_000,
      project_id: "project",
      folder_id: "orchard",
      archived: false
    }

    machine(ctx, {:catalog, {:delta, ctx.source, [Map.merge(row, found)]}})
  end

  describe "the owner's message in a run's session" do
    test "makes it theirs, and no run's any more", ctx do
      r = worked(ctx, "hr_pear")
      next = started(ctx, "hr_plum", :orchard, %{resume: "native-hr_pear"})
      r = begun(ctx, follow(ctx, next, r))
      assert {:ok, _} = settle(ctx, r, ending())
      _elsewhere = worked_elsewhere(ctx)
      assert {:ok, {:new, sent}} = write(ctx, "fig", r)
      assert thread(ctx, r)["source"] == "code"
      assert {"thread-hr_pear", "code", "starting"} in places(ctx)

      assert for(id <- ~w(hr_pear hr_plum hr_fig), do: run_row(ctx, id)["transferred"]) ==
               [1, 1, 0]

      # The check of its startup files and the recap are those of any turn of theirs.
      assert [%{"source" => "code", "operation" => "turn-fig"}] = checks(ctx)
      assert [%{"task_id" => "task-hr_pear"}] = query(ctx, "coding_recaps")
      assert {:ok, _} = machine(ctx, {:turn, {:settle, sent, "completed", :release}})
    end

    test "waits for the run's turn to be over", ctx do
      r = begun(ctx, turn(ctx, started(ctx, "hr_pear")))
      before = rows(ctx)
      assert {:error, :holder_busy} = write(ctx, "fig", r)
      assert rows(ctx) == before
    end
  end

  # A look at the files finds a session worked in later than it knew, which owes a recap.
  describe "the recap of a run's session" do
    test "is owed once its owner wrote in it, and by nothing before", ctx do
      r = worked(ctx, "hr_pear")
      next = started(ctx, "hr_plum", :orchard, %{resume: "native-hr_pear"})
      r = begun(ctx, follow(ctx, next, r))
      assert {:ok, _} = settle(ctx, r, ending())
      assert {:ok, _} = look(ctx, %{stamp: "1:10:1", updated_at: 4_000_000_000})
      assert query(ctx, "coding_recaps") == []
      assert told(ctx) == []

      assert {:ok, {:new, sent}} = write(ctx, "fig", r)
      own(ctx, sent, nil, "completed")
      assert %{"outcome" => "completed", "due" => due} = row(ctx, "coding_recaps")
      assert is_integer(due)
      assert {:ok, _} = look(ctx, %{stamp: "1:20:2", updated_at: 4_000_000_100})
      assert row(ctx, "coding_recaps")["turn_at"] == 4_000_000_100
    end
  end

  describe "what was done in a run's session outside Code" do
    # Its run's turn has a name there and ended, and this is another.
    test "makes it its owner's", ctx do
      r = ran(ctx, "hr_pear", "turn-1", "completed")
      for late <- [%{native_turn: "turn-1"}, %{stamp: "1:20:2"}], do: {:ok, _} = look(ctx, late)
      assert whose(ctx, r) == {"one_shot", 0}
      assert may_go_on(ctx, follow(ctx, started(ctx, "hr_plum"), r)) == {:ok, :its_own}

      assert {:ok, _} = look(ctx, %{native_turn: "turn-2"})
      assert whose(ctx, r) == {"code", 1}
      assert refused_as_not_its_own(ctx, follow(ctx, run(ctx, "hr_plum"), r))
      take_back!(ctx)
      assert looked_at(ctx, r) == {:error, :access_required}
    end

    # It can be the turn of the run itself, whose end or whose name nobody saw.
    test "leaves it the run's where nobody can tell that it was not the run", ctx do
      left = [
        {"hr_pear", ran(ctx, "hr_pear", nil, "unknown"), "turn-1"},
        {"hr_fig", ran(ctx, "hr_fig", "turn-1", "unknown"), "turn-2"},
        {"hr_lime", ran(ctx, "hr_lime", nil, "completed"), "turn-1"}
      ]

      next = started(ctx, "hr_plum")

      for {id, r, turn} <- left do
        assert {:ok, _} = look(ctx, %{native_id: "native-" <> id, native_turn: turn})
        turns = query(ctx, "coding_turns WHERE task_id='#{r.task_id}' ORDER BY seq")
        assert {id, for(t <- turns, do: t["intent"])} == {id, ["start", "external"]}
        assert {id, whose(ctx, r)} == {id, {"one_shot", 0}}
        assert refused_as_not_its_own(ctx, follow(ctx, next, r))
      end

      take_back!(ctx)
      for {id, r, _} <- left, do: assert({^id, {:ok, {:unapproved, _}}} = {id, looked_at(ctx, r)})
    end

    # A program that outlived its worker is another app's to the harness's own list.
    test "leaves it the run's where only its harness's list says that another app has it", ctx do
      r = ran(ctx, "hr_pear", nil, "unknown")

      for seen <- [%{stamp: "1:30:3"}, %{native_turn: "turn-1"}],
          do: assert({:ok, _} = look(ctx, Map.put(seen, :holder, "external")))

      assert whose(ctx, r) == {"one_shot", 0}
      assert refused_as_not_its_own(ctx, follow(ctx, started(ctx, "hr_plum"), r))
      take_back!(ctx)
      assert {:ok, {:unapproved, _}} = looked_at(ctx, r)
    end

    # The run that went on in it may have begun this one: nobody saw how its turn ended.
    test "is told by the newest turn there", ctx do
      r = ran(ctx, "hr_pear", "turn-1", "completed")
      next = begun(ctx, follow(ctx, started(ctx, "hr_plum"), r))
      over(ctx, next, "native-hr_pear", nil, "unknown")
      assert {:ok, _} = look(ctx, %{native_turn: "turn-2"})
      assert whose(ctx, r) == {"one_shot", 0}
    end
  end

  # A run in Code to the end `result` of its turn, which its harness calls `turn`. Nil is one that
  # had no name when its worker went, or whose harness gives its turns none.
  defp ran(ctx, id, turn, result),
    do: over(ctx, begun(ctx, turn(ctx, started(ctx, id))), "native-" <> id, turn, result)

  defp over(ctx, r, native, turn, result) do
    assert {:ok, :dispatching} = dispatch(ctx, r, 411)
    assert {:ok, :running} = bind(ctx, r, native)
    observed = {:turn, {:transition, r, {:observed, turn, "model"}}}
    assert {:ok, :observed} = machine(ctx, observed)
    status = if result == "unknown", do: "interrupted", else: result
    assert {:ok, _} = settle(ctx, r, ending(%{status: status}), result)
    assert {:ok, _} = machine(ctx, {:reaped, r.thread_id, r.generation, "worker", 411})
    r
  end

  # The owner's own turn `r` in the session of `hr_pear`, to its end `result`.
  defp own(ctx, r, turn, result) do
    assert {:ok, :dispatching} = dispatch(ctx, r, 412)
    assert {:ok, :running} = bind(ctx, r, "native-hr_pear")
    observed = {:turn, {:transition, r, {:observed, turn, "model"}}}
    assert {:ok, :observed} = machine(ctx, observed)
    assert {:ok, _} = machine(ctx, {:turn, {:settle, r, result, :release}})
    assert {:ok, _} = machine(ctx, {:reaped, r.thread_id, r.generation, "worker", 412})
  end

  # The computer finds the session's file as `stamp` has it, and in it that the turn nobody saw
  # the end of ended with `outcome`.
  defp learned(ctx, stamp, outcome) do
    assert {:ok, _} = look(ctx, %{stamp: stamp})
    outcomes = &machine(ctx, {:catalog, {:outcomes, &1}})
    assert {:ok, [seen]} = outcomes.({:pending, ctx.source})
    outcomes.({:observed, ctx.source, seen, outcome})
  end

  # The owner takes the approval of the orchard back.
  defp take_back!(ctx) do
    take_back = {:catalog, {:ungrant, ctx.source, "orchard", 2}}
    assert {:ok, {:revoked, ["orchard"]}} = machine(ctx, take_back)
  end

  # A run of the same chat in the other folder, with a session of its own.
  defp worked_elsewhere(ctx) do
    r = begun(ctx, turn(ctx, started(ctx, "hr_fig", :cellar)))
    assert {:ok, _} = settle(ctx, r, ending())
    r
  end
end
