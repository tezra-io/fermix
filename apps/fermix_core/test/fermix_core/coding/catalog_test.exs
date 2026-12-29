defmodule FermixCore.Coding.CatalogTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Discovery
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Transcript
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Inventory
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Workspace
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  # The store's clock: what a row's minute of another app's writes is read
  # against, never SQLite's own clock or the test's.
  @now 1_765_432_100

  # A store call's own limit is five seconds, which a stalled disk passes.
  @store_ms 30_000

  setup do
    store = CodingStore.start!(clock: fn -> @now end)
    {:ok, executor} = MachineStore.operation(:executor_id, server: store)
    project = SafeRm.make_tmp_dir!("code-catalog")
    on_exit(fn -> SafeRm.rm_rf!(project) end)
    File.mkdir!(Path.join(project, ".git"))

    s = %{
      home: "home1",
      owner: "owner",
      account_id: "account",
      vendor: "codex",
      generation: "binding1",
      executor_id: executor
    }

    %{store: store, source: s, folder: project}
  end

  defp catalog(ctx, op),
    do: MachineStore.operation({:catalog, op}, server: ctx.store, timeout: @store_ms)

  defp list(ctx, s) do
    assert {:ok, %{rows: rows}} = catalog(ctx, {:list, s, %{}})
    rows
  end

  defp entry(n, ctx) do
    %{
      native_id: "native_#{n}",
      title: "Same label",
      cwd: ctx.folder,
      root: ctx.folder,
      agent: "codex",
      source: "cli",
      model: "native_model",
      holder: "unknown",
      updated_at: n,
      project_id: "checkout",
      folder_id: "folder",
      archived: false
    }
  end

  test "terminal activity records boundaries once in observation order with no completion notice",
       ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    row = Map.merge(entry(10, ctx), %{native_turn: "prompt-private-1", holder: "external"})
    assert {:ok, 1} = catalog(ctx, {:delta, s, [row]})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    assert {:ok, %{rows: [task]}} = catalog(ctx, {:list, s, %{}})
    assert task.activity == "open_elsewhere" and task.last_result == nil
    # The store's own word never reaches an app.
    refute Map.has_key?(task, :status)
    refute task.active_turn_id
    assert {:ok, %{turns: [first]}} = catalog(ctx, {:details, task, nil, 10})
    assert first.intent == "external" and first.source == "cli" and first.status == "observed"
    assert is_binary(first.turn_ref) and first.previous_ref == nil
    refute inspect(first) =~ row.native_turn

    next = %{row | native_turn: "prompt-private-2", source: "vscode", updated_at: 4}
    assert {:ok, 1} = catalog(ctx, {:delta, s, [next]})
    assert {:ok, 0} = catalog(ctx, {:delta, s, [next]})
    assert {:ok, %{turns: [second, ^first]}} = catalog(ctx, {:details, task, nil, 10})
    assert second.seq == 2 and second.source == "ide"
    assert second.turn_ref != first.turn_ref and second.previous_ref == first.turn_ref
    assert {:ok, []} = MachineStore.operation({:journal, {:pending, s.home}}, server: ctx.store)
    assert {:ok, %{count: 0}} = MachineStore.operation(:restart_snapshot, server: ctx.store)
  end

  test "a pin, rename, archive or move keeps a session's time and moves only its revision",
       ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, 1} = catalog(ctx, {:delta, s, [entry(5, ctx)]})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    assert {:ok, %{rows: [%{task_id: id, updated_at: 5}]}} = catalog(ctx, {:list, s, %{}})

    changes = [
      %{"pinned" => true},
      %{"title" => "Tip calculator"},
      %{"archived" => true},
      %{"archived" => false},
      %{"ungrouped" => true}
    ]

    for change <- changes do
      assert {:ok, %{revision: rev}} = catalog(ctx, {:open, s, id})
      request = Map.merge(change, %{"task_id" => id, "expected_rev" => rev})
      assert {:ok, _} = catalog(ctx, {:update, s, request})
      assert {:ok, %{revision: next, updated_at: at}} = catalog(ctx, {:open, s, id})
      assert {next, at} == {rev + 1, 5}
    end
  end

  test "an archive or a move leaves a session's title to its agent; a rename makes it the owner's",
       ctx do
    s = ctx.source
    id = discovered(ctx, s)

    update(ctx, s, id, %{"archived" => true})
    update(ctx, s, id, %{"ungrouped" => true})
    assert observed_title(ctx, s, id, "The agent's name", 6) == "The agent's name"

    update(ctx, s, id, %{"title" => "The owner's name"})
    assert observed_title(ctx, s, id, "The agent's later name", 7) == "The owner's name"
  end

  test "a rename leaves a session found on the computer archived as its agent archives it", ctx do
    s = ctx.source
    id = discovered(ctx, s)

    update(ctx, s, id, %{"title" => "The owner's name"})

    assert {:ok, 1} =
             catalog(ctx, {:delta, s, [%{entry(5, ctx) | archived: true, updated_at: 6}]})

    assert {:ok, %{rows: [%{task_id: ^id, title: "The owner's name"}]}} =
             catalog(ctx, {:list, s, %{archived: true}})
  end

  defp discovered(ctx, s) do
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, 1} = catalog(ctx, {:delta, s, [entry(5, ctx)]})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    assert {:ok, %{rows: [%{task_id: id}]}} = catalog(ctx, {:list, s, %{}})
    id
  end

  defp update(ctx, s, id, change) do
    assert {:ok, %{revision: rev}} = catalog(ctx, {:open, s, id})
    request = Map.merge(change, %{"task_id" => id, "expected_rev" => rev})
    assert {:ok, _} = catalog(ctx, {:update, s, request})
  end

  defp observed_title(ctx, s, id, title, n) do
    assert {:ok, _} = catalog(ctx, {:delta, s, [%{entry(5, ctx) | title: title, updated_at: n}]})
    assert {:ok, %{title: shown}} = catalog(ctx, {:open, s, id})
    shown
  end

  test "Claude's interrupt lines after a turn open no turn of their own", ctx do
    s = %{ctx.source | vendor: "claude"}
    id = "1a2b3c4d-0001-4e5f-8a9b-0c1d2e3f4a02"
    path = Path.join(ctx.folder, id <> ".jsonl")

    line = fn uuid, content ->
      message = %{role: "user", content: content}
      row = %{type: "user", uuid: uuid, sessionId: id, cwd: ctx.folder, message: message}
      Jason.encode!(row) <> "\n"
    end

    # The interrupt lines change nothing the row shows, so only the first
    # observation moves it.
    observe = fn n ->
      assert {:ok, %{native_turn: turn}} = Transcript.header(path)
      row = Map.put(%{entry(n, ctx) | agent: "claude", native_id: id}, :native_turn, turn)
      moved = if n == 1, do: 1, else: 0
      assert {:ok, ^moved} = catalog(ctx, {:delta, s, [row]})
      turn
    end

    assert {:ok, :active} = catalog(ctx, {:activate, s})
    File.write!(path, line.("prompt-1", "Fix the tip"))
    assert observe.(1) == "prompt-1"
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    assert {:ok, %{rows: [task]}} = catalog(ctx, {:list, s, %{}})
    assert {:ok, %{turns: [%{turn_id: turn}]}} = catalog(ctx, {:details, task, nil, 10})

    tool_stop = [%{type: "text", text: "[Request interrupted by user for tool use]"}]

    File.write!(
      path,
      line.("stop-1", tool_stop) <> line.("stop-2", "[Request interrupted by user]"),
      [:append]
    )

    seen = observe.(2)
    assert {:ok, %{turns: [%{turn_id: ^turn}]}} = catalog(ctx, {:details, task, nil, 10})
    assert seen == "prompt-1"
  end

  test "a passive Claude file notification cannot release an open terminal's workspace", ctx do
    s = %{ctx.source | vendor: "claude"}
    row = %{entry(1, ctx) | agent: "claude", holder: "external"}
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, 1} = catalog(ctx, {:page, s, [row], nil, :complete})
    passive = %{row | holder: nil, updated_at: 2}
    assert {:ok, 0} = catalog(ctx, {:delta, s, [passive]})
    assert {:ok, %{rows: [%{holder: "external"}]}} = catalog(ctx, {:list, s, %{}})
    verified = %{passive | holder: "unknown"}
    assert {:ok, 1} = catalog(ctx, {:page, s, [verified], nil, :complete})
    assert {:ok, %{rows: [%{holder: "unknown"}]}} = catalog(ctx, {:list, s, %{}})
  end

  test "a session has one state: a turn Fermix runs, then another app's hold, then idle" do
    turn = %{active_turn_id: "turn", holder: "external"}

    for {status, word} <- [
          {"reserved", "running"},
          {"dispatching", "running"},
          {"running", "running"},
          {"stopping", "stopping"},
          {"needs_input", "needs_answer"}
        ] do
      assert Pages.activity(Map.put(turn, :status, status)) == word
    end

    ended = %{active_turn_id: nil, status: "completed", quiet: false, exclusive: false}
    assert Pages.activity(Map.put(ended, :holder, "external")) == "open_elsewhere"
    # Held at the other app's prompt, where nothing works in it.
    for exclusive <- [false, true] do
      prompt = Map.put(%{ended | quiet: true, exclusive: exclusive}, :holder, "external")
      assert Pages.activity(prompt) == "idle"
    end

    for holder <- ~w(idle unknown managed) do
      assert Pages.activity(Map.put(ended, :holder, holder)) == "idle"
    end

    written = Map.merge(ended, %{holder: "idle", written: true})
    assert Pages.activity(written) == "open_elsewhere"
    assert Pages.activity(Map.merge(turn, %{status: "running", written: true})) == "running"
  end

  test "a session another app wrote to in the last minute reads open elsewhere until a row change ends the minute",
       ctx do
    s = ctx.source
    now = @now
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    rows = [%{entry(1, ctx) | updated_at: now - 5}, %{entry(2, ctx) | updated_at: now - 600}]
    assert {:ok, 2} = catalog(ctx, {:page, s, rows, nil, :complete})
    assert {:ok, %{rows: listed, change_cursor: cursor}} = catalog(ctx, {:list, s, %{}})

    assert Map.new(listed, &{&1.updated_at, &1.activity}) == %{
             (now - 5) => "open_elsewhere",
             (now - 600) => "idle"
           }

    refute Enum.any?(listed, &Map.has_key?(&1, :written))

    due = now - 5 + 60
    assert {:ok, ^due} = catalog(ctx, {:writes, now})
    assert {:ok, []} = catalog(ctx, {:lapse, now, due - 1})
    ended = %{home: "home1", owner: "owner", executor_id: s.executor_id, changed: 1}
    assert {:ok, [^ended]} = catalog(ctx, {:lapse, due - 1, due})
    assert {:ok, []} = catalog(ctx, {:lapse, due, due + 30})
    assert {:ok, nil} = catalog(ctx, {:writes, due})
    assert {:ok, %{rows: [changed]}} = catalog(ctx, {:changes, s, cursor, 50})
    assert changed.updated_at == now - 5
  end

  test "a session's growth moves its row only when what the row shows changes",
       ctx do
    s = ctx.source
    now = @now
    assert {:ok, :active} = catalog(ctx, {:activate, s})

    row =
      Map.merge(entry(1, ctx), %{updated_at: now - 600, stamp: "1:10:1", source_path: "rollout"})

    assert {:ok, 1} = catalog(ctx, {:delta, s, [row]})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})

    assert {:ok, %{rows: [%{activity: "idle"} = task], change_cursor: cursor}} =
             catalog(ctx, {:list, s, %{}})

    # Another app starts writing: the row now reads open elsewhere.
    wrote = %{row | updated_at: now - 50, stamp: "1:20:2"}
    assert {:ok, 1} = catalog(ctx, {:delta, s, [wrote]})
    assert {:ok, %{revision: rev, updated_at: at}} = catalog(ctx, {:open, s, task.task_id})
    assert at == now - 50

    # It keeps writing: nothing the row shows changes, so neither does the row.
    more = %{wrote | updated_at: now - 20, stamp: "1:30:3"}
    assert {:ok, 0} = catalog(ctx, {:delta, s, [more]})
    assert {:ok, %{revision: ^rev, updated_at: ^at}} = catalog(ctx, {:open, s, task.task_id})

    assert {:ok, %{rows: [%{activity: "open_elsewhere"}]}} =
             catalog(ctx, {:changes, s, cursor, 50})

    assert {:ok, %{rows: [_], change_cursor: quiet}} = catalog(ctx, {:changes, s, cursor, 50})
    assert {:ok, %{rows: []}} = catalog(ctx, {:changes, s, quiet, 50})

    # Its minute ends with the time of its last write.
    due = now - 20 + 60
    assert {:ok, ^due} = catalog(ctx, {:writes, now})
    assert {:ok, [_]} = catalog(ctx, {:lapse, due - 1, due})
    assert {:ok, %{rows: [ended]}} = catalog(ctx, {:changes, s, quiet, 50})
    assert ended.updated_at == now - 20
  end

  test "Claude's live list moves a hold both ways and settles a doubt, never Codex's or one just ended",
       ctx do
    s = %{ctx.source | vendor: "claude"}
    claude = &%{entry(&1, ctx) | agent: "claude", holder: &2}
    rows = [claude.(1, "external"), claude.(2, "idle"), claude.(3, "unknown")]
    rows = for row <- rows, do: %{row | title: row.native_id}
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, :active} = catalog(ctx, {:activate, ctx.source})
    assert {:ok, 3} = catalog(ctx, {:page, s, rows, nil, :complete})
    codex = %{entry(5, ctx) | holder: "external", title: "native_5"}
    assert {:ok, 1} = catalog(ctx, {:page, ctx.source, [codex], nil, :complete})
    assert {:ok, %{change_cursor: cursor}} = catalog(ctx, {:list, s, %{}})
    state = fn -> Map.new(list(ctx, s), &{&1.title, {&1.holder, &1.activity}}) end
    open = {"external", "open_elsewhere"}
    free = {"idle", "idle"}
    doubt = {"unknown", "idle"}
    named = fn holds -> Map.new(holds, fn {n, hold} -> {"native_#{n}", hold} end) end
    assert state.() == named.(%{1 => open, 2 => free, 3 => doubt, 5 => open})

    later = System.os_time(:second) + 60
    working = &Map.new(&1, fn id -> {id, :working} end)
    live = working.(~w(native_2 native_3 native_5))
    assert {:ok, moved} = catalog(ctx, {:holders, s, live, later})
    assert length(moved) == 3
    assert state.() == named.(%{1 => free, 2 => open, 3 => open, 5 => open})
    assert {:ok, %{rows: changed}} = catalog(ctx, {:changes, s, cursor, 50})
    # Work takes its place as the list that first shows it is taken in.
    assert Map.new(changed, &{&1.title, &1.updated_at}) ==
             named.(%{1 => 1, 2 => 1_765_432_100, 3 => 1_765_432_100})

    assert {:ok, []} = catalog(ctx, {:holders, s, live, later})
    assert {:ok, [_]} = catalog(ctx, {:holders, s, working.(["native_2"]), later})
    assert %{"native_3" => ^free} = state.()

    seen = %{claude.(2, nil) | title: "native_2", updated_at: 4}
    seen = Map.put(seen, :native_turn, "outside-turn")
    assert {:ok, _} = catalog(ctx, {:delta, s, [seen]})
    now = System.os_time(:second)
    assert {:ok, []} = catalog(ctx, {:holders, s, %{}, now - 60})
    assert {:ok, [_]} = catalog(ctx, {:holders, s, %{}, now + 60})
    assert %{"native_2" => ^free} = state.()
  end

  # The quiet hold: another app's process holds the session at its prompt
  # and works in none of it, so the session takes a turn from Fermix.
  test "a Claude session another app holds but works in none of takes a turn and a fork, never a notify",
       ctx do
    s = %{ctx.source | vendor: "claude"}
    row = %{entry(1, ctx) | agent: "claude", holder: "external"} |> Map.put(:quiet, true)
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, 1} = catalog(ctx, {:page, s, [row], nil, :complete})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    assert [%{task_id: task} = quiet] = list(ctx, s)
    assert %{holder: "external", activity: "idle", restriction: nil} = quiet
    assert quiet.allowed_actions == ~w(open history options turn fork update forget)
    refute Map.has_key?(quiet, :quiet)
    assert {:ok, %{activity: "idle", allowed_actions: actions}} = catalog(ctx, {:open, s, task})
    assert actions == quiet.allowed_actions
    assert {:ok, %{change_cursor: cursor}} = catalog(ctx, {:list, s, %{}})

    # The other app starts working there, as a read of its file or its list says.
    assert {:ok, 1} = catalog(ctx, {:delta, s, [%{row | quiet: false, updated_at: 2}]})
    assert [%{activity: "open_elsewhere", restriction: "external_writer"} = busy] = list(ctx, s)
    assert busy.allowed_actions == ~w(open history notify fork)

    assert {:ok, %{rows: [%{activity: "open_elsewhere"}]}} =
             catalog(ctx, {:changes, s, cursor, 50})

    later = System.os_time(:second) + 60
    assert {:ok, []} = catalog(ctx, {:holders, s, %{"native_1" => :working}, later})
    assert {:ok, [^task]} = catalog(ctx, {:holders, s, %{"native_1" => :quiet}, later})
    assert [%{holder: "external", activity: "idle", restriction: nil}] = list(ctx, s)
  end

  test "a turn runs in a folder where another app works in a session, and so does another",
       ctx do
    s = %{ctx.source | vendor: "claude"}
    {:ok, [dir]} = Workspace.physical_roots([ctx.folder])
    claude = &%{entry(&1, ctx) | agent: "claude", holder: "idle", cwd: dir, root: dir}
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, 3} = catalog(ctx, {:page, s, Enum.map(1..3, claude), nil, :complete})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    [mine, other] = for n <- 2..3, do: Enum.find(list(ctx, s), &(&1.updated_at == n)).task_id
    assert {:ok, %{thread_id: thread, revision: rev}} = catalog(ctx, {:open, s, mine})

    claim = %{
      holder: thread,
      source: :code,
      roots: [dir],
      cwd: dir,
      generation: "lease",
      actor: "phone",
      home: "home1",
      owner: "owner",
      request_id: "request",
      digest: "digest",
      action: "continue",
      expected_rev: rev,
      folder_revision: 2,
      vendor_config: %{},
      profile: s.generation,
      task_id: mine,
      turn_id: "turn",
      agent: "claude",
      folder_id: "folder",
      limit: 2
    }

    begin = &MachineStore.operation({:turn, {:begin, &1}}, server: ctx.store)
    later = System.os_time(:second) + 60
    assert {:ok, [_]} = catalog(ctx, {:holders, s, %{"native_1" => :working}, later})
    assert {:ok, {:new, _}} = begin.(claim)

    assert {:ok, %{thread_id: next, revision: rev}} = catalog(ctx, {:open, s, other})
    second = %{holder: next, expected_rev: rev, task_id: other, turn_id: "turn2"}
    second = Map.merge(second, %{generation: "lease2", request_id: "request2"})
    assert {:ok, {:new, _}} = begin.(Map.merge(claim, second))
  end

  test "a session Fermix keeps loaded stays Fermix's, whatever the live list or a read says",
       ctx do
    s = %{ctx.source | vendor: "claude"}
    # A turn's roots are physical: the session is listed where they are.
    {:ok, [dir]} = Workspace.physical_roots([ctx.folder])
    row = %{entry(2, ctx) | agent: "claude", holder: "idle", cwd: dir, root: dir}
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, 1} = catalog(ctx, {:page, s, [row], nil, :complete})
    assert [%{task_id: task}] = list(ctx, s)
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    assert {:ok, %{thread_id: thread, revision: rev}} = catalog(ctx, {:open, s, task})
    machine = &MachineStore.operation(&1, server: ctx.store)

    # A Fermix turn on the session that leaves it loaded.
    claim = %{
      holder: thread,
      source: :code,
      roots: [dir],
      cwd: dir,
      generation: "lease",
      actor: "phone",
      home: "home1",
      owner: "owner",
      request_id: "request",
      digest: "digest",
      action: "continue",
      expected_rev: rev,
      folder_revision: 2,
      vendor_config: %{},
      profile: s.generation,
      task_id: task,
      turn_id: "turn",
      agent: "claude",
      folder_id: "folder",
      limit: 1
    }

    assert {:ok, {:new, r}} = machine.({:turn, {:begin, claim}})
    assert {:ok, :dispatching} = machine.({:dispatch, thread, "lease", "worker", 4242})
    assert {:ok, _} = machine.({:turn, {:settle, r, "completed", :idle}})

    later = System.os_time(:second) + 60
    assert {:ok, []} = catalog(ctx, {:holders, s, %{"native_2" => :working}, later})
    assert {:ok, _} = catalog(ctx, {:delta, s, [%{row | holder: "external", updated_at: 3}]})
    assert [%{holder: "idle", activity: "idle"}] = list(ctx, s)

    assert {:ok, :released} = machine.({:reaped, thread, "lease", "worker", 4242})
    assert {:ok, [^task]} = catalog(ctx, {:holders, s, %{"native_2" => :working}, later})
  end

  # A Fermix turn whose agent gave its result while its process could not
  # be proven gone holds the session `unknown`, with `turn` withheld, until
  # the fence check frees it: no read, live list or file of Fermix's own
  # turn moves it before then, or `turn` would be offered and refused.
  test "a fenced session stays held whatever a read, the live list or Fermix's own file says",
       ctx do
    s = %{ctx.source | vendor: "claude"}
    {:ok, [dir]} = Workspace.physical_roots([ctx.folder])
    row = %{entry(2, ctx) | agent: "claude", holder: "idle", cwd: dir, root: dir}
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, 1} = catalog(ctx, {:page, s, [row], nil, :complete})
    assert [%{task_id: task}] = list(ctx, s)
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    assert {:ok, %{thread_id: thread, revision: rev}} = catalog(ctx, {:open, s, task})
    machine = &MachineStore.operation(&1, server: ctx.store)
    r = fenced_turn(machine, s, %{task: task, thread: thread, revision: rev, root: dir})

    held = fn ->
      [%{holder: holder, allowed_actions: actions}] = list(ctx, s)
      {holder, "turn" in actions}
    end

    assert held.() == {"unknown", false}
    # Well after the turn ended, by the computer's own clock.
    later = System.os_time(:second) + 3600
    assert {:ok, []} = catalog(ctx, {:holders, s, %{}, later})
    assert {:ok, _} = catalog(ctx, {:delta, s, [%{row | updated_at: 3}]})
    own = Map.merge(row, %{native_turn: "fermix-turn", updated_at: 4})
    assert {:ok, _} = catalog(ctx, {:delta, s, [own]})
    assert held.() == {"unknown", false}

    # The proof itself frees it, so the next read of the live list has
    # nothing left to move.
    assert {:ok, :freed} = machine.({:reaped, thread, r.generation, "worker", 4242})
    assert held.() == {"idle", true}
    assert {:ok, []} = catalog(ctx, {:holders, s, %{}, later})
    assert held.() == {"idle", true}
  end

  # Bound, observed and settled on a recorded process group: the fence.
  defp fenced_turn(machine, s, t) do
    assert {:ok, {:new, r}} = machine.({:turn, {:begin, claim(s, t)}})
    assert {:ok, :dispatching} = machine.({:dispatch, t.thread, "lease", "worker", 4242})
    bound = {:bound, "native_2", nil, nil, nil}
    assert {:ok, :running} = machine.({:turn, {:transition, r, bound}})
    assert {:ok, :observed} = machine.({:turn, {:transition, r, {:observed, "fermix-turn", nil}}})
    assert {:ok, _} = machine.({:turn, {:settle, r, "completed", :release}})
    r
  end

  defp claim(s, t) do
    %{
      holder: t.thread,
      source: :code,
      roots: [t.root],
      cwd: t.root,
      generation: "lease",
      actor: "phone",
      home: "home1",
      owner: "owner",
      request_id: "request",
      digest: "digest",
      action: "continue",
      expected_rev: t.revision,
      folder_revision: 2,
      vendor_config: %{},
      profile: s.generation,
      task_id: t.task,
      turn_id: "turn",
      agent: "claude",
      folder_id: "folder",
      limit: 1
    }
  end

  # An exclusive hold lets no one else write. While that app is at work the
  # session can be followed; at its prompt it cannot, and reads idle, however
  # long it stays open. Codex lists a thread a process has as free, which ends
  # no such hold.
  test "a session another app lets no one else write to takes a fork and no turn, until that app lets it go",
       ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    listed = %{entry(1, ctx) | holder: "idle"}
    assert {:ok, 1} = catalog(ctx, {:page, s, [listed], nil, :complete})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    assert [%{task_id: task, holder: "idle"} = free] = list(ctx, s)
    later = System.os_time(:second) + 60
    holds = &catalog(ctx, {:holders, s, &1, later})

    active = fn -> elem(catalog(ctx, {:list, s, %{filter: "active"}}), 1).rows end

    assert {:ok, [^task]} = holds.(%{"native_1" => {:exclusive, :quiet}})
    assert [%{activity: "idle", restriction: "held_elsewhere"} = open] = list(ctx, s)
    assert open.allowed_actions == ~w(open history fork update forget)
    refute Map.has_key?(open, :exclusive)
    assert active.() == []
    assert {:ok, []} = holds.(%{"native_1" => {:exclusive, :quiet}})

    assert {:ok, [^task]} = holds.(%{"native_1" => {:exclusive, :working}})
    assert [%{activity: "open_elsewhere", restriction: "external_writer"} = busy] = list(ctx, s)
    assert busy.allowed_actions == ~w(open history notify fork)
    assert [%{task_id: ^task}] = active.()

    assert {:ok, [^task]} = holds.(%{"native_1" => {:exclusive, :quiet}})
    assert {:ok, _} = catalog(ctx, {:delta, s, [%{listed | updated_at: 2}]})
    assert [%{holder: "external", activity: "idle"} = kept] = list(ctx, s)
    assert kept.allowed_actions == open.allowed_actions

    assert {:ok, [^task]} = holds.(%{})
    assert [%{holder: "idle", restriction: nil} = let_go] = list(ctx, s)
    assert let_go.allowed_actions == free.allowed_actions
    assert let_go.revision == kept.revision + 1
  end

  # What counts is the kind of hold, never whose agent it is.
  test "a hold at a prompt that lets others write takes a turn, whichever agent it is", ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    row = %{entry(1, ctx) | holder: "idle"}
    assert {:ok, 1} = catalog(ctx, {:page, s, [row], nil, :complete})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    later = System.os_time(:second) + 60
    assert {:ok, [_]} = catalog(ctx, {:holders, s, %{"native_1" => :quiet}, later})
    assert [%{holder: "external", activity: "idle", restriction: nil} = held] = list(ctx, s)
    assert "turn" in held.allowed_actions
    # A read that finds it free ends such a hold.
    assert {:ok, _} = catalog(ctx, {:delta, s, [%{row | updated_at: 2}]})
    assert [%{holder: "idle"}] = list(ctx, s)

    # And one that found a hold of either kind is told of the other.
    assert {:ok, [_]} = catalog(ctx, {:holders, s, %{"native_1" => :quiet}, later})
    exclusive = %{"native_1" => {:exclusive, :quiet}}
    assert {:ok, [_]} = catalog(ctx, {:holders, s, exclusive, later})
    assert [%{restriction: "held_elsewhere"}] = list(ctx, s)
    named = Map.merge(row, %{holder: "external", quiet: true, updated_at: 3})
    assert {:ok, _} = catalog(ctx, {:delta, s, [named]})
    assert [%{holder: "external", restriction: nil}] = list(ctx, s)
  end

  # The other app began its turn between the owner's Send and Codex's refusal.
  test "a refusal leaves an app at work in a Codex session at work there", ctx do
    s = ctx.source
    {:ok, [dir]} = Workspace.physical_roots([ctx.folder])
    row = %{entry(1, ctx) | holder: "idle", cwd: dir, root: dir}
    row = Map.put(row, :native_turn, "terminal-turn")
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, 1} = catalog(ctx, {:page, s, [row], nil, :complete})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    later = System.os_time(:second) + 60
    working = %{"native_1" => {:exclusive, :working}}
    assert {:ok, [_]} = catalog(ctx, {:holders, s, working, later})
    assert [%{task_id: task}] = list(ctx, s)
    assert {:ok, %{thread_id: thread, revision: rev}} = catalog(ctx, {:open, s, task})
    t = %{thread: thread, root: dir, revision: rev, task: task}
    claim = %{claim(s, t) | agent: "codex"}
    machine = &MachineStore.operation(&1, server: ctx.store)
    outside = fn -> elem(catalog(ctx, {:open, s, task}), 1).outside end
    assert outside.()

    ended = fn failure ->
      {:ok, %{revision: rev}} = catalog(ctx, {:open, s, task})
      name = failure || "ran"
      again = %{claim | request_id: name, turn_id: name, expected_rev: rev}
      assert {:ok, {:new, r}} = machine.({:turn, {:begin, again}})
      refute outside.()
      done = Map.put(r, :failure, failure)
      assert {:ok, _} = machine.({:turn, {:settle, done, "failed", :release}})
    end

    # A turn that never reached Codex leaves the other app's the newest one.
    for failure <- ~w(resume_unconfirmed held_elsewhere) do
      ended.(failure)
      assert outside.()
    end

    assert [%{activity: "open_elsewhere"} = busy] = list(ctx, s)
    assert busy.allowed_actions == ~w(open history notify fork)
    ended.(nil)
    refute outside.()
  end

  test "the rollouts of a source are its sessions' and no helper's or exec run's", ctx do
    s = ctx.source
    path = &Path.join(ctx.folder, "rollout-#{&1}")
    entry = fn n, source -> Map.merge(entry(n, ctx), %{source: source, source_path: path.(n)}) end
    rows = [entry.(1, "cli"), entry.(2, "exec"), entry.(3, "vscode"), entry(4, ctx)]
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, 4} = catalog(ctx, {:page, s, rows, nil, :complete})
    ids = ~w(native_1 native_2 native_4 unlisted)
    assert {:ok, %{"native_1" => one} = found} = catalog(ctx, {:rollouts, s, ids})
    assert one == %{path: path.(1), rested_at: nil} and map_size(found) == 1
    assert catalog(ctx, {:rollouts, s, []}) == {:ok, %{}}
  end

  test "a session another app works in offers no turn, whichever agent it is", ctx do
    c = %{ctx.source | vendor: "claude"}
    assert {:ok, :active} = catalog(ctx, {:activate, ctx.source})
    assert {:ok, :active} = catalog(ctx, {:activate, c})
    codex = %{entry(1, ctx) | holder: "external"}
    claude = %{entry(2, ctx) | agent: "claude", holder: "external"}
    assert {:ok, 1} = catalog(ctx, {:page, ctx.source, [codex], nil, :complete})
    assert {:ok, 1} = catalog(ctx, {:page, c, [claude], nil, :complete})
    assert {:ok, :approved} = catalog(ctx, {:grant, ctx.source, "folder", 1})
    by = Map.new(list(ctx, ctx.source), &{&1.agent, &1})

    for {_, row} <- by do
      assert %{activity: "open_elsewhere", restriction: "external_writer"} = row
    end

    for {_, row} <- by, do: assert(row.allowed_actions == ~w(open history notify fork))
    assert {:ok, %{activity: "open_elsewhere"}} = catalog(ctx, {:open, c, by["claude"].task_id})
  end

  # What waits for the owner first, then what is pinned, then the newest, the
  # task ID breaking ties: read in pages of any length, no row is lost or comes
  # twice where one page ends and the next begins.
  test "pages of any length hold the whole list in its order", ctx do
    home = SafeRm.make_tmp_dir!("code-paging")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    path = MachineStore.path(home)
    child = {MachineStore, name: nil, path: path, open?: true}
    ctx = %{ctx | store: start_supervised!(Supervisor.child_spec(child, id: :paging))}
    s = ctx.source
    # Three at each time, so that ties fall on both sides of a page's end.
    rows = for n <- 1..18, do: %{entry(n, ctx) | title: "Row #{n}", updated_at: div(n + 2, 3)}
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, 18} = catalog(ctx, {:page, s, rows, nil, :complete})
    {:ok, db} = Exqlite.Sqlite3.open(path)

    :ok =
      Exqlite.Sqlite3.execute(db, """
      UPDATE coding_tasks SET pinned=1 WHERE title IN ('Row 2','Row 3','Row 7','Row 11','Row 12');
      UPDATE coding_tasks SET archived=1 WHERE title='Row 18';
      INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at)
      SELECT 'turn-'||task_id,task_id,1,primary_thread,'owner','start',
        CASE title WHEN 'Row 9' THEN 'running' ELSE 'needs_input' END,1 FROM coding_tasks
        WHERE title IN ('Row 1','Row 2','Row 3','Row 9','Row 14','Row 18');
      """)

    :ok = Exqlite.Sqlite3.close(db)
    waits = ["Row 1", "Row 2", "Row 3", "Row 14"]
    listed = all(ctx, s, %{limit: 50})
    place = &{&1.title not in waits, not &1.pinned, -&1.updated_at, &1.task_id}
    assert length(listed) == 17
    assert listed == Enum.sort_by(listed, place)
    titles = fn rows -> rows |> Enum.map(& &1.title) |> Enum.sort() end

    for limit <- 1..7 do
      assert all(ctx, s, %{limit: limit}) == listed
      asked = &all(ctx, s, %{limit: limit, filter: &1})
      assert asked.("attention") == Enum.filter(listed, &(&1.title in waits))
      assert asked.("pinned") == Enum.filter(listed, & &1.pinned)
      assert titles.(asked.("active")) == Enum.sort(["Row 9" | waits])
      assert asked.("active") == Enum.filter(listed, &(&1.activity != "idle"))
      assert [%{title: "Row 18"}] = all(ctx, s, %{limit: limit, archived: true})
      found = all(ctx, s, %{limit: limit, search: "row 1"})
      assert found == Enum.filter(listed, &String.starts_with?(&1.title, "Row 1"))
    end
  end

  # A run of `claude -p`, of the SDK or of `codex exec` is a program's until the
  # owner takes it up: writes in it from Fermix, pins it or names it.
  test "sessions a program started are left out of a list that asks for that, or come alone",
       ctx do
    home = SafeRm.make_tmp_dir!("code-automated")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    path = MachineStore.path(home)
    child = {MachineStore, name: nil, path: path, open?: true}
    ctx = %{ctx | store: start_supervised!(Supervisor.child_spec(child, id: :automated))}
    s = ctx.source
    from = fn n -> Enum.at(~w(exec cli automation exec automation vscode exec), rem(n, 7)) end
    rows = for n <- 1..21, do: %{entry(n, ctx) | title: "Row #{n}", source: from.(n)}
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, 21} = catalog(ctx, {:page, s, rows, nil, :complete})
    listed = all(ctx, s, %{limit: 50})
    started = for n <- 1..21, from.(n) in ~w(exec automation), do: "Row #{n}"
    told = fn rows -> for %{automated: true} = row <- rows, do: row.title end
    assert length(listed) == 21 and Enum.sort(told.(listed)) == Enum.sort(started)

    for limit <- 1..4 do
      asked = &all(ctx, s, Map.put(&1, :limit, limit))
      assert asked.(%{automated: false}) == Enum.reject(listed, & &1.automated)
      assert asked.(%{automated: true}) == Enum.filter(listed, & &1.automated)
      found = Enum.filter(listed, &(&1.automated and String.starts_with?(&1.title, "Row 1")))
      assert asked.(%{automated: true, search: "row 1"}) == found
    end

    # A page of a list read one way is no place in the other.
    assert {:ok, %{next_cursor: next}} = catalog(ctx, {:list, s, %{limit: 2, automated: false}})
    other = %{limit: 2, automated: true, cursor: next}
    assert {:error, :stale_page} = catalog(ctx, {:list, s, other})

    # Row 2 is pinned, Row 3 named, Row 4 written in, and Row 7 a terminal's only.
    {:ok, db} = Exqlite.Sqlite3.open(path)

    :ok =
      Exqlite.Sqlite3.execute(db, """
      UPDATE coding_tasks SET pinned=1 WHERE title='Row 2';
      UPDATE coding_tasks SET named=1 WHERE title='Row 3';
      INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at,ended_at)
      SELECT 'turn-'||task_id,task_id,1,primary_thread,'owner',
        CASE title WHEN 'Row 7' THEN 'external' ELSE 'continue' END,'completed',1,2 FROM coding_tasks
        WHERE title IN ('Row 4','Row 7');
      """)

    :ok = Exqlite.Sqlite3.close(db)
    taken_up = ["Row 2", "Row 3", "Row 4"]
    assert Enum.all?(taken_up ++ ["Row 7"], &(&1 in started))
    rows = all(ctx, s, %{automated: true})
    assert Enum.sort(told.(rows)) == Enum.sort(started -- taken_up)
    normal = for row <- all(ctx, s, %{automated: false}), do: row.title
    assert taken_up -- normal == [] and "Row 7" not in normal
  end

  # A list that never ends fails here, a page past the most its rows can fill.
  defp all(ctx, s, query, pages \\ 20) do
    assert pages > 0
    assert {:ok, %{rows: rows, next_cursor: next}} = catalog(ctx, {:list, s, query})
    if next, do: rows ++ all(ctx, s, Map.put(query, :cursor, next), pages - 1), else: rows
  end

  test "a running turn takes steering and a stop, whichever agent runs it", ctx do
    home = SafeRm.make_tmp_dir!("code-steering")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    path = MachineStore.path(home)
    child = {MachineStore, name: nil, path: path, open?: true}
    ctx = %{ctx | store: start_supervised!(Supervisor.child_spec(child, id: :steering))}
    c = %{ctx.source | vendor: "claude"}
    claude = %{entry(2, ctx) | agent: "claude"}
    assert {:ok, :active} = catalog(ctx, {:activate, ctx.source})
    assert {:ok, :active} = catalog(ctx, {:activate, c})
    assert {:ok, 1} = catalog(ctx, {:page, ctx.source, [entry(1, ctx)], nil, :complete})
    assert {:ok, 1} = catalog(ctx, {:page, c, [claude], nil, :complete})
    assert {:ok, :approved} = catalog(ctx, {:grant, ctx.source, "folder", 1})
    {:ok, db} = Exqlite.Sqlite3.open(path)

    :ok =
      Exqlite.Sqlite3.execute(db, """
      INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at)
      SELECT 'turn-'||vendor,task_id,1,thread_id,'owner','start','running',1 FROM coding_threads
      """)

    :ok = Exqlite.Sqlite3.close(db)
    by = Map.new(list(ctx, ctx.source), &{&1.agent, {&1.activity, &1.allowed_actions}})
    for {_agent, row} <- by, do: assert(row == {"running", ~w(open history cancel steer)})
  end

  test "file-only observations coalesce without claiming a known native turn or writer", ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    row = Map.merge(entry(12, ctx), %{stamp: "123:80:10", source_path: "rollout"})
    assert {:ok, 1} = catalog(ctx, {:delta, s, [row]})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    assert {:ok, %{rows: [task]}} = catalog(ctx, {:list, s, %{}})
    assert {:ok, %{turns: [initial]}} = catalog(ctx, {:details, task, nil, 10})

    more = %{row | stamp: "123:103:11", updated_at: 13}
    # Only its time moved.
    assert {:ok, 1} = catalog(ctx, {:delta, s, [more]})
    assert {:ok, %{turns: [current]}} = catalog(ctx, {:details, task, nil, 10})
    assert current.turn_id == initial.turn_id
    assert current.turn_ref == nil and current.status == "observed"

    assert {:ok, %{status: "unknown", holder: "unknown", last_result: nil}} =
             catalog(ctx, {:open, s, task.task_id})

    refute inspect(current) =~ "123:103"
    proof = Map.put(more, :native_turn, "verified-now")
    assert {:ok, 1} = catalog(ctx, {:delta, s, [proof]})
    assert {:ok, %{turns: [verified]}} = catalog(ctx, {:details, task, nil, 10})
    assert verified.turn_id == initial.turn_id and is_binary(verified.turn_ref)
  end

  test "a profile change while fetching a page cannot publish or advance that page", ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    control = :atomics.new(1, [])
    current = fn -> :atomics.get(control, 1) == 0 end

    fetch = fn nil ->
      :atomics.put(control, 1, 1)
      {:ok, [entry(99, ctx)], nil}
    end

    assert {:error, :profile_changed} = Discovery.batch(s, ctx.store, fetch, current)
    assert {:ok, %{rows: []}} = catalog(ctx, {:list, s, %{}})
    assert {:ok, %{cursor: nil}} = catalog(ctx, {:progress, s})
  end

  test "every row names only its working folder, granted or not, on pages, changes and open",
       ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, %{change_cursor: cursor}} = catalog(ctx, {:list, s, %{}})
    row = %{entry(1, ctx) | cwd: Path.join([ctx.folder, "private-parent", "Client work"])}
    assert {:ok, 1} = catalog(ctx, {:delta, s, [row]})
    assert {:ok, %{rows: [task]}} = catalog(ctx, {:list, s, %{}})
    assert {:ok, %{rows: [^task]}} = catalog(ctx, {:changes, s, cursor, 50})
    assert %{folder_name: "Client work", folder_id: "folder", folder_revision: 1} = task
    refute inspect(task) =~ "private-parent"
    assert {:error, :access_required} = catalog(ctx, {:open, s, task.task_id})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, task.folder_id, task.folder_revision})
    assert {:ok, %{rows: [open]}} = catalog(ctx, {:list, s, %{}})
    assert open.folder_name == "Client work"
    assert {:ok, %{folder_name: "Client work"}} = catalog(ctx, {:open, s, task.task_id})

    assert {:ok, {:revoked, [_]}} =
             catalog(ctx, {:ungrant, s, task.folder_id, open.folder_revision})

    assert {:error, :stale_folder} =
             catalog(ctx, {:grant, s, task.folder_id, task.folder_revision})
  end

  test "a grant covers every folder inside it, known now or found later, until it is removed",
       ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    at = fn n, id, cwd -> %{entry(n, ctx) | folder_id: id, cwd: cwd} end
    inner = Path.join(ctx.folder, "apps")

    rows = [
      at.(1, "folder", ctx.folder),
      at.(2, "inner", inner),
      at.(3, "beside", ctx.folder <> "-b")
    ]

    assert {:ok, 3} = catalog(ctx, {:delta, s, rows})

    restricted = fn ->
      for r <- list(ctx, s), r.restricted, into: MapSet.new(), do: r.folder_id
    end

    assert restricted.() == MapSet.new(~w(folder inner beside))

    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    assert restricted.() == MapSet.new(~w(beside))
    deep = at.(4, "deep", Path.join(inner, "lib"))
    assert {:ok, 1} = catalog(ctx, {:delta, s, [deep]})
    assert restricted.() == MapSet.new(~w(beside))
    assert {:ok, %{approved: true, revision: 2} = held} = catalog(ctx, {:folder, s, "inner"})
    assert {:error, :access_inherited} = catalog(ctx, {:ungrant, s, "inner", held.revision})

    assert {:ok, %{revision: rev}} = catalog(ctx, {:folder, s, "folder"})
    assert {:ok, {:revoked, lost}} = catalog(ctx, {:ungrant, s, "folder", rev})
    assert MapSet.new(lost) == MapSet.new(~w(folder inner deep))
    assert restricted.() == MapSet.new(~w(folder inner deep beside))

    assert {:ok, :approved} = catalog(ctx, {:grant, s, "inner", 3})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", rev + 1})
    assert {:ok, {:revoked, ["folder"]}} = catalog(ctx, {:ungrant, s, "folder", rev + 2})
    assert restricted.() == MapSet.new(~w(folder beside))
  end

  test "a folder name with misleading direction controls cannot label an approval", ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    row = %{entry(1, ctx) | cwd: Path.join(ctx.folder, "private\u202Ename")}
    assert {:ok, 1} = catalog(ctx, {:delta, s, [row]})
    assert {:ok, %{rows: [task]}} = catalog(ctx, {:list, s, %{}})
    assert task.restricted
    refute Map.has_key?(task, :folder_name)
    refute "grant" in task.allowed_actions
  end

  test "a folder Code cannot use is named but never offered a grant", ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    gone = Path.join(ctx.folder, "Client work")
    row = %{entry(1, ctx) | cwd: gone, root: gone, project_id: nil}
    row = %{row | folder_id: Inventory.unavailable(gone)}
    assert {:ok, 1} = catalog(ctx, {:delta, s, [row]})
    assert {:ok, %{rows: [task]}} = catalog(ctx, {:list, s, %{}})
    assert task.restricted and task.folder_name == "Client work"
    assert task.restriction == "folder_unavailable"
    assert task.allowed_actions == ~w(forget)
  end

  test "a folder Code cannot use stays unusable inside a granted folder", ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    gone = Path.join(ctx.folder, "Client work")
    row = %{entry(2, ctx) | cwd: gone, root: gone, project_id: nil}
    row = %{row | folder_id: Inventory.unavailable(gone)}
    assert {:ok, 2} = catalog(ctx, {:delta, s, [entry(1, ctx), row]})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    task = Enum.find(list(ctx, s), &(&1[:folder_name] == "Client work"))
    assert task.restriction == "folder_unavailable"
    assert task.allowed_actions == ~w(forget)
    assert {:error, :folder_unavailable} = catalog(ctx, {:open, s, task.task_id})
  end

  test "a folder the computer could not read or find takes its place once a later look finds it",
       ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    later = Path.join(ctx.folder, "Client work")
    seen = %{entry(1, ctx) | cwd: later, root: later, project_id: nil}
    unreadable = %{seen | folder_id: Inventory.unreadable(later)}
    assert {:ok, 2} = catalog(ctx, {:delta, s, [entry(5, ctx), unreadable]})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    task = client(ctx, s)
    assert task.restriction == "folder_unreadable" and task.allowed_actions == ~w(forget)
    assert {:error, :folder_unreadable} = catalog(ctx, {:open, s, task.task_id})
    gone = %{seen | folder_id: Inventory.unavailable(later), updated_at: 2}
    assert {:ok, 1} = catalog(ctx, {:delta, s, [gone]})
    assert client(ctx, s).restriction == "folder_unavailable"
    found = %{seen | folder_id: "client", project_id: "checkout", updated_at: 3}
    other = %{found | native_id: "native_2"}
    assert {:ok, 2} = catalog(ctx, {:delta, s, [other]})
    assert {:ok, 0} = catalog(ctx, {:delta, s, [found]})
    task = Enum.find(list(ctx, s), &(&1.task_id == task.task_id))
    assert "open" in task.allowed_actions and task.project_id == "checkout"
    assert {:ok, %{native_id: "native_1"}} = catalog(ctx, {:open, s, task.task_id})
    moved = %{found | folder_id: "elsewhere", updated_at: 4}
    assert {:ok, _} = catalog(ctx, {:delta, s, [moved]})
    assert {:ok, %{native_id: "native_1"}} = catalog(ctx, {:open, s, task.task_id})
  end

  defp client(ctx, s), do: Enum.find(list(ctx, s), &(&1[:folder_name] == "Client work"))

  test "a new source is gated, duplicate discovery is a no-op, no title or root grants content",
       ctx do
    s = ctx.source
    page = [entry(1, ctx), entry(2, ctx)]
    assert {:error, :not_authorized} = catalog(ctx, {:page, s, page, nil, :complete})
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, 2} = catalog(ctx, {:page, s, page, nil, :complete})
    assert {:ok, 0} = catalog(ctx, {:page, s, page, nil, :complete})
    assert {:ok, %{rows: [a, b], next_cursor: nil}} = catalog(ctx, {:list, s, %{}})
    refute a.task_id == b.task_id
    assert a.project_id == "checkout"
    assert a.restricted and b.restricted
    refute inspect(a) =~ ctx.folder
    assert {:error, :access_required} = catalog(ctx, {:open, s, a.task_id})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    assert {:ok, %{native_id: "native_2"}} = catalog(ctx, {:open, s, a.task_id})
    assert {:ok, 0} = catalog(ctx, {:page, s, page, nil, :complete})

    assert {:ok, %{rows: [%{task_id: id} | _]}} =
             catalog(ctx, {:list, s, %{project_id: "checkout"}})

    assert id == a.task_id
    # A task whose agent Code is not set up for on this computer, as when
    # it may not run here, answers opening and a Send alike, and one that
    # never existed is not found: neither is the device's access.
    assert {:error, :not_found} = catalog(ctx, {:open, s, String.duplicate("0", 32)})
    assert {:ok, :revoked} = catalog(ctx, {:revoke, s})
    assert {:error, :agent_not_set_up} = catalog(ctx, {:open, s, a.task_id})
    assert {:error, :agent_not_set_up} = catalog(ctx, {:profile, s, s.vendor})

    assert %{code: "agent_not_set_up", message: "Code is not set up for" <> _} =
             Protocol.error("request", :agent_not_set_up)

    assert {:error, :not_authorized} = catalog(ctx, {:page, s, page, nil, :complete})
    assert {:ok, %{rows: []}} = catalog(ctx, {:list, s, %{}})
  end

  test "more than 250 threads, archives and stable continuation at the five-page boundary", ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})

    fetch = fn cursor ->
      offset = cursor || 0
      last = min(offset + 50, 289)
      rows = Enum.map((offset + 1)..last, &entry(&1, ctx))
      next = if last < 289, do: last
      {:ok, rows, next}
    end

    assert {:ok, %{cursor: 250, changed: 250}} = Discovery.batch(s, ctx.store, fetch)
    assert {:ok, %{cursor: 250, coverage: "indexing"}} = catalog(ctx, {:progress, s})
    assert {:ok, %{cursor: nil, changed: 39}} = Discovery.batch(s, ctx.store, fetch)
    assert {:ok, %{cursor: nil, coverage: "complete"}} = catalog(ctx, {:progress, s})

    tasks =
      Enum.reduce_while(1..20, {[], nil}, fn _, {all, token} ->
        assert {:ok, %{rows: page, next_cursor: next}} =
                 catalog(ctx, {:list, s, %{cursor: token}})

        assert length(page) <= 50
        {if(next, do: :cont, else: :halt), {all ++ page, next}}
      end)

    assert {all, nil} = tasks
    assert length(Enum.uniq_by(all, & &1.task_id)) == 289
    assert {:ok, %{next_cursor: cursor}} = catalog(ctx, {:list, s, %{}})

    assert {:ok, 1} =
             catalog(ctx, {:page, s, [%{entry(290, ctx) | archived: true}], nil, :complete})

    assert {:ok, %{rows: [_ | _]}} = catalog(ctx, {:list, s, %{cursor: cursor}})
    assert {:ok, %{rows: [_]}} = catalog(ctx, {:list, s, %{archived: true}})
    assert {:ok, %{count: 0}} = MachineStore.operation(:restart_snapshot, server: ctx.store)
  end

  test "the list pages on while sessions change, and the first page's changes cover what moved",
       ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})

    for chunk <- Enum.chunk_every(1..120, 40) do
      assert {:ok, 40} = catalog(ctx, {:delta, s, Enum.map(chunk, &entry(&1, ctx))})
    end

    assert {:ok, %{rows: first, next_cursor: cursor, change_cursor: changes}} =
             catalog(ctx, {:list, s, %{}})

    # Another app writes to a session on the last page and a new one starts.
    moved = %{entry(3, ctx) | updated_at: 5_000}
    assert {:ok, 2} = catalog(ctx, {:delta, s, [moved, entry(121, ctx)]})

    rest =
      Enum.reduce_while(1..10, {[], cursor}, fn _, {all, token} ->
        assert {:ok, %{rows: page, next_cursor: next}} =
                 catalog(ctx, {:list, s, %{cursor: token}})

        {if(next, do: :cont, else: :halt), {all ++ page, next}}
      end)

    assert {later, nil} = rest
    assert {:ok, %{rows: changed, more: false}} = catalog(ctx, {:changes, s, changes, 50})
    ids = Enum.map(first ++ later ++ changed, & &1.task_id)
    assert length(Enum.uniq(ids)) == 121
    assert {:error, :stale_page} = catalog(ctx, {:list, s, %{cursor: cursor, archived: true}})
  end

  test "a repeated provider cursor cannot loop or replace earlier data with an empty page", ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    fetch = fn _ -> {:ok, [entry(1, ctx)], "loop"} end
    assert {:error, :repeated_cursor} = Discovery.batch(s, ctx.store, fetch)
    # The observer that ran the batch records the failure and why (IndexTest).
    assert {:ok, %{cursor: "loop", coverage: "indexing"}} = catalog(ctx, {:progress, s})
    assert {:ok, %{rows: [_]}} = catalog(ctx, {:list, s, %{}})
  end

  test "children resolve under the one parent even if discovered first, Forget suppresses re-import",
       ctx do
    s = ctx.source
    parent = entry(42, ctx)
    child = entry(20, ctx) |> Map.put(:parent_id, parent.native_id)
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, _} = catalog(ctx, {:page, s, [child], 1, :indexing})
    assert {:ok, %{rows: []}} = catalog(ctx, {:list, s, %{}})
    assert {:ok, _} = catalog(ctx, {:page, s, [parent], nil, :complete})
    assert {:ok, %{rows: [task]}} = catalog(ctx, {:list, s, %{}})
    assert task.children == 1
    assert {:error, :access_required} = catalog(ctx, {:children, s, task.task_id, nil, 5})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})

    assert {:ok, %{children: [%{role: "helper", agent: "codex"} = link]}} =
             catalog(ctx, {:children, s, task.task_id, nil, 5})

    refute inspect(link) =~ "native_20"
    refute inspect(link) =~ ctx.folder
    assert {:ok, :forgotten} = catalog(ctx, {:forget, s, task.task_id, task.revision})
    assert {:ok, 0} = catalog(ctx, {:page, s, [parent, child], nil, :complete})
    assert {:ok, %{rows: []}} = catalog(ctx, {:list, s, %{}})
  end

  test "a session's helpers list once each and page on while the session changes", ctx do
    s = ctx.source
    parent = entry(42, ctx)
    helper = &Map.put(entry(&1, ctx), :parent_id, parent.native_id)
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, _} = catalog(ctx, {:page, s, [parent | Enum.map(1..3, helper)], nil, :complete})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    assert {:ok, %{rows: [task]}} = catalog(ctx, {:list, s, %{}})

    assert {:ok, %{children: listed, next_cursor: cursor}} =
             catalog(ctx, {:children, s, task.task_id, nil, 2})

    assert length(listed) == 2
    assert {:ok, _} = catalog(ctx, {:page, s, [helper.(4)], nil, :complete})
    assert {:ok, %{children: rest}} = catalog(ctx, {:children, s, task.task_id, cursor, 5})
    ids = Enum.map(listed ++ rest, & &1.thread_id)
    assert ids == Enum.uniq(ids) and length(ids) >= 3
  end

  # The Ultracode position a session shows is its own latest Fermix turn's:
  # a turn another app ran says nothing.
  test "what a session's latest turn was sent passes over other apps' turns", ctx do
    home = SafeRm.make_tmp_dir!("code-ultracode")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    path = MachineStore.path(home)
    child = {MachineStore, name: nil, path: path, open?: true}
    ctx = %{ctx | store: start_supervised!(Supervisor.child_spec(child, id: :ultracode))}
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, _} = catalog(ctx, {:page, s, [entry(42, ctx)], nil, :complete})
    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    [%{task_id: id} = row] = list(ctx, s)
    for sent <- [:sent_model, :sent_effort, :ultracode], do: refute(Map.has_key?(row, sent))
    assert {:ok, %{thread_id: thread} = task} = catalog(ctx, {:open, s, id})
    assert %{sent_model: nil, sent_effort: nil, ultracode: nil} = task

    turns = [
      {"start", "'one','low',0", {"one", "low", false}},
      {"continue", "'two','high',1", {"two", "high", true}},
      {"external", "NULL,NULL,NULL", {"two", "high", true}},
      {"continue", "'two',NULL,0", {"two", nil, false}},
      {"continue", "NULL,NULL,NULL", {nil, nil, nil}}
    ]

    {:ok, db} = Exqlite.Sqlite3.open(path)

    shown =
      for {{intent, sent, _shown}, seq} <- Enum.with_index(turns, 1) do
        :ok =
          Exqlite.Sqlite3.execute(db, """
          INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,requested_model,effort,ultracode,status,started_at,ended_at)
          VALUES('turn#{seq}','#{id}',#{seq},'#{thread}','owner','#{intent}',#{sent},'completed',1,2)
          """)

        assert {:ok, task} = catalog(ctx, {:open, s, id})
        {task.sent_model, task.sent_effort, task.ultracode}
      end

    :ok = Exqlite.Sqlite3.close(db)
    assert shown == for({_, _, expected} <- turns, do: expected)
  end

  test "a session whose transcript the agent deleted leaves the list after a complete scan",
       ctx do
    home = SafeRm.make_tmp_dir!("code-vanished")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    path = MachineStore.path(home)
    child = {MachineStore, name: nil, path: path, open?: true}
    ctx = %{ctx | store: start_supervised!(Supervisor.child_spec(child, id: :vanished))}
    s = ctx.source
    file = &Path.join(home, "rollout-#{&1}.jsonl")
    for n <- 1..3, do: File.write!(file.(n), "{}\n")
    rows = for n <- 1..3, do: Map.put(entry(n, ctx), :source_path, file.(n))
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, 3} = catalog(ctx, {:page, s, rows, nil, :complete})

    # Fermix ran a turn on the third: its row stays whatever the agent keeps.
    {:ok, db} = Exqlite.Sqlite3.open(path)

    :ok =
      Exqlite.Sqlite3.execute(db, """
      INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at,ended_at)
      SELECT 'turn1',task_id,1,thread_id,'owner','turn','completed',1,2 FROM coding_threads
      WHERE native_id='native_3'
      """)

    :ok = Exqlite.Sqlite3.close(db)
    SafeRm.rm!(file.(2))
    SafeRm.rm!(file.(3))
    first = fn nil -> {:ok, [hd(rows)], nil} end

    assert {:ok, %{changed: 0}} =
             Discovery.batch(s, ctx.store, first, fn -> true end, "list_failed")

    assert length(list(ctx, s)) == 3
    assert {:ok, %{changed: 1, coverage: :complete}} = Discovery.batch(s, ctx.store, first)
    assert length(list(ctx, s)) == 2

    # Nothing keeps it out: a transcript put back is listed again.
    File.write!(file.(2), "{}\n")
    again = fn nil -> {:ok, [Enum.at(rows, 1)], nil} end
    assert {:ok, %{changed: 1}} = Discovery.batch(s, ctx.store, again)
    assert length(list(ctx, s)) == 3
  end

  test "a vendor's helper thread with no parent is no session, and one listed before is withdrawn",
       ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, 2} = catalog(ctx, {:page, s, [entry(1, ctx), entry(2, ctx)], nil, :complete})
    assert {:ok, %{rows: [_, listed], change_cursor: cursor}} = catalog(ctx, {:list, s, %{}})
    helper = Map.merge(entry(1, ctx), %{source: "subAgentOther", parent_id: nil, updated_at: 3})
    fresh = Map.merge(entry(4, ctx), %{source: "subAgentReview", parent_id: nil})
    assert {:ok, 1} = catalog(ctx, {:page, s, [helper, fresh], nil, :complete})
    assert {:ok, %{rows: [kept]}} = catalog(ctx, {:list, s, %{}})
    refute kept.task_id == listed.task_id

    assert {:ok, %{rows: [], removed: [%{task_id: gone}]}} =
             catalog(ctx, {:changes, s, cursor, 50})

    assert gone == listed.task_id
    assert {:ok, 0} = catalog(ctx, {:page, s, [helper, fresh], nil, :complete})
  end

  test "the row cursor coalesces updates, includes a tombstone and never crosses a binding",
       ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, 2} = catalog(ctx, {:page, s, [entry(1, ctx), entry(2, ctx)], nil, :complete})
    assert {:ok, %{rows: [two, one], change_cursor: start}} = catalog(ctx, {:list, s, %{}})
    assert {:ok, 1} = catalog(ctx, {:delta, s, [%{entry(1, ctx) | title: "First change"}]})
    assert {:ok, 1} = catalog(ctx, {:delta, s, [%{entry(1, ctx) | title: "New title"}]})
    assert {:ok, 1} = catalog(ctx, {:delta, s, [entry(3, ctx)]})
    assert {:ok, :forgotten} = catalog(ctx, {:forget, s, two.task_id, two.revision})

    assert {:ok, %{rows: [changed], removed: [], more: true, change_cursor: middle}} =
             catalog(ctx, {:changes, s, start, 1})

    assert changed.task_id == one.task_id and changed.revision == 3
    assert changed.title == "New title"

    assert {:ok, %{rows: [new], removed: [gone], more: false, change_cursor: last}} =
             catalog(ctx, {:changes, s, middle, 50})

    assert gone.task_id == two.task_id and gone.revision > two.revision
    refute new.task_id in [one.task_id, two.task_id]

    assert {:ok, %{rows: [], removed: [], change_cursor: ^last}} =
             catalog(ctx, {:changes, s, last, 50})

    for wrong <- [%{s | owner: "guest"}, %{s | home: "other"}, %{s | generation: "new"}] do
      assert {:error, :stale_page} = catalog(ctx, {:changes, wrong, start, 20})
    end

    assert {:ok, :approved} = catalog(ctx, {:grant, s, "folder", 1})
    assert {:error, :stale_page} = catalog(ctx, {:changes, s, last, 20})
  end

  test "only a bounded tail of metadata changes is kept and stale readers resync", ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, %{change_cursor: cursor}} = catalog(ctx, {:list, s, %{}})

    rows = for n <- 1..50, do: entry(n, ctx)
    assert {:ok, 50} = catalog(ctx, {:page, s, rows, nil, :complete})
    assert {:ok, %{rows: [_ | _]}} = catalog(ctx, {:changes, s, cursor, 50})

    # Past the bound by moving the same rows, each move one more change, in
    # one call: a thousand new sessions take a minute on a busy machine.
    {:ok, db} = Exqlite.Sqlite3.open(:sys.get_state(ctx.store).path)
    move = "UPDATE coding_tasks SET revision=revision+1;"
    assert :ok = Exqlite.Sqlite3.execute(db, String.duplicate(move, 21))
    {:ok, count} = Exqlite.Sqlite3.prepare(db, "SELECT COUNT(*) FROM coding_row_changes")
    assert {:row, [1024]} = Exqlite.Sqlite3.step(db, count)
    :ok = Exqlite.Sqlite3.release(db, count)
    :ok = Exqlite.Sqlite3.close(db)

    assert {:error, :stale_page} = catalog(ctx, {:changes, s, cursor, 50})
    assert {:ok, %{change_cursor: fresh}} = catalog(ctx, {:list, s, %{}})
    assert {:ok, %{rows: [], removed: []}} = catalog(ctx, {:changes, s, fresh, 50})
  end

  # Long names in several bytes a character are the largest rows a computer
  # with ordinary models has.
  test "a page of the list and of its changes holds the fifty rows asked for", ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, %{change_cursor: cursor}} = catalog(ctx, {:list, s, %{}})
    wide = %{title: String.duplicate("👋", 160), model: String.duplicate("💡", 160)}
    rows = for n <- 1..50, do: Map.merge(entry(n, ctx), wide)
    assert {:ok, 50} = catalog(ctx, {:page, s, rows, nil, :complete})
    assert {:ok, 1} = catalog(ctx, {:page, s, [entry(51, ctx)], nil, :complete})

    assert {:ok, %{rows: listed, next_cursor: next} = page} = catalog(ctx, {:list, s, %{}})
    assert length(listed) == 50 and is_binary(next)
    assert {:ok, %{rows: [_], next_cursor: nil}} = catalog(ctx, {:list, s, %{cursor: next}})

    assert {:ok, %{rows: moved, more: true, change_cursor: rest} = changes} =
             catalog(ctx, {:changes, s, cursor, 50})

    assert length(moved) == 50
    assert {:ok, %{rows: [_], more: false}} = catalog(ctx, {:changes, s, rest, 50})
    for held <- [page, changes], do: assert(byte_size(Jason.encode!(held)) > 150_000)
  end

  test "rows too large for one Code line go on in the next page, each read once", ctx do
    s = ctx.source
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    assert {:ok, %{change_cursor: cursor}} = catalog(ctx, {:list, s, %{}})
    # A row carries its model four times, so forty of these pass a line.
    model = String.duplicate("m", 7_000)
    rows = for n <- 1..50, do: %{entry(n, ctx) | model: model}
    assert {:ok, 50} = catalog(ctx, {:page, s, rows, nil, :complete})

    listed = pages(&catalog(ctx, {:list, s, %{cursor: &1}}), nil, & &1.next_cursor)

    changed =
      pages(&catalog(ctx, {:changes, s, &1, 50}), cursor, &if(&1.more, do: &1.change_cursor))

    for pages <- [listed, changed] do
      ids = Enum.map(pages, fn page -> Enum.map(page.rows, & &1.task_id) end)
      assert [first, second] = ids
      assert length(first) > 25 and length(Enum.uniq(first ++ second)) == 50

      # What the home adds to a page, and the line's own envelope, fit too.
      for page <- pages do
        added = 50 * (2 * 128 + 200)
        assert byte_size(Jason.encode!(page)) + added < Protocol.line_bytes()
      end
    end
  end

  defp pages(read, cursor, next, left \\ 5) do
    assert left > 0
    assert {:ok, page} = read.(cursor)

    case next.(page) do
      nil -> [page]
      after_page -> [page | pages(read, after_page, next, left - 1)]
    end
  end

  test "folder evidence cannot be forged by a client or swapped through a symlink", ctx do
    unsafe = Path.join(ctx.folder, "sensitive")
    link = Path.join(ctx.folder, "alias")
    File.mkdir!(unsafe)
    File.ln_s!(unsafe, link)

    assert {:error, :protected_root} =
             Folders.folder(link, ctx.source, home: unsafe, protected: [])

    assert {:error, :protected_root} =
             Folders.folder(ctx.folder, ctx.source, home: unsafe, protected: [])

    assert {:error, :protected_root} =
             Folders.folder(ctx.folder, ctx.source, home: "/elsewhere", protected: [ctx.folder])
  end

  # A folder the computer may not read, such as behind a permission error,
  # is `folder_unreadable` when it is chosen, looked inside or browsed: the
  # word the session row already gives it, never a generic failure.
  test "a folder the computer may not read is folder_unreadable when chosen or browsed", ctx do
    opts = [home: "/elsewhere", protected: []]
    outer = Path.join(ctx.folder, "outer")
    inner = Path.join(outer, "inner")
    File.mkdir_p!(inner)
    assert {:ok, %{cwd: _}} = Folders.folder(inner, ctx.source, opts)

    File.chmod!(outer, 0o000)
    on_exit(fn -> File.chmod(outer, 0o755) end)
    assert Folders.folder(inner, ctx.source, opts) == {:error, :folder_unreadable}
    assert Folders.folder(outer, ctx.source, opts) == {:error, :folder_unreadable}

    scope = Map.merge(ctx.source, %{store: ctx.store, opts: [os_home: outer] ++ opts})
    assert Folders.page(scope, %{}) == {:error, :folder_unreadable}
  end
end
