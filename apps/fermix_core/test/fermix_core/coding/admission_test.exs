defmodule FermixCore.Coding.AdmissionTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.AgentFacts
  alias FermixCore.Coding.Executor.ClaudeTerminalSupervisor
  alias FermixCore.Coding.Executor.Delivery
  alias FermixCore.Coding.Executor.RestartGuard
  alias FermixCore.Coding.Executor.SessionDoor
  alias FermixCore.Coding.Executor.Supervisor, as: CodingSupervisor
  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixCore.Coding.Store.Recovery
  alias FermixCore.Coding.Telemetry
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.SafeRm

  setup do
    home = SafeRm.make_tmp_dir!("code-admission")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    file = MachineStore.path(home)
    # The test answers the process-group probe: a group is present until
    # the test says otherwise, and no host group is ever asked about.
    test = self()
    proofs = start_supervised!(Supervisor.child_spec({Agent, fn -> %{} end}, id: :proofs))

    check = fn pgid ->
      send(test, {:probe, pgid})
      Agent.get(proofs, &Map.get(&1, pgid, :ok))
    end

    store =
      start_supervised!({MachineStore, name: nil, path: file, open?: true, group_check: check})

    %{db_path: file, store: store, check: check, proofs: proofs}
  end

  defp exec(store, op), do: MachineStore.operation(op, server: store)

  # A session a real Code turn left loaded: begun with the test as the owner
  # the store watches, dispatched on `pgid`, and settled idle by the test.
  # Returns the turn's receipt and its claim.
  defp kept_session(store, id, pgid, limit \\ 1) do
    root = SafeRm.make_tmp_dir!("code-admission-" <> id)
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    source = %{home: "home", owner: "owner", vendor: "codex", account_id: "a", generation: "p"}
    folder = %{folder_id: "folder_" <> id, project_id: "project", cwd: root}
    {:ok, :active} = exec(store, {:catalog, {:activate, source}})
    {:ok, [_]} = exec(store, {:catalog, {:folders, source, [folder]}})
    {:ok, :approved} = exec(store, {:catalog, {:grant, source, folder.folder_id, 1}})
    claim = turn_claim(id, root, limit)
    assert {:ok, {:new, r}} = begin(store, claim)
    assert {:ok, :dispatching} = exec(store, {:dispatch, id, r.generation, "worker_1", pgid})
    assert {:ok, %{outcome: "completed"}} = exec(store, {:turn, {:settle, r, "completed", :idle}})
    {r, claim}
  end

  # A Code turn's begin as its owner sends it: the store watches the caller.
  defp begin(store, claim) do
    owner = Map.take(claim, [:home, :owner]) |> Map.put(:executor_id, "executor")
    scope = Map.merge(owner, %{opts: [registry: nil], trace: Telemetry.metadata(claim)})
    exec(store, {:turn, {:begin, Map.put(claim, :observe, scope)}})
  end

  defp turn_claim(id, root, limit) do
    %{
      actor: "phone_a",
      home: "home",
      owner: "owner",
      source: :code,
      roots: [root],
      cwd: root,
      folder_revision: 2,
      vendor_config: %{},
      profile: "p",
      holder: id,
      generation: "lease_" <> id,
      request_id: "turn_request_" <> id,
      action: "start",
      digest: "turn_digest_" <> id,
      limit: limit,
      expected_rev: 0,
      task_id: "task_" <> id,
      turn_id: "turn_" <> id,
      agent: "codex",
      project_id: "project",
      folder_id: "folder_" <> id,
      title: "A small task"
    }
  end

  defp prove(ctx, pgid, answer), do: Agent.update(ctx.proofs, &Map.put(&1, pgid, answer))
  defp fences(store), do: :sys.get_state(store).fences

  defmodule IsolatedSupervisor do
    def start_link(opts) do
      case Agent.get_and_update(opts[:attempts], &{&1, &1 + 1}) do
        0 -> {:error, :shutdown}
        _ -> Supervisor.start_link([], strategy: :one_for_one)
      end
    end
  end

  test "an exhausted local supervisor retries only when its own cooldown ends", %{store: store} do
    attempts = start_supervised!({Agent, fn -> 0 end})
    guard = start_supervised!({RestartGuard, {IsolatedSupervisor, attempts: attempts}})
    assert %{retry: token} = :sys.get_state(guard)
    send(guard, {:retry, make_ref()})
    assert %{retry: ^token} = :sys.get_state(guard)
    assert {:ok, {:new, _}} = exec(store, {:reserve, run("job", :one_shot, "/repo")})
    send(guard, {:retry, token})
    assert %{child: pid} = :sys.get_state(guard)
    assert [] = Supervisor.which_children(pid)
    send(guard, {:retry, token})
    assert %{child: ^pid} = :sys.get_state(guard)
    assert Agent.get(attempts, & &1) == 2
    assert {:ok, %{count: 1}} = exec(store, :restart_snapshot)
  end

  test "the execution ledger precedes its dependents and discovery has its own restart budget" do
    assert {:ok, {%{strategy: :rest_for_one}, [store | rest]}} = CodingSupervisor.init([])
    assert store.id == MachineStore
    assert %{restart: :permanent} = Supervisor.child_spec(CodingSupervisor, [])
    index = Enum.find(rest, &(&1.id == FermixCore.Coding.Executor.Index))
    refute match?({FermixCore.Coding.Executor.Index, :start_link, _}, index.start)
    # A Send takes a kept answer whether or not discovery runs.
    owners = [AccountCheck, UsageCheck, AgentFacts]
    for owner <- owners, do: assert(owner in Enum.map(rest, & &1.id))
    # What waited over a restart is handed over whether or not discovery runs,
    # and only once a Codex session it starts would have its tools.
    assert [SessionDoor, Delivery] =
             for(%{id: id} <- rest, id in [Delivery, SessionDoor], do: id)
  end

  # Last, so its own start again restarts nothing, and guarded, so a switch that
  # keeps ending does not end the runtime beside it.
  test "a terminal's requests have the last place and a restart budget of their own" do
    assert {:ok, {%{strategy: :rest_for_one}, children}} = CodingSupervisor.init([])
    assert %{id: ClaudeTerminalSupervisor, start: start} = List.last(children)
    assert {RestartGuard, :start_link, [{ClaudeTerminalSupervisor, []}]} = start
  end

  test "a supervised writer recovers a lost preset before the first admission", ctx do
    preset = run("first", :one_shot, "/repo", %{action: "preset"})
    assert {:ok, {:new, _}} = exec(ctx.store, {:reserve, preset})
    :ok = stop_supervised(MachineStore)

    s =
      start_supervised!({MachineStore, name: nil, path: ctx.db_path, open?: true, recover: true})

    assert {:ok, %{count: 0}} = exec(s, :restart_snapshot)
    assert {:ok, {:new, _}} = exec(s, {:reserve, run("next", :code, "/repo")})
  end

  defp run(id, source, root, overrides \\ %{}) do
    Map.merge(
      %{
        holder: id,
        source: source,
        roots: [root],
        generation: "boot_1",
        actor: "phone_a",
        home: "home",
        request_id: "request_" <> id,
        digest: "digest_" <> id,
        action: "start",
        expected_rev: 0,
        limit: 1
      },
      overrides
    )
  end

  # A claim the product frees by name, as `Executor.Preset` does: reserved
  # through the store and finished with `{:finish_preset, holder, generation}`,
  # which the store also runs for a preset whose owner is lost.
  defp preset(id, source, root), do: run(id, source, root, %{action: "preset"})
  defp finish(store, id), do: exec(store, {:finish_preset, id, "boot_1"})

  test "the executor is created once, stays local and survives a driver disappearing", ctx do
    assert {:ok, id} = exec(ctx.store, :executor_id)
    assert "ex_" <> suffix = id
    assert byte_size(suffix) >= 20
    :ok = stop_supervised(MachineStore)
    again = start_supervised!({MachineStore, name: nil, path: ctx.db_path})
    assert {:ok, ^id} = exec(again, :executor_id)
    assert {:ok, conn} = Sqlite3.open(ctx.db_path, mode: :readonly)

    try do
      for table <-
            ~w(coding_tasks coding_threads coding_sources coding_turns coding_reservations coding_changes coding_requests coding_runs coding_project_roots coding_recaps) do
        assert :ok = Sqlite3.execute(conn, "SELECT * FROM #{table} LIMIT 0")
      end

      assert {:error, _} = Sqlite3.execute(conn, "SELECT * FROM coding_routes LIMIT 0")
    after
      :ok = Sqlite3.close(conn)
    end
  end

  test "a preset caller lost during dispatch wakes the restart and fences its exact group", %{
    store: s
  } do
    parent = self()
    claim = run("preset", :one_shot, "/repo", %{action: "preset"})

    task =
      Task.async(fn ->
        assert {:ok, {:new, "preset"}} = exec(s, {:reserve, claim})
        assert {:ok, :dispatching} = exec(s, {:dispatch, "preset", "boot_1", "worker", 321})
        send(parent, {:launched, self()})

        receive do
          :finish -> :done
        after
          15_000 -> flunk("preset was not stopped")
        end
      end)

    pid = task.pid
    assert_receive {:launched, ^pid}, 10_000
    assert {:ok, %{revision: rev, count: 1}} = exec(s, :restart_snapshot)
    assert {:ok, :deferred} = exec(s, {:restart, :defer, rev, self()})
    Task.shutdown(task, :brutal_kill)
    assert_receive {:coding_drained, ^rev}
    assert {:ok, [["preset", "boot_1", "worker", 321, "test-boot"]]} = exec(s, :fences)
    assert {:ok, :cancelled} = exec(s, {:restart, :cancel, rev, self()})
    other = run("other", :one_shot, "/repo")
    assert {:error, {:workspace_locked, _}} = exec(s, {:reserve, other})
    assert {:ok, :released} = exec(s, {:reaped, "preset", "boot_1", "worker", 321})
    assert {:ok, {:new, "other"}} = exec(s, {:reserve, other})
  end

  test "boot recovers legacy preset claims only after proof that the process group is gone",
       ctx do
    preset = run("legacy", :one_shot, "/repo", %{action: "preset"})
    assert {:ok, {:new, _}} = exec(ctx.store, {:reserve, preset})
    assert {:ok, :dispatching} = exec(ctx.store, {:dispatch, "legacy", "boot_1", "w", 42})
    :ok = stop_supervised(MachineStore)

    s =
      start_supervised!(
        {MachineStore, name: nil, path: ctx.db_path, open?: true, group_check: ctx.check}
      )

    assert {:ok, _} = exec(s, {:turn, :recover})
    assert {:ok, %{held: 1, released: 0}} = exec(s, :recheck_fences)
    prove(ctx, 42, {:error, :esrch})
    assert {:ok, %{held: 0, released: 1}} = exec(s, :recheck_fences)
    assert {:ok, %{count: 0}} = exec(s, :restart_snapshot)
    assert {:ok, {:new, _}} = exec(s, {:reserve, run("next", :one_shot, "/repo")})
  end

  test "a fence left while the engine runs is checked again until its group is gone", ctx do
    chat = run("chat", :one_shot, "/repo", %{action: "preset"})
    assert {:ok, {:new, _}} = exec(ctx.store, {:reserve, chat})
    assert {:ok, :dispatching} = exec(ctx.store, {:dispatch, "chat", "boot_1", "w", 42})
    assert {:ok, :fenced} = exec(ctx.store, {:finish_preset, "chat", "boot_1"})
    next = run("next", :one_shot, "/repo")
    assert {:error, {:workspace_locked, _}} = exec(ctx.store, {:reserve, next})

    # While the group is present the folder stays locked, and the wait
    # doubles from a second to a minute, where it stays.
    for wait <- [1_000, 2_000, 4_000, 8_000, 16_000, 32_000, 60_000, 60_000] do
      assert %{wait: ^wait, token: token} = fences(ctx.store)
      send(ctx.store, {:recheck_fences, token})
      assert_receive {:probe, 42}
    end

    assert %{wait: 60_000} = fences(ctx.store)
    assert {:error, {:workspace_locked, _}} = exec(ctx.store, {:reserve, next})

    # A lost worker starts it again at the first wait; an old token is ignored.
    stale = fences(ctx.store).token
    :ok = MachineStore.recheck(ctx.store)
    assert %{wait: 1_000, token: token} = fences(ctx.store)
    send(ctx.store, {:recheck_fences, stale})
    assert %{wait: 1_000, token: ^token} = fences(ctx.store)
    refute_received {:probe, 42}

    prove(ctx, 42, {:error, :esrch})
    send(ctx.store, {:recheck_fences, token})
    assert_receive {:probe, 42}
    assert %{rows: [], token: nil, timer: nil} = fences(ctx.store)
    assert {:ok, {:new, "next"}} = exec(ctx.store, {:reserve, next})
  end

  test "a fence whose group cannot be checked holds only its own folder", ctx do
    for {id, root, pgid} <- [{"a", "/one", 42}, {"b", "/two", 43}] do
      preset = run(id, :one_shot, root, %{action: "preset", limit: 2})
      assert {:ok, {:new, _}} = exec(ctx.store, {:reserve, preset})
      assert {:ok, :dispatching} = exec(ctx.store, {:dispatch, id, "boot_1", "w", pgid})
      assert {:ok, :fenced} = exec(ctx.store, {:finish_preset, id, "boot_1"})
    end

    prove(ctx, 42, {:error, :einval})
    prove(ctx, 43, {:error, :esrch})

    log =
      capture_log(fn ->
        assert {:ok, %{released: 1, failed: failed}} = exec(ctx.store, :recheck_fences)
        assert failed == %{{"a", "boot_1"} => {:group_unverified, :einval}}
        assert {:ok, %{released: 0, failed: ^failed}} = exec(ctx.store, :recheck_fences)
      end)

    assert length(String.split(log, "the writer of a (boot_1) could not be checked")) == 2
    assert {:ok, [["a", "boot_1", "w", 42, "test-boot"]]} = exec(ctx.store, :fences)
    # The unverified fence still holds a slot, so the next run needs a second.
    assert {:ok, {:new, _}} =
             exec(ctx.store, {:reserve, run("c", :one_shot, "/two", %{limit: 2})})

    assert {:error, {:workspace_locked, _}} =
             exec(ctx.store, {:reserve, run("d", :one_shot, "/one")})
  end

  describe "a fence recorded under a boot" do
    # The store records which boot of this computer each group was started
    # in. A reboot ends every process and may hand a recorded number to
    # another, so a group from an earlier boot is gone without asking.
    setup ctx do
      :ok = stop_supervised(MachineStore)
      %{ctx | store: boot_store(ctx, {:ok, "boot-a"})}
    end

    test "is released after a reboot without asking about its number", ctx do
      fence(ctx.store, "a", "/one", 42)
      s = restart(ctx, {:ok, "boot-b"})

      assert {:ok, %{released: 1, held: 0}} = exec(s, :recheck_fences)
      refute_received {:probe, 42}
      assert {:ok, {:new, _}} = exec(s, {:reserve, run("next", :one_shot, "/one")})
    end

    test "is asked about in the boot that recorded it", ctx do
      fence(ctx.store, "a", "/one", 42)
      s = restart(ctx, {:ok, "boot-a"})

      assert {:ok, %{released: 0, held: 1}} = exec(s, :recheck_fences)
      assert_received {:probe, 42}
    end

    test "stays fenced, said once, while this boot cannot be read", ctx do
      fence(ctx.store, "a", "/one", 42)
      s = restart(ctx, {:error, :enoent})

      log =
        capture_log(fn ->
          assert {:ok, %{released: 0, failed: failed}} = exec(s, :recheck_fences)
          assert failed == %{{"a", "boot_1"} => {:boot_unverified, :enoent}}
          assert {:ok, %{released: 0, failed: ^failed}} = exec(s, :recheck_fences)
        end)

      assert length(String.split(log, "the writer of a (boot_1) could not be checked")) == 2
      refute_received {:probe, 42}
    end

    # A boot that could not be read is read again while it is unread, so
    # the folder is not locked for the engine's whole life. The read runs
    # beside the store, so one that hangs keeps no call waiting, and a
    # readable answer checks the fences at once.
    test "is released once this boot can be read again, with no restart, and a read held open keeps no call waiting",
         ctx do
      fence(ctx.store, "a", "/one", 42)
      test = self()
      reads = start_supervised!(Supervisor.child_spec({Agent, fn -> :unread end}, id: :boot))

      # The store's own read as it starts finds nothing; each later read is
      # held for the test to answer.
      read_boot = fn ->
        case Agent.get_and_update(reads, &{&1, :held}) do
          :unread ->
            {:error, :enoent}

          :held ->
            send(test, {:reading, self()})

            receive do
              {:answer, boot} -> boot
            after
              30_000 -> {:error, :unanswered}
            end
        end
      end

      :ok = stop_supervised(MachineStore)

      s =
        start_supervised!(
          {MachineStore,
           name: nil, path: ctx.db_path, open?: true, group_check: ctx.check, read_boot: read_boot}
        )

      capture_log(fn ->
        assert {:ok, %{released: 0, failed: failed}} = exec(s, :recheck_fences)
        assert failed == %{{"a", "boot_1"} => {:boot_unverified, :enoent}}
      end)

      assert_receive {:reading, reader}, 10_000
      %{reading_boot: reading} = :sys.get_state(s)
      assert {:ok, "ex_" <> _} = exec(s, :executor_id)
      assert {:ok, %{released: 0}} = exec(s, :recheck_fences)
      assert %{reading_boot: ^reading} = :sys.get_state(s)

      prove(ctx, 42, {:error, :esrch})
      send(reader, {:answer, {:ok, "boot-a"}})
      assert_receive {:probe, 42}, 10_000
      assert {:ok, %{released: 0, failed: failed}} = exec(s, :recheck_fences)
      assert failed == %{}
      assert {:ok, {:new, _}} = exec(s, {:reserve, run("next", :one_shot, "/one")})

      # Read once it answers, never again.
      assert %{boot: {:ok, "boot-a"}, reading_boot: nil} = :sys.get_state(s)
    end

    # A read that ends without an answer leaves the boot unread, for the
    # next pass to read again; an answer from a read the store stopped
    # waiting on changes nothing.
    test "a read that ends without an answer is read again at the next check" do
      tag = make_ref()
      monitor = make_ref()
      state = %{status: :open, boot: {:error, :enoent}, reading_boot: {tag, monitor}}

      log =
        capture_log(fn ->
          assert %{boot: {:error, {:boot_read_lost, :killed}}, reading_boot: nil} =
                   lost = Recovery.boot_lost(state, monitor, :killed)

          assert Recovery.boot_answered(lost, tag, {:ok, "boot-b"}) == lost
          assert Recovery.boot_answered(state, make_ref(), {:ok, "boot-b"}) == state
        end)

      assert log =~ "ended without an answer (:killed)"
    end

    test "one recorded without a boot is asked about by its number", ctx do
      :ok = stop_supervised(MachineStore)
      unread = boot_store(ctx, {:error, :enoent})
      fence(unread, "a", "/one", 42)
      s = restart(ctx, {:ok, "boot-b"})

      assert {:ok, %{released: 0, held: 1}} = exec(s, :recheck_fences)
      assert_received {:probe, 42}
      prove(ctx, 42, {:error, :esrch})
      assert {:ok, %{released: 1}} = exec(s, :recheck_fences)
    end
  end

  defp boot_store(ctx, boot) do
    start_supervised!(
      {MachineStore,
       name: nil,
       path: ctx.db_path,
       open?: true,
       group_check: ctx.check,
       read_boot: fn -> boot end}
    )
  end

  defp restart(ctx, boot) do
    :ok = stop_supervised(MachineStore)
    boot_store(ctx, boot)
  end

  defp fence(store, id, root, pgid) do
    preset = run(id, :one_shot, root, %{action: "preset"})
    assert {:ok, {:new, _}} = exec(store, {:reserve, preset})
    assert {:ok, :dispatching} = exec(store, {:dispatch, id, "boot_1", "w", pgid})
    assert {:ok, :fenced} = exec(store, {:finish_preset, id, "boot_1"})
  end

  test "a settled preset drops its owner monitor even when the caller lives on", %{store: s} do
    preset = run("fast", :one_shot, "/repo", %{action: "preset"})
    assert {:ok, {:new, _}} = exec(s, {:reserve, preset})
    assert {:monitors, monitors} = Process.info(s, :monitors)
    assert {:process, self()} in monitors
    assert {:ok, :released} = exec(s, {:finish_preset, "fast", "boot_1"})
    assert {:monitors, remaining} = Process.info(s, :monitors)
    refute {:process, self()} in remaining
  end

  test "chat and job runs keep out of each other's roots, Code of nobody's, and each has a capacity of its own",
       %{store: s} do
    a = run("a", :code, "/repo", %{roots: ["/repo", "/extra"]})
    b = run("b", :one_shot, "/extra", %{roots: ["/extra", "/repo"]})
    assert {:ok, {:new, "a"}} = exec(s, {:reserve, a})
    assert {:ok, {:new, "b"}} = exec(s, {:reserve, b})
    inside = run("c", :one_shot, "/extra/lib")
    assert {:error, {:workspace_locked, "/extra/lib"}} = exec(s, {:reserve, inside})
    assert {:error, :max_active} = exec(s, {:reserve, %{inside | roots: ["/c"]}})
    assert {:error, :code_capacity_full} = exec(s, {:reserve, run("d", :code, "/d")})
    assert {:ok, {:duplicate, "a"}} = exec(s, {:reserve, %{a | holder: "other"}})
    assert {:error, :request_conflict} = exec(s, {:reserve, %{a | digest: "changed"}})
  end

  test "any number of Code sessions work in one folder at once, beside a run there", %{store: s} do
    assert {:ok, {:new, "job"}} = exec(s, {:reserve, run("job", :one_shot, "/repo")})

    for id <- ~w(a b c), root = if(id == "c", do: "/repo/lib", else: "/repo") do
      assert {:ok, {:new, ^id}} = exec(s, {:reserve, run(id, :code, root, %{limit: 3})})
    end

    assert {:error, :code_capacity_full} =
             exec(s, {:reserve, run("d", :code, "/repo", %{limit: 3})})
  end

  test "a single racing run wins a workspace in either order", %{store: s} do
    race = [run("a", :one_shot, "/repo"), run("b", :one_shot, "/repo")]

    results =
      race |> Task.async_stream(&exec(s, {:reserve, &1}), timeout: 15_000) |> Enum.to_list()

    assert Enum.count(results, &match?({:ok, {:ok, {:new, _}}}, &1)) == 1
    assert {:ok, {:error, {:workspace_locked, "/repo"}}} in results
  end

  test "an uncertain outcome keeps the writer fenced across restart", ctx do
    a = run("a", :one_shot, "/repo/app", %{action: "preset"})
    b = run("b", :one_shot, "/repo")
    assert {:ok, {:new, _}} = exec(ctx.store, {:reserve, a})
    assert {:ok, :dispatching} = exec(ctx.store, {:dispatch, "a", "boot_1", "worker_1", 321})
    assert {:error, :stale_generation} = exec(ctx.store, {:finish_preset, "a", "prior"})
    # It ends while its group is still recorded: no proof yet that it exited.
    assert {:ok, :fenced} = exec(ctx.store, {:finish_preset, "a", "boot_1"})
    :ok = stop_supervised(MachineStore)
    again = start_supervised!({MachineStore, name: nil, path: ctx.db_path, open?: true})
    assert {:error, {:workspace_locked, "/repo"}} = exec(again, {:reserve, b})
    assert {:ok, :released} = exec(again, {:reaped, "a", "boot_1", "worker_1", 321})
    assert {:ok, {:new, "b"}} = exec(again, {:reserve, b})
  end

  test "planned restarts recheck writers, pause only new launches and notify on the last exit", %{
    store: s
  } do
    a = preset("a", :code, "/repo")
    b = preset("b", :one_shot, "/second")
    assert {:ok, first} = exec(s, :restart_snapshot)
    assert first.count == 0
    assert {:ok, {:new, _}} = exec(s, {:reserve, a})
    assert {:error, :writers_changed} = exec(s, {:restart, :defer, first.revision, self()})
    assert {:ok, %{count: 1} = active} = exec(s, :restart_snapshot)
    assert {:ok, :deferred} = exec(s, {:restart, :defer, active.revision, self()})
    assert {:error, :restart_pending} = exec(s, {:reserve, b})
    assert {:ok, :cancelled} = exec(s, {:restart, :cancel, active.revision, self()})
    assert {:ok, {:new, _}} = exec(s, {:reserve, b})
    assert {:ok, %{count: 2} = both} = exec(s, :restart_snapshot)
    assert {:ok, :deferred} = exec(s, {:restart, :defer, both.revision, self()})
    assert {:ok, :released} = finish(s, "b")
    refute_received {:coding_drained, _}
    assert {:ok, :released} = finish(s, "a")
    assert_receive {:coding_drained, revision}
    assert revision == both.revision
    assert {:error, :restart_pending} = exec(s, {:reserve, b})
  end

  test "dispatch binds the actual process group once, independently of the app and task token", %{
    store: s
  } do
    a = run("a", :code, "/repo")
    assert {:ok, {:new, _}} = exec(s, {:reserve, a})
    assert {:error, :stale_generation} = exec(s, {:dispatch, "a", "bad", "worker_1", 321})
    assert {:ok, :dispatching} = exec(s, {:dispatch, "a", "boot_1", "worker_1", 321})
    assert {:error, :stale_generation} = exec(s, {:dispatch, "a", "boot_1", "worker_2", 324})
    assert {:ok, %{count: 1} = active} = exec(s, :restart_snapshot)
    assert {:ok, :stopping} = exec(s, {:restart, :now, active.revision, self()})
    assert {:error, :restart_pending} = exec(s, {:reserve, run("b", :one_shot, "/other")})
  end

  test "a caller crash cannot release an active CLI before the exact process group exits", %{
    store: s
  } do
    claim = preset("old", :one_shot, "/a")
    assert {:ok, {:new, _}} = exec(s, {:reserve, claim})
    assert {:ok, :dispatching} = exec(s, {:dispatch, "old", "boot_1", "worker_1", 321})
    assert {:ok, :fenced} = finish(s, "old")
    other = run("other", :one_shot, "/a")
    assert {:error, {:workspace_locked, "/a"}} = exec(s, {:reserve, other})
    assert {:error, :stale_generation} = exec(s, {:reaped, "old", "boot_1", "wrong", 321})
    assert {:error, :stale_generation} = exec(s, {:reaped, "old", "boot_1", "worker_1", 322})
    assert {:ok, :released} = exec(s, {:reaped, "old", "boot_1", "worker_1", 321})
    assert {:ok, {:new, "other"}} = exec(s, {:reserve, other})
  end

  test "a fenced writer keeps its slot until its exact group is proven gone", %{store: s} do
    for {id, source, pgid} <- [{"chat", :one_shot, 321}, {"code", :code, 322}] do
      assert {:ok, {:new, _}} = exec(s, {:reserve, preset(id, source, "/" <> id)})
      assert {:ok, :dispatching} = exec(s, {:dispatch, id, "boot_1", "worker_1", pgid})
      assert {:ok, :fenced} = finish(s, id)
    end

    assert {:error, :max_active} = exec(s, {:reserve, run("chat2", :one_shot, "/c")})
    assert {:error, :code_capacity_full} = exec(s, {:reserve, run("code2", :code, "/d")})
    assert {:ok, :released} = exec(s, {:reaped, "chat", "boot_1", "worker_1", 321})
    assert {:ok, :released} = exec(s, {:reaped, "code", "boot_1", "worker_1", 322})
    assert {:ok, {:new, "chat2"}} = exec(s, {:reserve, run("chat2", :one_shot, "/c")})
    assert {:ok, {:new, "code2"}} = exec(s, {:reserve, run("code2", :code, "/d")})
  end

  test "a retained session keeps its slot and its process, and its next turn reuses both",
       %{store: s} do
    {%{generation: lease} = first, claim} = kept_session(s, "a", 321)
    full = run("c", :code, "/c", %{displace: false})
    assert {:error, :code_capacity_full} = exec(s, {:reserve, full})

    task = %{home: "home", owner: "owner"}
    assert {:ok, %{revision: rev}} = exec(s, {:catalog, {:open, task, first.task_id}})

    next = %{
      claim
      | action: "continue",
        expected_rev: rev,
        request_id: "turn_request_a2",
        digest: "turn_digest_a2",
        turn_id: "turn_a2"
    }

    assert {:ok, {:new, %{generation: ^lease} = second}} = begin(s, next)
    assert {:error, :stale_generation} = exec(s, {:dispatch, "a", lease, "worker_2", 999})
    assert {:ok, :dispatching} = exec(s, {:dispatch, "a", lease, "worker_1", 321})

    # A turn whose CLI already exited leaves nothing loaded.
    assert {:ok, :reaped} = exec(s, {:reaped, "a", lease, "worker_1", 321})
    assert {:ok, _} = exec(s, {:turn, {:settle, second, "completed", :idle}})
    assert {:ok, {:new, "c"}} = exec(s, {:reserve, full})
  end

  test "at the limit an idle session is marked releasing, its owner asked once, and its slot reassigned only once its exact group is gone",
       %{store: s} do
    {%{generation: lease}, _claim} = kept_session(s, "a", 321)
    b = run("b", :code, "/new")

    # The store names the owner it watches and asks it in the same call.
    test = self()
    assert {:error, {:displace, ^test}} = exec(s, {:reserve, b})
    assert_received {:unload, ^lease}
    assert {:error, :code_capacity_full} = exec(s, {:reserve, b})
    refute_received {:unload, _}
    assert {:error, :stale_generation} = exec(s, {:reaped, "a", lease, "worker_0", 321})
    assert {:error, :code_capacity_full} = exec(s, {:reserve, b})
    assert {:ok, :released} = exec(s, {:reaped, "a", lease, "worker_1", 321})
    assert {:ok, {:new, "b"}} = exec(s, {:reserve, b})
  end

  test "a worker's exit for a row the fence check already freed is confirmed", ctx do
    {%{generation: lease}, _claim} = kept_session(ctx.store, "a", 42)
    test = self()
    assert {:error, {:displace, ^test}} = exec(ctx.store, {:reserve, run("b", :code, "/b")})
    prove(ctx, 42, {:error, :esrch})
    assert {:ok, %{held: 0, released: 1}} = exec(ctx.store, :recheck_fences)
    assert {:ok, :released} = exec(ctx.store, {:reaped, "a", lease, "worker_1", 42})
    # The same holder's exit with another worker or group is still refused.
    assert {:ok, {:new, "b"}} = exec(ctx.store, {:reserve, run("b", :code, "/b")})
    assert {:ok, :dispatching} = exec(ctx.store, {:dispatch, "b", "boot_1", "worker_1", 43})
    assert {:error, :stale_generation} = exec(ctx.store, {:reaped, "b", "boot_1", "worker_0", 43})
  end

  test "a starting, running or waiting session is never displaced", %{store: s} do
    a = run("a", :code, "/repo")
    assert {:ok, {:new, _}} = exec(s, {:reserve, a})
    assert {:error, :code_capacity_full} = exec(s, {:reserve, run("b", :code, "/b")})
    assert {:ok, :dispatching} = exec(s, {:dispatch, "a", "boot_1", "worker_1", 321})
    assert {:error, :code_capacity_full} = exec(s, {:reserve, run("b", :code, "/b")})
  end

  test "a retained or releasing session left by a crash is settled by the fence check", ctx do
    _a = kept_session(ctx.store, "a", 42, 2)
    _b = kept_session(ctx.store, "b", 43, 2)
    # A Send at the limit marks one of them releasing and asks its owner.
    claim = run("c", :code, "/c", %{limit: 2})
    test = self()
    assert {:error, {:displace, ^test}} = exec(ctx.store, {:reserve, claim})
    assert_received {:unload, _lease}
    :ok = stop_supervised(MachineStore)

    s =
      start_supervised!(
        {MachineStore, name: nil, path: ctx.db_path, open?: true, group_check: ctx.check}
      )

    assert {:ok, _} = exec(s, {:turn, :recover})
    assert {:ok, %{held: 2, released: 0}} = exec(s, :recheck_fences)
    assert {:error, :code_capacity_full} = exec(s, {:reserve, claim})
    prove(ctx, 42, {:error, :esrch})
    assert {:ok, %{held: 1, released: 1}} = exec(s, :recheck_fences)
    assert {:ok, {:new, "c"}} = exec(s, {:reserve, claim})
  end

  test "an invalid operation cannot crash the machine writer or erase a held checkout", %{
    store: s
  } do
    assert {:ok, {:new, _}} = exec(s, {:reserve, run("a", :one_shot, "/busy")})

    assert {:error, :invalid_claim} =
             exec(s, {:turn, {:begin, %{action: "start", source: :code, roots: ["/busy"]}}})

    assert {:error, :unknown_operation} = exec(s, {:unmapped, %{"value" => "bad"}})
    # Only the store itself frees a writer by name: its fence check, and a
    # lost owner's session marked releasing.
    assert {:error, :unknown_operation} = exec(s, {:release, "a", "boot_1"})
    assert {:error, :unknown_operation} = exec(s, {:releasing, "a", "boot_1"})
    assert {:error, {:workspace_locked, _}} = exec(s, {:reserve, run("b", :one_shot, "/busy")})
  end
end
