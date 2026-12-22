defmodule FermixCore.Coding.ShownTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  @lease_ms 600_000

  setup do
    store = CodingStore.start!()
    {:ok, executor} = MachineStore.operation(:executor_id, server: store)
    folder = SafeRm.make_tmp_dir!("code-shown")
    on_exit(fn -> SafeRm.rm_rf!(folder) end)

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
    live = start_supervised!({Agent, fn -> [] end})
    clock = :atomics.new(1, [])
    test = self()

    shown =
      start_supervised!(
        {Shown,
         name: nil,
         store: store,
         registry: registry,
         task_supervisor: start_supervised!(Task.Supervisor),
         list: fn ->
           send(test, {:listed, self()})
           {:ok, Agent.get(live, & &1)}
         end,
         now: fn -> :atomics.get(clock, 1) end,
         every_ms: @lease_ms * 2}
      )

    %{
      store: store,
      source: s,
      id: id,
      live: live,
      clock: clock,
      shown: shown,
      row: row,
      registry: registry
    }
  end

  defp catalog(store, op), do: MachineStore.operation({:catalog, op}, server: store)

  defp base(ctx), do: ctx.row
  defp row_cwd(ctx), do: ctx.row.cwd

  # Another app's process has the session, `status` in Claude Code's word.
  defp lists(ctx, status) do
    entry = %{"sessionId" => "native_1", "status" => status, "pid" => 99}
    Agent.update(ctx.live, fn _ -> [entry] end)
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

  test "a session Fermix keeps loaded unloads once another process works in it", ctx do
    profile = {ctx.source.home, ctx.source.owner, "claude"}
    {:ok, _} = Registry.register(ctx.registry, :retained, {profile, {"native_1", 42}})
    lists(ctx, "idle")
    :ok = Shown.open(ctx.shown, ctx.source, ctx.id)
    read(ctx)
    refute_received :release
    lists(ctx, "busy")
    tick(ctx)
    read(ctx)
    assert_received :release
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
