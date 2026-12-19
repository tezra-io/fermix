defmodule FermixCore.Coding.IndexTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Discovery
  alias FermixCore.Coding.Index
  alias FermixCore.Coding.Sources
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
    store = CodingStore.start!()
    {:ok, id} = MachineStore.operation(:executor_id, server: store)

    source = %{
      vendor: "claude",
      home: "h",
      owner: "owner",
      account_id: "work",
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
        else: Discovery.batch(s, server, &Sources.claude_page(s, &1, [], options))
    end

    clock = start_supervised!({Agent, fn -> System.os_time(:second) end})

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
    assert :ok = Index.activate(s, ctx.index)
    assert_receive {:reported, ^s, {:ok, _}}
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

  test "no discovery before first use, coalesced hints after close and bounded quiet repair",
       ctx do
    s = ctx.source
    assert Index.status(ctx.index) == %{}
    refute_received {:observing, _}
    assert :ok = Index.activate(s, ctx.index)
    assert_receive {:observing, ^s}
    assert_receive {:scan, ^s}
    assert_receive {:reported, ^s, {:ok, %{changed: 0}}}
    File.write!(file(ctx), initial(ctx))
    for _ <- 1..100, do: Index.hint(ctx.index, s, file(ctx))
    assert_receive {:reported, ^s, {:ok, %{changed: 1}}}, 10_000
    assert [first] = list(ctx)
    refute inspect(first) =~ "personal prompt"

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

  test "a sign-out unloads the retained sessions of that profile", ctx do
    s = ctx.source
    registry = :"index_registry_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    child = {Index, Keyword.put(ctx.index_opts, :registry, registry)}
    index = start_supervised!(Supervisor.child_spec(child, id: :signed_out))
    profile = {s.home, s.owner, s.vendor}
    {:ok, _} = Registry.register(registry, :retained, {"thread", "lease", profile})
    assert :ok = Index.activate(s, index)
    assert_receive {:reported, ^s, {:ok, _}}
    refute_received :release
    assert :ok = Index.suspend(profile, :signed_out, index)
    assert_receive :release
  end

  test "a session another app wrote to changes its row again when that minute ends", ctx do
    s = ctx.source
    assert :ok = Index.activate(s, ctx.index)
    assert_receive {:reported, ^s, {:ok, %{changed: 0}}}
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
    assert_receive {:reported, ^scope, {:ok, %{changed: 1, outcomes: 0}}}
    assert [%{revision: next}] = list(ctx)
    assert next == revision + 1
  end

  test "a minute's end the store could not take stays for the next end to cover", ctx do
    s = ctx.source
    assert :ok = Index.activate(s, ctx.index)
    assert_receive {:reported, ^s, {:ok, %{changed: 0}}}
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
        assert %{lapse: nil, lapsed_at: ^since} = :sys.get_state(ctx.index)
      end)

    assert log =~ "outside writes"
    refute_received {:reported, _, _}
  end

  test "a corrupt header never hides a valid row, fabricates a new one or fails the agent", ctx do
    File.write!(file(ctx), initial(ctx))
    invalid = String.replace(file(ctx), @id, "99999999-2323-4123-b234-123456789abc")
    File.write!(invalid, "not json\n")
    assert :ok = Index.activate(ctx.source, ctx.index)
    assert_receive {:reported, _, {:ok, %{changed: 1, coverage: :complete}}}, 10_000
    assert [_] = list(ctx)
    assert [%{agent: "claude", state: "complete"}] = coverage(ctx)
  end

  @tag failing: 1
  test "a failed scan is retried on a schedule, and the list says why until one succeeds", ctx do
    s = ctx.source
    assert :ok = Index.activate(s, ctx.index)
    assert_receive {:reported, ^s, {:error, :rpc_rejected}}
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
    assert :ok = Index.activate(s, ctx.index)
    assert_receive {:reported, ^s, {:error, :rpc_rejected}}

    for bound <- [30_000, 120_000, 600_000] do
      assert {token, timer} = retry(ctx)
      assert Process.read_timer(timer) in (div(bound, 2) + 1)..bound
      send(ctx.index, {:retry, {"h", "owner", "claude"}, token})
      assert_receive {:reported, ^s, {:error, :rpc_rejected}}, 10_000
    end

    assert retry(ctx) == nil
    assert [%{state: "incomplete", reason: "list_failed"}] = coverage(ctx)
  end
end
