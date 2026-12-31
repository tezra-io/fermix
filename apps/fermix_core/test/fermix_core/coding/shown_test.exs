defmodule FermixCore.Coding.ShownTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm
  import ExUnit.CaptureLog

  @lease_ms 600_000

  setup do
    store = CodingStore.start!()
    {:ok, executor} = MachineStore.operation(:executor_id, server: store)
    folder = SafeRm.make_tmp_dir!("code-shown")
    on_exit(fn -> SafeRm.rm_rf!(folder) end)
    # Claude Code's own directory, one small file for each process alive now.
    processes = Path.join(folder, "sessions")
    File.mkdir!(processes)

    s = %{
      home: "home1",
      owner: "owner",
      account_id: "account",
      vendor: "claude",
      generation: "binding1",
      executor_id: executor,
      actor: "mac-app"
    }

    row = %{
      native_id: "native_1",
      title: "Rounding rule",
      cwd: folder,
      root: folder,
      agent: "claude",
      source: "cli",
      model: "native_model",
      holder: "external",
      updated_at: 1,
      project_id: "checkout",
      folder_id: "folder",
      archived: false
    }

    assert {:ok, :active} = catalog(store, {:activate, s})
    assert {:ok, 1} = catalog(store, {:page, s, [row], nil, :complete})
    assert {:ok, %{rows: [%{task_id: id}]}} = catalog(store, {:list, s, %{}})

    registry = :"code_shown_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, s.home, s.owner}, :desktop)
    live = start_supervised!({Agent, fn -> {:ok, []} end})
    clock = :atomics.new(1, [])
    test = self()

    shown =
      start_supervised!({
        Shown,
        # No timer runs: a look and a tick come when the test sends them.
        name: nil,
        harness: "claude",
        store: store,
        registry: registry,
        task_supervisor: start_supervised!(Task.Supervisor),
        holds: fn "claude", _opts ->
          send(test, {:listed, self()})
          said(live)
        end,
        now: fn -> :atomics.get(clock, 1) end,
        send_after: fn _to, _message, _ms -> make_ref() end,
        every_ms: @lease_ms * 2
      })

    %{
      store: store,
      source: s,
      id: id,
      live: live,
      clock: clock,
      shown: shown,
      row: row,
      registry: registry,
      processes: processes
    }
  end

  defp catalog(store, op), do: MachineStore.operation({:catalog, op}, server: store)

  defp base(ctx), do: ctx.row
  defp row_cwd(ctx), do: ctx.row.cwd

  # Another app's process has the session, `status` in Claude Code's word.
  defp lists(ctx, status) do
    entry = %{"sessionId" => "native_1", "status" => status, "pid" => 99}
    answers(ctx, {:ok, [entry]})
  end

  defp answers(ctx, list), do: Agent.update(ctx.live, fn _ -> list end)

  # Who has a session by that list, as Claude Code's harness tells it.
  defp said(live) do
    with {:ok, entries} <- Agent.get(live, & &1), do: {:ok, ClaudeHost.holds(entries)}
  end

  # Claude Code writes the file of process `pid`, and removes it as it ends.
  defp writes(ctx, pid, status, session \\ "native_1") do
    fields = %{pid: pid, sessionId: session, status: status}
    File.write!(Path.join(ctx.processes, "#{pid}.json"), Jason.encode!(fields))
    changed(ctx)
  end

  defp ends(ctx, pid) do
    SafeRm.rm!(Path.join(ctx.processes, "#{pid}.json"))
    changed(ctx)
  end

  # What the index hands on of a change in that directory.
  defp changed(ctx),
    do: Shown.changed(ctx.shown, Map.put(ctx.source, :live_dir, ctx.processes))

  # How long until the directory is looked at, nil while nothing asks for it.
  defp wait(ctx) do
    case :sys.get_state(ctx.shown) do
      %{look: nil} -> nil
      %{look: {_token, _timer, due}} -> due - :atomics.get(ctx.clock, 1)
    end
  end

  # That look, once its time has come.
  defp look(ctx) do
    %{look: {token, _timer, due}} = :sys.get_state(ctx.shown)
    :atomics.put(ctx.clock, 1, due)
    send(ctx.shown, {:look, token})
    :sys.get_state(ctx.shown)
  end

  defp hold(ctx) do
    assert {:ok, %{rows: [row]}} = catalog(ctx.store, {:list, ctx.source, %{}})
    {row.holder, row.activity}
  end

  # The read runs in its own process: once it is gone, its write is done.
  defp read(ctx) do
    assert_receive {:listed, reader}
    ref = Process.monitor(reader)
    assert_receive {:DOWN, ^ref, :process, ^reader, _}
    :sys.get_state(ctx.shown)
  end

  defp tick(ctx) do
    %{tick: {token, _}} = :sys.get_state(ctx.shown)
    send(ctx.shown, {:tick, token})
  end

  test "an open Claude session follows the live list at once and while it stays open", ctx do
    executor = ctx.source.executor_id
    assert hold(ctx) == {"external", "open_elsewhere"}
    :ok = Shown.open(ctx.shown, ctx.source, ctx.id)
    read(ctx)
    assert_received {:coding_index, ^executor}
    assert hold(ctx) == {"idle", "idle"}

    lists(ctx, "busy")
    tick(ctx)
    read(ctx)
    assert_received {:coding_index, ^executor}
    assert hold(ctx) == {"external", "open_elsewhere"}

    tick(ctx)
    read(ctx)
    refute_received {:coding_index, _}

    # The other app's process goes back to its prompt: still held, not working.
    lists(ctx, "idle")
    tick(ctx)
    read(ctx)
    assert_received {:coding_index, ^executor}
    assert hold(ctx) == {"external", "idle"}
  end

  test "another app's write to an open session is settled by the next read, never left unverified",
       ctx do
    assert {:ok, :approved} = catalog(ctx.store, {:grant, ctx.source, "folder", 1})
    :ok = Shown.open(ctx.shown, ctx.source, ctx.id)
    read(ctx)
    assert hold(ctx) == {"idle", "idle"}

    assert {:ok, %{rows: [row]}} = catalog(ctx.store, {:list, ctx.source, %{}})
    seen = %{native_id: "native_1", updated_at: 2, source: "cli", cwd: row_cwd(ctx), holder: nil}
    assert {:ok, 1} = catalog(ctx.store, {:delta, ctx.source, [Map.merge(base(ctx), seen)]})

    assert {:ok, %{rows: [%{holder: "unknown", restriction: "verification_required"}]}} =
             catalog(ctx.store, {:list, ctx.source, %{}})

    tick(ctx)
    read(ctx)

    assert {:ok, %{rows: [%{holder: "idle", restriction: nil} = settled]}} =
             catalog(ctx.store, {:list, ctx.source, %{}})

    assert "turn" in settled.allowed_actions
    assert row.revision < settled.revision
  end

  # It is the other app's from then on, at its prompt as much as at work.
  test "a session Fermix keeps loaded unloads once another process has it too, never for its own",
       ctx do
    profile = {ctx.source.home, ctx.source.owner, "claude"}
    {:ok, _} = Registry.register(ctx.registry, :retained, {profile, {"native_1", 42}})
    own = %{"sessionId" => "native_1", "status" => "idle", "pid" => 42}
    answers(ctx, {:ok, [own, Map.put(%{own | "pid" => 43}, :own, true)]})
    :ok = Shown.open(ctx.shown, ctx.source, ctx.id)
    read(ctx)
    refute_received :release

    for status <- ~w(idle busy) do
      answers(ctx, {:ok, [own, %{own | "pid" => 99, "status" => status}]})
      tick(ctx)
      read(ctx)
      assert_received :release
    end
  end

  describe "with nobody having the session open" do
    setup ctx do
      assert {:ok, :approved} = catalog(ctx.store, {:grant, ctx.source, "folder", 1})
      :ok
    end

    defp offered(ctx) do
      assert {:ok, %{rows: [row]}} = catalog(ctx.store, {:list, ctx.source, %{}})
      {row.restriction, "turn" in row.allowed_actions}
    end

    test "a terminal that opens a session, and one that closes it, show within seconds", ctx do
      executor = ctx.source.executor_id
      lists(ctx, "idle")
      writes(ctx, 99, "idle")
      assert wait(ctx) in 1..1_000
      look(ctx)
      read(ctx)
      assert_received {:coding_index, ^executor}
      assert offered(ctx) == {"held_elsewhere", false}

      answers(ctx, {:ok, []})
      ends(ctx, 99)
      # So soon after the last read, the next waits out its five seconds.
      look(ctx)
      assert wait(ctx) in 1..5_000
      refute_received {:listed, _}
      look(ctx)
      read(ctx)
      assert_received {:coding_index, ^executor}
      assert offered(ctx) == {nil, true}
      assert wait(ctx) == nil
    end

    # `/clear` and `/resume` leave one session for another in the same process.
    test "a terminal that goes on to another session lets the first go as soon", ctx do
      lists(ctx, "idle")
      writes(ctx, 99, "idle")
      look(ctx)
      read(ctx)
      answers(ctx, {:ok, []})
      writes(ctx, 99, "idle", "native_2")
      look(ctx)
      assert wait(ctx) in 1..5_000
      look(ctx)
      read(ctx)
      assert offered(ctx) == {nil, true}
    end

    # Every turn in every terminal rewrites its process's file.
    test "a burst of changed status files reads the list once, and at most twice a minute", ctx do
      lists(ctx, "busy")
      for n <- 1..50, do: writes(ctx, 99, "busy#{n}")
      look(ctx)
      read(ctx)
      refute_received {:listed, _}
      assert offered(ctx) == {"external_writer", false}
      assert wait(ctx) == nil

      # A change that comes to nothing asks for no read.
      changed(ctx)
      look(ctx)
      assert wait(ctx) == nil

      lists(ctx, "idle")

      for n <- 1..10 do
        writes(ctx, 99, "idle#{n}")
        look(ctx)
      end

      refute_received {:listed, _}
      assert wait(ctx) in 5_001..30_000
      look(ctx)
      read(ctx)
      refute_received {:listed, _}
      assert offered(ctx) == {"held_elsewhere", false}
      assert wait(ctx) == nil
    end

    # The read's own CLI can come and go there while it reads.
    test "a file that is gone again by the end of a read asks for no other", ctx do
      lists(ctx, "idle")
      writes(ctx, 99, "idle")
      look(ctx)
      read(ctx)
      writes(ctx, 7, "busy", "of-its-own")
      ends(ctx, 7)
      look(ctx)
      assert wait(ctx) == nil
      refute_received {:listed, _}
    end

    test "a list that cannot be read is tried a few times more, then at the next sign", ctx do
      answers(ctx, {:error, :agent_list_unavailable})

      log =
        capture_log(fn ->
          writes(ctx, 99, "idle")
          look(ctx)

          for _ <- 1..3 do
            read(ctx)
            assert wait(ctx) in 5_001..30_000
            look(ctx)
          end

          read(ctx)
        end)

      assert log =~ "Code cannot read Claude Code's live sessions"
      assert wait(ctx) == nil
      lists(ctx, "idle")
      changed(ctx)
      look(ctx)
      look(ctx)
      read(ctx)
      assert offered(ctx) == {"held_elsewhere", false}
      assert wait(ctx) == nil
    end
  end

  # A turn or a message about to be refused looks at the list itself first.
  test "a look before a refusal reads the list once and moves the hold", ctx do
    test = self()

    holds = fn "claude", _opts ->
      send(test, {:listed, self()})
      said(ctx.live)
    end

    opts = [store: ctx.store, registry: ctx.registry, holds: holds]
    assert hold(ctx) == {"external", "open_elsewhere"}
    answers(ctx, {:error, :agent_list_unavailable})
    assert {:error, :agent_list_unavailable} = Shown.fresh("claude", [ctx.source], opts)
    assert_received {:listed, ^test}
    assert hold(ctx) == {"external", "open_elsewhere"}
    answers(ctx, {:ok, []})
    assert :ok = Shown.fresh("claude", [ctx.source], opts)
    assert_received {:listed, ^test}
    refute_received {:listed, _}
    assert_received {:coding_index, _}
    assert hold(ctx) == {"idle", "idle"}
  end

  test "one app's Close leaves another app's reads of the same session running", ctx do
    phone = %{ctx.source | actor: "phone"}
    :ok = Shown.open(ctx.shown, ctx.source, ctx.id)
    read(ctx)
    :ok = Shown.open(ctx.shown, phone, ctx.id)
    read(ctx)
    :ok = Shown.close(ctx.shown, ctx.source, ctx.id)

    lists(ctx, "busy")
    tick(ctx)
    read(ctx)
    assert hold(ctx) == {"external", "open_elsewhere"}

    :ok = Shown.close(ctx.shown, phone, ctx.id)
    assert %{leases: leases} = :sys.get_state(ctx.shown)
    assert leases == %{}
  end

  test "Close, or a lease no read renews, ends the reads", ctx do
    :ok = Shown.open(ctx.shown, ctx.source, ctx.id)
    read(ctx)
    :ok = Shown.close(ctx.shown, ctx.source, ctx.id)
    tick(ctx)
    :sys.get_state(ctx.shown)
    refute_received {:listed, _}

    :ok = Shown.open(ctx.shown, ctx.source, ctx.id)
    read(ctx)
    :atomics.put(ctx.clock, 1, @lease_ms - 1)
    :ok = Shown.renew(ctx.shown, ctx.source, ctx.id)
    :sys.get_state(ctx.shown)
    :atomics.put(ctx.clock, 1, @lease_ms + 1)
    tick(ctx)
    read(ctx)

    :atomics.put(ctx.clock, 1, @lease_ms * 2)
    tick(ctx)
    assert %{leases: leases, read: nil} = :sys.get_state(ctx.shown)
    assert leases == %{}
    refute_received {:listed, _}
  end
end
