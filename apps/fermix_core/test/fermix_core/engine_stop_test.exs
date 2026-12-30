defmodule FermixCore.EngineStopTest do
  @moduledoc """
  The engine's orderly stop and the coding sessions it ends, with a stand-in
  for each session: `Coding.NativeTurnTest` stops a real one. The phone
  call's half is `PhoneCalls.DrainTest`.
  """
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  alias FermixCore.EngineStop
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodingSession
  alias FermixTestSupport.CodingStore

  setup do
    registry = :"engine_stop_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    store = CodingStore.start!()
    opts = [registry: registry, store: store, end_call: fn -> :idle end]
    %{registry: registry, store: store, opts: opts}
  end

  defp session(ctx), do: CodingSession.start!(ctx.registry, ends: :told)

  defp reserve(ctx, id) do
    claim = %{
      holder: id,
      source: :code,
      roots: ["/test/#{id}"],
      generation: id,
      actor: "owner",
      home: "home",
      request_id: "r" <> id,
      digest: "id" <> id,
      action: "preset",
      expected_rev: 0,
      limit: 8
    }

    MachineStore.operation({:reserve, claim}, server: ctx.store)
  end

  test "it returns once every coding session has ended, and nothing new starts", ctx do
    {one, two} = {session(ctx), session(ctx)}
    stop = Task.async(fn -> EngineStop.prepare(ctx.opts) end)
    assert_receive {:coding_stop, ^one, _}, 10_000
    assert_receive {:coding_stop, ^two, _}, 10_000

    # Refused before the first session was asked, and for good.
    assert {:error, :restart_pending} = reserve(ctx, "late")
    CodingSession.finish(one)
    CodingSession.finish(two)
    assert :ok = Task.await(stop, 10_000)
    refute Process.alive?(one) or Process.alive?(two)
    assert :ok = EngineStop.prepare(ctx.opts)
    assert {:error, :restart_pending} = reserve(ctx, "later")
  end

  # The bound would otherwise be the call's and the sessions' together.
  test "the phone call ends beside the coding sessions, not before them", ctx do
    session = session(ctx)
    test = self()

    end_call = fn ->
      send(test, {:call_ending, self()})

      receive do
        :call_ended -> :drained
      after
        10_000 -> flunk("the call was never let go")
      end
    end

    stop = Task.async(fn -> EngineStop.prepare([end_call: end_call] ++ ctx.opts) end)
    assert_receive {:call_ending, stopper}, 10_000
    assert_receive {:coding_stop, ^session, _}, 10_000
    CodingSession.finish(session)
    send(stopper, :call_ended)
    assert :ok = Task.await(stop, 10_000)
  end

  test "a session that does not end in time is left to the next start, and the log says so",
       ctx do
    {quick, stuck} = {session(ctx), session(ctx)}
    ended = Process.monitor(quick)

    # The bound is reached only once the one session that ends has ended.
    end_call = fn ->
      CodingSession.finish(quick)
      assert_receive {:DOWN, ^ended, :process, ^quick, :normal}, 10_000
      :idle
    end

    log =
      capture_log(fn ->
        stop = fn -> EngineStop.prepare([end_call: end_call, wait_ms: 0] ++ ctx.opts) end
        assert :ok = stop.()
      end)

    assert log =~ "1 of 2 coding sessions had not ended"
    assert Process.alive?(stuck)
    refute_received {_bound, :reached}
  end

  # Each application that stops prepares again, and the engine has one window
  # to stop in. A wait here would outlast the test.
  test "the applications that stop after the first wait for no session again", ctx do
    stuck = session(ctx)
    capture_log(fn -> assert :ok = EngineStop.prepare([wait_ms: 0] ++ ctx.opts) end)
    assert_receive {:coding_stop, ^stuck, _}, 10_000

    # Nor for its store, whose own bound each would wait out.
    :ok = :sys.suspend(ctx.store)
    assert :ok = EngineStop.prepare([wait_ms: :timer.hours(1)] ++ ctx.opts)
    {:messages, waiting} = Process.info(ctx.store, :messages)
    :ok = :sys.resume(ctx.store)
    refute Enum.any?(waiting, &match?({:"$gen_call", _from, _asked}, &1))

    # A call to it settles whatever it was sent.
    _state = :sys.get_state(stuck)
    refute_received {:coding_stop, ^stuck, _}
  end

  test "an engine with no coding tree stops with nothing to end", ctx do
    opts = [registry: :"engine_stop_none_#{System.unique_integer([:positive])}"]
    assert :ok = EngineStop.prepare(opts ++ ctx.opts)
    assert {:ok, _} = reserve(ctx, "untouched")
  end

  test "a restart waiting for the work to finish asks for no second restart", ctx do
    assert {:ok, _} = reserve(ctx, "a")

    assert {:ok, %{revision: rev}} =
             MachineStore.operation(:restart_snapshot, server: ctx.store)

    defer = {:restart, :defer, rev, self()}
    assert {:ok, :deferred} = MachineStore.operation(defer, server: ctx.store)
    assert :ok = EngineStop.prepare(ctx.opts)
    assert {:ok, _} = MachineStore.operation({:finish_preset, "a", "a"}, server: ctx.store)
    refute_received {:coding_drained, _}
    assert {:error, :restart_pending} = reserve(ctx, "b")
  end
end
