defmodule FermixCore.Coding.JournalTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Cutover
  alias FermixCore.Coding.Journal
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.WorkerManager
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  setup do
    project = SafeRm.make_tmp_dir!("code-journey")
    on_exit(fn -> SafeRm.rm_rf!(project) end)
    store = CodingStore.start!()

    repo =
      start_supervised!(
        {Repo,
         name: nil,
         enabled: true,
         database_path: Path.join(project, "home.db"),
         coding_store: store}
      )

    {:ok, context} = Cutover.ensure(server: repo)

    source = %{
      home: context.home,
      owner: "owner",
      vendor: "codex",
      account_id: "account",
      generation: "profile"
    }

    folder = %{folder_id: "folder", project_id: "project", cwd: project}
    {:ok, :active} = MachineStore.operation({:catalog, {:activate, source}}, server: store)
    {:ok, [_]} = MachineStore.operation({:catalog, {:folders, source, [folder]}}, server: store)

    {:ok, :approved} =
      MachineStore.operation({:catalog, {:grant, source, "folder", 1}}, server: store)

    claim = %{
      actor: "phone",
      home: context.home,
      owner: "owner",
      source: :code,
      roots: [project],
      cwd: project,
      folder_revision: 2,
      profile: "profile",
      holder: "thread",
      generation: "lease_1",
      request_id: "req1",
      action: "start",
      digest: Protocol.digest(%{text: "synthetic prompt"}),
      limit: 1,
      expected_rev: 0,
      task_id: "task",
      turn_id: "turn",
      agent: "codex",
      account_id: "account",
      project_id: "project",
      folder_id: "folder",
      title: "A small task"
    }

    %{store: store, repo: repo, context: context, claim: claim, root: project}
  end

  defp machine(ctx, op), do: MachineStore.operation(op, server: ctx.store)

  test "an opted-in task commits its own source trail with settlement, outside the delivery log",
       ctx do
    run = fn op -> machine(ctx, {:brief, ctx.claim, "project", 1, op}) end
    assert {:ok, :current} = run.({:select, true, 0})
    assert {:ok, {:new, receipt}} = machine(ctx, {:turn, {:begin, ctx.claim}})
    evidence = %{owner: "Use the server check.", agent: "A targeted check passed."}
    receipt = Map.put(receipt, :brief, evidence)
    assert {:ok, change} = machine(ctx, {:turn, {:settle, receipt, "completed", :release}})
    refute inspect(change) =~ "server"
    assert {:ok, [job]} = run.({:pending, System.system_time(:second) + 360})
    assert Enum.map(job["sources"], & &1["kind"]) == ~w(observed owner agent)
    assert Enum.all?(job["sources"], &(&1["turn_id"] == "turn"))
    refute hd(job["sources"])["text"] =~ "passed"
    assert {:ok, events} = machine(ctx, {:journal, {:pending, ctx.claim.home}})
    refute inspect(events) =~ "targeted"
  end

  test "vendor expiry creates a separate sign-in notice, while Forget withdraws every result",
       ctx do
    assert {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, ctx.claim}})
    r = Map.put(r, :failure, "authentication_required")
    assert {:ok, _} = machine(ctx, {:turn, {:settle, r, "failed", :release}})
    assert {:ok, 2} = Journal.flush(ctx.context, server: ctx.repo)
    inbox = fn -> Repo.coding({:notices, ctx.context.home, "owner", 0}, server: ctx.repo) end
    assert {:ok, [result, auth]} = inbox.()
    assert result.kind == "failed" and auth.kind == "login" and auth.subject == "login.codex"
    assert auth.task_id == result.task_id and auth.turn_id == result.turn_id
    refute inspect(auth) =~ "authentication_required"
    assert {:ok, :forgotten} = machine(ctx, {:catalog, {:forget, ctx.claim, "task", 2}})
    assert {:ok, 1} = Journal.flush(ctx.context, server: ctx.repo)
    assert {:ok, []} = inbox.()
  end

  test "a real worker dispatches only after a durable receipt, then a dropped ack cannot repeat delivery",
       ctx do
    assert {:ok, {:new, receipt}} = machine(ctx, {:turn, {:begin, ctx.claim}})
    assert receipt.task_id == "task"

    assert {:ok, {:duplicate, ^receipt}} =
             machine(ctx, {:turn, {:begin, %{ctx.claim | holder: "new", turn_id: "other"}}})

    assert {:error, :request_conflict} =
             machine(ctx, {:turn, {:begin, %{ctx.claim | digest: "changed"}}})

    manager = start_supervised!({WorkerManager, name: nil})

    spec = %{
      id: "turn",
      vendor: "codex",
      mode: "interactive",
      source: "code",
      task_id: "task",
      turn_id: "turn",
      program: "/bin/cat",
      argv: [],
      cwd: ctx.root,
      env: %{},
      lease: %{holder: "thread", generation: "lease_1", store: ctx.store}
    }

    assert {:ok, stream} = WorkerManager.start(spec, manager)
    ref = stream.ref
    assert :ok = WorkerManager.input(stream, "synthetic prompt\n")
    assert_receive {:command_host_data, ^ref, "synthetic prompt\n"}, 10_000
    WorkerManager.ack(stream)
    assert :ok = WorkerManager.cancel(stream)
    assert_receive {:command_host_exit, ^ref, {:error, :cancelled}}, 10_000
    assert {:ok, change} = machine(ctx, {:turn, {:settle, receipt, "interrupted", :release}})
    assert {:ok, [^change]} = machine(ctx, {:journal, {:pending, ctx.context.home}})
    refute inspect(change) =~ "synthetic prompt"

    assert {:ok, :accepted} =
             Repo.coding({:change, ctx.context.executor_id, change}, server: ctx.repo)

    assert {:ok, :duplicate} =
             Repo.coding({:change, ctx.context.executor_id, change}, server: ctx.repo)

    assert {:ok, 1} = Journal.flush(ctx.context, server: ctx.repo)
    assert {:ok, 0} = Journal.flush(ctx.context, server: ctx.repo)

    assert {:ok, [notice]} =
             Repo.coding({:notices, ctx.context.home, "owner", 0}, server: ctx.repo)

    assert notice.turn_id == "turn"
    assert notice.kind == "interrupted"
    assert {:ok, []} = Repo.coding({:notices, ctx.context.home, "other", 0}, server: ctx.repo)

    assert {:error, :already_terminal} =
             machine(ctx, {:turn, {:settle, receipt, "completed", :release}})
  end

  test "restart never replays dispatch and fences work whose exit is unproven", ctx do
    assert {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, ctx.claim}})

    assert {:ok, :dispatching} =
             machine(ctx, {:dispatch, r.thread_id, r.generation, "worker_1", 222})

    assert {:ok, "dispatching"} = machine(ctx, {:turn, {:state, r}})
    assert {:ok, 1} = machine(ctx, {:turn, :recover})
    assert {:ok, 0} = machine(ctx, {:turn, :recover})
    assert {:ok, "unknown"} = machine(ctx, {:turn, {:state, r}})
    assert {:ok, [%{outcome: "unknown"}]} = machine(ctx, {:journal, {:pending, ctx.context.home}})

    other = %{
      ctx.claim
      | holder: "writer2",
        task_id: "task2",
        turn_id: "next",
        request_id: "next"
    }

    assert {:error, {:workspace_locked, _}} = machine(ctx, {:turn, {:begin, other}})
    assert {:ok, {:duplicate, ^r}} = machine(ctx, {:turn, {:begin, ctx.claim}})
  end

  test "a pre-dispatch failure never acquires a fence or repeats launch on restart", ctx do
    assert {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, ctx.claim}})
    assert {:ok, 1} = machine(ctx, {:turn, :recover})
    assert {:ok, "interrupted"} = machine(ctx, {:turn, {:state, r}})
    assert {:ok, %{count: 0}} = machine(ctx, :restart_snapshot)
    assert {:ok, 1} = Journal.flush(ctx.context, server: ctx.repo)

    assert {:ok, [%{kind: "interrupted"}]} =
             Repo.coding({:notices, ctx.context.home, "owner", 0}, server: ctx.repo)
  end

  test "missing change, foreign generation and stale task revision cannot release or signal a result",
       ctx do
    assert {:ok, {:new, receipt}} = machine(ctx, {:turn, {:begin, ctx.claim}})
    stale = %{receipt | generation: "boot-old"}

    assert {:error, :stale_generation} =
             machine(ctx, {:turn, {:settle, stale, "completed", :release}})

    assert {:ok, change} = machine(ctx, {:turn, {:settle, receipt, "failed", :release}})
    later = %{change | seq: change.seq + 1}

    assert {:error, {:change_gap, 1}} =
             Repo.coding({:change, ctx.context.executor_id, later}, server: ctx.repo)

    assert {:error, :unconfirmed_change} = machine(ctx, {:journal, {:ack, later}})
    assert {:ok, []} = Repo.coding({:notices, ctx.context.home, "owner", 0}, server: ctx.repo)
    next = %{ctx.claim | request_id: "req2", turn_id: "next", expected_rev: 1, action: "continue"}
    assert {:error, {:stale_revision, 2}} = machine(ctx, {:turn, {:begin, next}})
    assert {:ok, {:new, second}} = machine(ctx, {:turn, {:begin, %{next | expected_rev: 2}}})
    assert second.thread_id == receipt.thread_id
  end
end
