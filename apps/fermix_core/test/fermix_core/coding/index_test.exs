defmodule FermixCore.Coding.IndexTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.ClaudeSource
  alias FermixCore.Coding.Executor.Discovery
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm
  import ExUnit.CaptureLog

  setup ctx do
    root = SafeRm.make_tmp_dir!("code-file-index")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    dir = Path.join(root, ".claude/projects")
    project = Path.join(root, "checkout")
    File.mkdir_p!(Path.join(dir, "project"))
    File.mkdir_p!(Path.join(project, ".git"))
    # The computer's one clock: the store reads the same one as the index.
    clock = start_supervised!({Agent, fn -> System.os_time(:second) end})
    store = CodingStore.start!(clock: fn -> Agent.get(clock, & &1) end)
    {:ok, id} = MachineStore.operation(:executor_id, server: store)

    source = %{
      vendor: "claude",
      home: "h",
      owner: "owner",
      generation: "binding",
      executor_id: id,
      dir: dir
    }

    test = self()

    watch = fn s ->
      send(test, {:observing, s})
      {:ok, []}
    end

    report = fn s, result -> send(test, {:reported, s, result}) end
    opts = [home: Path.join(root, "fermix"), os_home: root, protected: []]

    # A test tagged `failing: n` sees the first n scans fail.
    failures = start_supervised!({Agent, fn -> ctx[:failing] || 0 end}, id: :failures)

    scan = fn s, server, options ->
      send(test, {:scan, s})

      if Agent.get_and_update(failures, &{&1, &1 - 1}) > 0,
        do: {:error, :rpc_rejected},
        else: Discovery.batch(s, server, &ClaudeSource.page(s, &1, [], options))
    end

    index_opts = [
      name: nil,
      clock: fn -> Agent.get(clock, & &1) end,
      store: store,
      watch: watch,
      report: report,
      profile_mark: fn _ -> :fixture end,
      scan: scan,
      source_opts: opts,
      enabled?: fn -> true end
    ]

    index = start_supervised!({Index, index_opts})

    %{
      index: index,
      index_opts: index_opts,
      source: source,
      project: project,
      store: store,
      opts: opts,
      clock: clock
    }
  end

  # A source as activation takes it: with the account the CLI is signed in
  # to, which the store keeps for sign-in alerts and the index does not.
  defp signed_in(s), do: Map.put(s, :account_id, "work")

  @id "10101010-2345-4789-b010-111111111111"
  defp file(ctx), do: Path.join([ctx.source.dir, "project", @id <> ".jsonl"])

  defp list(ctx) do
    {:ok, page} = MachineStore.operation({:catalog, {:list, ctx.source, %{}}}, server: ctx.store)
    page.rows
  end

  defp coverage(ctx) do
    {:ok, page} = MachineStore.operation({:catalog, {:list, ctx.source, %{}}}, server: ctx.store)
    page.coverage
  end

  defp retry(ctx) do
    %{sources: %{{"h", "owner", "claude"} => %{retry: retry}}} = :sys.get_state(ctx.index)
    retry
  end

  defp initial(ctx),
    do:
      Jason.encode!(%{
        sessionId: @id,
        type: "user",
        cwd: ctx.project,
        message: %{content: "personal prompt"}
      }) <> "\n"

  # Each look at a changed Codex rollout starts Codex, so a rollout being
  # written is looked at once it goes quiet, or every 15 seconds at most.
  test "a Codex rollout being written is looked at once it goes quiet, at most every 15 s",
       ctx do
    s = %{ctx.source | vendor: "codex"}
    assert :ok = Index.activate(signed_in(s), ctx.index)
    assert_receive {:reported, ^s, {:ok, _}}, 10_000
    rollout = Path.join(ctx.source.dir, "rollout.jsonl")
    Index.hint(ctx.index, s, rollout)
    assert {token, timer} = timer(ctx, s)
    assert Process.read_timer(timer) in 201..2_000
    Index.hint(ctx.index, s, rollout)
    assert {again, _} = timer(ctx, s)
    refute again == token
    Agent.update(ctx.clock, &(&1 + 15))
    Index.hint(ctx.index, s, rollout)
    assert {^again, _} = timer(ctx, s)
  end

  defp timer(ctx, s) do
    %{sources: %{{"h", "owner", "codex"} => %{timer: timer}}} = :sys.get_state(ctx.index)
    assert s.vendor == "codex"
    timer
  end

  # What `CodexWatch` looks at: nothing before first use, nor once revoked.
  test "the sources watched for one agent, each with its directory", ctx do
    s = %{ctx.source | vendor: "codex"}
    assert Index.watched("codex", ctx.index) == []
    assert :ok = Index.activate(signed_in(s), ctx.index)
    assert :ok = Index.activate(signed_in(ctx.source), ctx.index)
    assert Index.watched("codex", ctx.index) == [s]
    assert :ok = Index.revoke(s, ctx.index)
    assert Index.watched("codex", ctx.index) == []
  end

  test "no discovery before first use, coalesced hints after close and bounded quiet repair",
       ctx do
    s = ctx.source
    assert Index.status(ctx.index) == %{}
    refute_received {:observing, _}
    assert :ok = Index.activate(signed_in(s), ctx.index)
    assert_receive {:observing, ^s}, 10_000
    assert_receive {:scan, ^s}, 10_000
    assert_receive {:reported, ^s, {:ok, %{changed: 0}}}, 10_000
    File.write!(file(ctx), initial(ctx))
    for _ <- 1..100, do: Index.hint(ctx.index, s, file(ctx))
    assert_receive {:reported, ^s, {:ok, %{changed: 1}}}, 10_000
    assert [%{title: "personal prompt"} = first] = list(ctx)

    File.write!(
      file(ctx),
      ~s({"type":"custom-title","customTitle":"Scope fix","sessionId":"#{@id}"}\n),
      [:append]
    )

    Index.repair(ctx.index)
    assert_receive {:reported, ^s, {:ok, %{changed: 1}}}, 10_000
    assert [%{title: "Scope fix", task_id: id}] = list(ctx)
    assert id == first.task_id

    for _ <- 1..4 do
      Index.repair(ctx.index)
      assert_receive {:reported, ^s, {:ok, %{changed: 0, reads: 0}}}, 10_000
    end

    refute_received {:scan, _}
    assert :ok = Index.revoke(s, ctx.index)
    assert list(ctx) == []
    Index.hint(ctx.index, s, file(ctx))
    assert Index.status(ctx.index) == %{}
  end

  # The regular check looks at the files there are, so a session whose own is
  # gone is what it has to look for, and only a full scan may take it away.
  for {how, look} <- [{"a hint", :hint}, {"the regular check alone", :repair}] do
    test "a session its agent deleted leaves the list after #{how}", ctx do
      s = ctx.source
      File.write!(file(ctx), initial(ctx))
      assert :ok = Index.activate(signed_in(s), ctx.index)
      assert_receive {:scan, ^s}, 10_000
      assert_receive {:reported, ^s, {:ok, %{changed: 1}}}, 10_000
      assert [_] = list(ctx)
      SafeRm.rm!(file(ctx))

      case unquote(look) do
        :hint -> Index.hint(ctx.index, s, file(ctx))
        :repair -> Index.repair(ctx.index)
      end

      assert_receive {:scan, ^s}, 10_000
      assert_receive {:reported, ^s, {:ok, %{changed: 1, coverage: :complete}}}, 10_000
      assert list(ctx) == []

      # Nothing is missing any more, so the next check is a quiet one.
      Index.repair(ctx.index)
      assert_receive {:reported, ^s, {:ok, %{changed: 0, reads: 0}}}, 10_000
      refute_received {:scan, _}
    end
  end

  test "a sign-out unloads the retained sessions of that profile", ctx do
    s = ctx.source
    registry = :"index_registry_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    child = {Index, Keyword.put(ctx.index_opts, :registry, registry)}
    index = start_supervised!(Supervisor.child_spec(child, id: :signed_out))
    profile = {s.home, s.owner, s.vendor}
    {:ok, _} = Registry.register(registry, :retained, {profile, {"native_1", 42}})
    assert :ok = Index.activate(signed_in(s), index)
    assert_receive {:reported, ^s, {:ok, _}}, 10_000
    refute_received :release
    assert :ok = Index.not_ready(profile, :signed_out, index)
    assert_receive :release
    # The sessions stay, watched for the next sign-in.
    assert %{^profile => _} = Index.status(index)
  end

  # A message another session sent may have waited for just that.
  test "a sign-in found ready has the messages that wait looked at", ctx do
    s = ctx.source
    registry = :"index_registry_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, Activity.messages_key(), nil)
    ready = fn "claude", _opts -> %{ready: true, account_id: "work"} end
    opts = Keyword.merge(ctx.index_opts, registry: registry, check: ready)

    # An app's own check, then the one an index makes of what it finds changed.
    index = start_supervised!(Supervisor.child_spec({Index, opts}, id: :asked))
    assert :ok = Index.activate(signed_in(s), index)
    assert_receive :look
    assert_receive {:reported, ^s, {:ok, _}}, 10_000
    refute_received :look
    start_supervised!(Supervisor.child_spec({Index, opts}, id: :restored))
    assert_receive :look, 10_000
  end

  # A run that failed to sign in marks its harness (`Harness.SignIn`). The mark goes
  # with a check that an index makes itself too, which no app asked for.
  test "a sign-in an index finds at its start takes the sign-out mark away", ctx do
    s = ctx.source
    assert :ok = Index.activate(signed_in(s), ctx.index)
    assert_receive {:observing, ^s}
    assert_receive {:reported, ^s, {:ok, _}}, 10_000
    :ok = stop_supervised(Index)

    mark = %{
      marked_at: ~U[2026-12-01 09:00:00Z],
      run_id: "run",
      sign_in_file: nil,
      file_stat: nil
    }

    for vendor <- ~w(codex claude),
        do: :ok = MachineStore.put_mark(vendor, mark, server: ctx.store)

    ready = fn "claude", _opts -> %{ready: true, account_id: "work"} end
    start_supervised!({Index, Keyword.put(ctx.index_opts, :check, ready)})
    # It is watched once the check is recorded.
    assert_receive {:observing, _source}, 10_000
    assert {:ok, marks} = MachineStore.marks(server: ctx.store)
    assert Map.keys(marks) == ["codex"]
  end

  test "a session another app wrote to changes its row again when that minute ends", ctx do
    s = ctx.source
    assert :ok = Index.activate(signed_in(s), ctx.index)
    assert_receive {:reported, ^s, {:ok, %{changed: 0}}}, 10_000
    assert %{lapse: nil} = :sys.get_state(ctx.index)
    File.write!(file(ctx), initial(ctx))
    Index.hint(ctx.index, s, file(ctx))
    assert_receive {:reported, ^s, {:ok, %{changed: 1}}}, 10_000
    assert [%{updated_at: written, activity: "open_elsewhere", revision: revision}] = list(ctx)
    assert %{lapse: {token, _}} = :sys.get_state(ctx.index)

    Agent.update(ctx.clock, fn _ -> written + 60 end)
    send(ctx.index, {:lapse, token})
    assert %{lapse: nil} = :sys.get_state(ctx.index)
    scope = %{home: "h", owner: "owner", executor_id: s.executor_id, changed: 1}
    assert_receive {:reported, ^scope, {:ok, %{changed: 1, outcomes: 0}}}, 10_000
    assert [%{revision: next}] = list(ctx)
    assert next == revision
  end

  test "work another app ended while no index ran is over at the next one's start", ctx do
    s = ctx.source
    began = Agent.get(ctx.clock, & &1) - 7_200
    assert :ok = Index.activate(signed_in(s), ctx.index)
    assert_receive {:reported, ^s, {:ok, %{changed: 0}}}, 10_000

    for {at, changed} <- [{began, 1}, {began + 30, 0}] do
      Agent.update(ctx.clock, fn _ -> at end)
      File.write!(file(ctx), dated(ctx, at), [:append])
      Index.hint(ctx.index, s, file(ctx))
      assert_receive {:reported, ^s, {:ok, %{changed: ^changed}}}, 10_000
    end

    assert [%{updated_at: ^began, activity: "open_elsewhere"}] = list(ctx)
    :ok = stop_supervised(Index)
    Agent.update(ctx.clock, fn _ -> began + 3_600 end)
    start_supervised!({Index, ctx.index_opts})
    scope = %{home: "h", owner: "owner", executor_id: s.executor_id, changed: 1}
    assert_receive {:reported, ^scope, {:ok, %{changed: 1, outcomes: 0}}}, 10_000
    ended = began + 30
    assert [%{updated_at: ^ended, activity: "idle"}] = list(ctx)
  end

  # The clock moves between two reads of it: every end since the last look for
  # one is told, whichever read it falls between.
  test "a minute that ends while the index starts is told", ctx do
    s = ctx.source
    began = Agent.get(ctx.clock, & &1) - 7_200
    assert :ok = Index.activate(signed_in(s), ctx.index)
    assert_receive {:reported, ^s, {:ok, %{changed: 0}}}, 10_000

    for {at, changed} <- [{began, 1}, {began + 30, 0}] do
      Agent.update(ctx.clock, fn _ -> at end)
      File.write!(file(ctx), dated(ctx, at), [:append])
      Index.hint(ctx.index, s, file(ctx))
      assert_receive {:reported, ^s, {:ok, %{changed: ^changed}}}, 10_000
    end

    :ok = stop_supervised(Index)
    Agent.update(ctx.clock, fn _ -> began + 89 end)
    reads = start_supervised!({Agent, fn -> 0 end}, id: :reads)

    # The start and its settling read one second, all after them the next.
    clock = fn ->
      if Agent.get_and_update(reads, &{&1, &1 + 1}) >= 2,
        do: Agent.update(ctx.clock, fn _ -> began + 90 end)

      Agent.get(ctx.clock, & &1)
    end

    start_supervised!({Index, Keyword.put(ctx.index_opts, :clock, clock)})
    scope = %{home: "h", owner: "owner", executor_id: s.executor_id, changed: 1}
    assert_receive {:reported, ^scope, {:ok, %{changed: 1, outcomes: 0}}}, 10_000
    ended = began + 30
    assert [%{updated_at: ^ended, activity: "idle"}] = list(ctx)
  end

  test "a session another app only opened or closed keeps its place, and one it works in moves",
       ctx do
    s = ctx.source
    now = Agent.get(ctx.clock, & &1)
    worked = now - 7_200
    assert :ok = Index.activate(signed_in(s), ctx.index)
    assert_receive {:reported, ^s, {:ok, %{changed: 0}}}, 10_000
    File.write!(file(ctx), dated(ctx, worked))
    Index.hint(ctx.index, s, file(ctx))
    assert_receive {:reported, ^s, {:ok, %{changed: 1}}}, 10_000
    assert [%{updated_at: ^worked, activity: "idle"}] = before = list(ctx)

    File.write!(file(ctx), ~s({"type":"cost-state","sessionId":"#{@id}"}\n), [:append])
    Index.hint(ctx.index, s, file(ctx))
    assert_receive {:reported, ^s, {:ok, %{changed: 0}}}, 10_000
    assert list(ctx) == before

    File.write!(file(ctx), dated(ctx, now), [:append])
    Index.hint(ctx.index, s, file(ctx))
    assert_receive {:reported, ^s, {:ok, %{changed: 1}}}, 10_000
    assert [%{updated_at: ^now, activity: "open_elsewhere"}] = list(ctx)
  end

  defp dated(ctx, at) do
    at = at |> DateTime.from_unix!() |> DateTime.to_iso8601()

    ctx
    |> initial()
    |> Jason.decode!()
    |> Map.put("timestamp", at)
    |> Jason.encode!()
    |> Kernel.<>("\n")
  end

  test "a minute's end the store could not take is told a minute later", ctx do
    s = ctx.source
    assert :ok = Index.activate(signed_in(s), ctx.index)
    assert_receive {:reported, ^s, {:ok, %{changed: 0}}}, 10_000
    File.write!(file(ctx), initial(ctx))
    Index.hint(ctx.index, s, file(ctx))
    assert_receive {:reported, ^s, {:ok, %{changed: 1}}}, 10_000
    assert [%{updated_at: written}] = list(ctx)
    assert %{lapse: {token, _}, lapsed_at: since} = :sys.get_state(ctx.index)

    gone = :"code_store_#{System.unique_integer([:positive])}"
    :sys.replace_state(ctx.index, &%{&1 | store: gone})
    Agent.update(ctx.clock, fn _ -> written + 60 end)

    log =
      capture_log(fn ->
        send(ctx.index, {:lapse, token})
        assert %{lapse: {_, timer}, lapsed_at: ^since} = :sys.get_state(ctx.index)
        assert Process.read_timer(timer) > 30_000
      end)

    assert log =~ "outside writes"
    refute_received {:reported, _, _}

    # The store is back, and the minute after that tells this one's end.
    :sys.replace_state(ctx.index, &%{&1 | store: ctx.store})
    %{lapse: {token, _}} = :sys.get_state(ctx.index)
    Agent.update(ctx.clock, fn _ -> written + 120 end)
    send(ctx.index, {:lapse, token})
    assert_receive {:reported, _, {:ok, %{changed: 1}}}, 10_000
    assert [%{activity: "idle"}] = list(ctx)
  end

  test "a corrupt header never hides a valid row, fabricates a new one or fails the agent", ctx do
    File.write!(file(ctx), initial(ctx))
    invalid = String.replace(file(ctx), @id, "99999999-2323-4123-b234-123456789abc")
    File.write!(invalid, "not json\n")
    assert :ok = Index.activate(signed_in(ctx.source), ctx.index)
    assert_receive {:reported, _, {:ok, %{changed: 1, coverage: :complete}}}, 10_000
    assert [_] = list(ctx)
    assert [%{agent: "claude", state: "complete"}] = coverage(ctx)
  end

  # An app that asked while the list was being read holds that it is, until it
  # hears of a change: the end of the reading is one, with no row changed.
  test "a list that has been read whole tells the apps, though it has no row to change", ctx do
    {index, id} = told(ctx, [])
    assert :ok = Index.activate(signed_in(ctx.source), index)
    assert_receive {:reported, _, {:ok, %{changed: 0, coverage: :complete}}}, 10_000
    assert [%{state: "complete"}] = coverage(ctx)
    assert_receive {:coding_index, ^id}, 10_000

    # Read whole again with nothing new, it says nothing.
    assert :ok = Index.activate(signed_in(ctx.source), index)
    assert_receive {:reported, _, {:ok, %{changed: 0, coverage: :complete}}}, 10_000
    :sys.get_state(index)
    refute_received {:coding_index, _}
  end

  # Each page but the last leaves the list "indexing", which an app that asks
  # meanwhile is told, however complete the list was before.
  test "a list of several pages read whole again tells the apps each time", ctx do
    page = fn
      nil -> {:ok, [], "second"}
      "second" -> {:ok, [], nil}
    end

    {index, id} = told(ctx, scan: fn s, store, _opts -> Discovery.batch(s, store, page) end)

    for _again <- 1..2 do
      assert :ok = Index.activate(signed_in(ctx.source), index)
      assert_receive {:reported, _, {:ok, %{changed: 0, coverage: :complete}}}, 10_000
      assert_receive {:coding_index, ^id}, 10_000
      :sys.get_state(index)
      refute_received {:coding_index, _}
    end
  end

  test "a list that missed events and was read again tells the apps both times", ctx do
    test = self()

    watch = fn _source ->
      port = listener()
      send(test, {:listening, port})
      {:ok, [port]}
    end

    {index, id} = told(ctx, watch: watch)
    assert :ok = Index.activate(signed_in(ctx.source), index)
    assert_receive {:listening, port}, 10_000
    assert_receive {:reported, _, {:ok, %{coverage: :complete}}}, 10_000
    assert_receive {:coding_index, ^id}, 10_000
    :sys.get_state(index)
    refute_received {:coding_index, _}

    send(index, {port, {:data, {:eol, "!overflow"}}})
    assert_receive {:coding_index, ^id}, 10_000
    assert_receive {:reported, _, {:ok, %{changed: 0, coverage: :complete}}}, 10_000
    assert_receive {:coding_index, ^id}, 10_000
    assert [%{state: "complete"}] = coverage(ctx)
  end

  # An index whose changes this test hears, as an app does.
  defp told(ctx, opts) do
    registry = :"code_index_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, "h", "owner"}, :watch)
    opts = ctx.index_opts |> Keyword.merge(opts) |> Keyword.put(:registry, registry)
    {start_supervised!({Index, opts}, id: :told), ctx.source.executor_id}
  end

  @tag failing: 1
  test "a failed scan is retried on a schedule, and the list says why until one succeeds", ctx do
    s = ctx.source
    assert :ok = Index.activate(signed_in(s), ctx.index)
    assert_receive {:reported, ^s, {:error, :rpc_rejected}}, 10_000
    assert {token, timer} = retry(ctx)
    assert [%{agent: "claude", state: "incomplete", reason: "list_failed"}] = coverage(ctx)
    assert Process.read_timer(timer) in 1..30_000

    send(ctx.index, {:retry, {"h", "owner", "claude"}, token})
    assert_receive {:reported, ^s, {:ok, %{coverage: :complete}}}, 10_000
    assert retry(ctx) == nil
    assert [%{state: "complete"} = row] = coverage(ctx)
    refute Map.has_key?(row, :reason)
  end

  @tag failing: 10
  test "a scan that keeps failing is retried three times, then waits for a refresh", ctx do
    s = ctx.source
    assert :ok = Index.activate(signed_in(s), ctx.index)
    assert_receive {:reported, ^s, {:error, :rpc_rejected}}, 10_000

    for bound <- [30_000, 120_000, 600_000] do
      assert {token, timer} = retry(ctx)
      assert Process.read_timer(timer) in (div(bound, 2) + 1)..bound
      send(ctx.index, {:retry, {"h", "owner", "claude"}, token})
      assert_receive {:reported, ^s, {:error, :rpc_rejected}}, 10_000
    end

    assert retry(ctx) == nil
    assert [%{state: "incomplete", reason: "list_failed"}] = coverage(ctx)
  end

  # A watch whose results the test queues: `:port` opens a listener that
  # says it is ready and waits, `:silent` one that says nothing, anything else
  # is the watch's answer.
  defp watching(ctx, results) do
    test = self()
    queued = start_supervised!({Agent, fn -> results end}, id: :watch_results)

    watch = fn s ->
      result = queued |> Agent.get_and_update(&next_watch/1) |> answer()
      send(test, {:watched, s, result})
      result
    end

    start_supervised!({Index, Keyword.put(ctx.index_opts, :watch, watch)}, id: :watching_index)
  end

  defp next_watch([result | rest]), do: {result, rest}
  defp next_watch([]), do: {:port, []}

  defp answer(:port), do: {:ok, [listener()]}
  defp answer(:silent), do: {:ok, [listener("exec cat")]}
  defp answer(result), do: result

  defp listener(script \\ "echo '!ready' 2>/dev/null; exec cat") do
    opts = [:binary, :exit_status, line: 8192, args: ["-c", script]]
    Port.open({:spawn_executable, "/bin/sh"}, opts)
  end

  defp watched(index) do
    %{sources: %{{"h", "owner", "claude"} => item}} = :sys.get_state(index)
    item
  end

  # Who holds which session is read from Claude Code's own list, by `Shown`,
  # and takes no scan of the sessions' files.
  test "a sign that a Claude process came or went goes to the reader of its list", ctx do
    processes = Path.join(Path.dirname(ctx.source.dir), "sessions")
    File.mkdir!(processes)
    s = Map.put(ctx.source, :live_dir, processes)
    ctx = %{ctx | index_opts: Keyword.put(ctx.index_opts, :shown, self())}
    index = watching(ctx, [:port])
    assert :ok = Index.activate(signed_in(s), index)
    assert_receive {:watched, ^s, {:ok, [port]}}, 10_000
    assert_receive {:reported, ^s, {:ok, %{coverage: :complete}}}, 10_000
    line = Path.join(processes, "4242.json")
    send(index, {port, {:data, {:eol, line}}})
    assert %{timer: nil, active: nil, pending: nil} = watched(index)
    assert_received {:"$gen_cast", {:changed, {"h", "owner", _}, ^processes}}
  end

  # Read sooner, a session written between the reading and the listener's start
  # would stay unseen on any system.
  test "the sessions are read only once the listener says that it started", ctx do
    s = ctx.source
    index = watching(ctx, [:silent])
    assert :ok = Index.activate(signed_in(s), index)
    assert_receive {:watched, ^s, {:ok, [port]}}, 10_000
    assert %{watching: :starting, active: nil} = watched(index)
    refute_received {:reported, ^s, _}
    send(index, {port, {:data, {:eol, "!ready"}}})
    assert_receive {:reported, ^s, {:ok, %{coverage: :complete}}}, 10_000
    assert %{watching: :native} = watched(index)
  end

  test "a listener that never says it started is given up and started again", ctx do
    s = ctx.source
    index = watching(ctx, [:silent, :port])
    assert :ok = Index.activate(signed_in(s), index)
    assert_receive {:watched, ^s, {:ok, [port]}}, 10_000

    log =
      capture_log(fn ->
        send(index, {:watch_deadline, port})
        assert %{watching: :unavailable, rewatch: {_, _}} = watched(index)
      end)

    assert log =~ "Code lost its watch on claude session files: :not_ready"
    %{rewatch: {token, _}} = watched(index)
    send(index, {:rewatch, {"h", "owner", "claude"}, token})
    assert_receive {:watched, ^s, {:ok, [_]}}, 10_000
    assert_receive {:reported, ^s, {:ok, %{coverage: :complete}}}, 10_000
    assert %{watching: :native, lost: false} = watched(index)
  end

  test "a lost listener starts again after a short wait, and the list says why until it reads what was missed",
       ctx do
    s = ctx.source
    index = watching(ctx, [:port, :port])
    assert :ok = Index.activate(signed_in(s), index)
    assert_receive {:watched, ^s, {:ok, [port]}}, 10_000
    assert_receive {:reported, ^s, {:ok, %{coverage: :complete}}}, 10_000

    log =
      capture_log(fn ->
        send(index, {port, {:exit_status, 1}})
        assert %{watching: :unavailable, rewatch: {_, timer}} = watched(index)
        assert Process.read_timer(timer) in 1..5_000
      end)

    assert log =~ "Code lost its watch on claude session files"
    assert [%{state: "incomplete", reason: "watch_stopped"}] = coverage(ctx)

    %{rewatch: {token, _}} = watched(index)
    send(index, {:rewatch, {"h", "owner", "claude"}, token})
    assert_receive {:watched, ^s, {:ok, [_]}}, 10_000
    assert_receive {:reported, ^s, {:ok, %{coverage: :complete}}}, 10_000
    assert %{watching: :native, rewatch: nil, lost: false} = watched(index)
    assert [%{state: "complete"}] = coverage(ctx)
  end

  # The three tries are for one spell of trouble. An engine runs for months, and
  # a loss long ago must not leave its list without a watch today.
  test "the regular check starts a listener that is gone, and tries it as often as at first",
       ctx do
    s = ctx.source
    failed = {:error, :listener_unavailable}
    index = watching(ctx, [:port, failed, failed, failed, :port])
    assert :ok = Index.activate(signed_in(s), index)
    assert_receive {:watched, ^s, {:ok, [port]}}, 10_000
    assert_receive {:reported, ^s, {:ok, %{coverage: :complete}}}, 10_000

    capture_log(fn ->
      send(index, {port, {:exit_status, 1}})

      for _ <- 1..3 do
        assert %{rewatch: {token, _}} = watched(index)
        send(index, {:rewatch, {"h", "owner", "claude"}, token})
        assert_receive {:watched, ^s, ^failed}, 10_000
      end

      assert %{watching: :unavailable, rewatch: nil, rewatches: 3} = watched(index)
      :ok = Index.repair(index)
      assert_receive {:watched, ^s, {:ok, [_]}}, 10_000
    end)

    assert_receive {:reported, ^s, {:ok, %{coverage: :complete}}}, 10_000
    assert %{watching: :native, lost: false} = watched(index)

    # One that has run until the next check has all its tries again.
    :ok = Index.repair(index)
    assert %{rewatches: 0} = watched(index)
  end

  test "the regular check watches a CLI that has kept its first session since", ctx do
    s = ctx.source

    index =
      watching(ctx, [{:error, :no_session_directory}, {:error, :no_session_directory}, :port])

    assert :ok = Index.activate(signed_in(s), index)
    assert_receive {:watched, ^s, {:error, :no_session_directory}}, 10_000
    assert_receive {:reported, ^s, _}, 10_000

    log =
      capture_log(fn ->
        :ok = Index.repair(index)
        assert_receive {:watched, ^s, {:error, :no_session_directory}}, 10_000
        assert %{watching: {:unavailable, :no_session_directory}, lost: false} = watched(index)
      end)

    refute log =~ "Code lost its watch"
    :ok = Index.repair(index)
    assert_receive {:watched, ^s, {:ok, [_]}}, 10_000
    assert_receive {:reported, ^s, {:ok, %{coverage: :complete}}}, 10_000
    assert %{watching: :native} = watched(index)
  end

  test "a listener that cannot start again is tried three times, logged once, then waits for a refresh",
       ctx do
    s = ctx.source
    failed = {:error, :listener_unavailable}
    index = watching(ctx, [:port, failed, failed, failed])
    assert :ok = Index.activate(signed_in(s), index)
    assert_receive {:watched, ^s, {:ok, [port]}}, 10_000
    assert_receive {:reported, ^s, {:ok, %{coverage: :complete}}}, 10_000

    log =
      capture_log(fn ->
        send(index, {port, {:exit_status, 1}})

        for bound <- [5_000, 30_000, 120_000] do
          assert %{rewatch: {token, timer}} = watched(index)
          assert Process.read_timer(timer) in (div(bound, 2) + 1)..bound
          send(index, {:rewatch, {"h", "owner", "claude"}, token})
          assert_receive {:watched, ^s, ^failed}, 10_000
        end

        assert %{watching: :unavailable, rewatch: nil, lost: true} = watched(index)
      end)

    assert length(String.split(log, "Code lost its watch on claude session files")) == 2
    assert [%{state: "incomplete", reason: "watch_stopped"}] = coverage(ctx)

    # A refresh watches again from the start.
    assert :ok = Index.activate(signed_in(s), index)
    assert_receive {:watched, ^s, {:ok, [_]}}, 10_000
    assert %{watching: w, rewatch: nil, rewatches: 0} = watched(index)
    assert w in [:native, :starting]
  end
end
