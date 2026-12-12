defmodule FermixChannels.Bench.DurableTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixChannels.Bench.Durable
  alias FermixChannels.Bench.InvalidRun
  alias FermixCore.Bench.Recorder
  alias FermixTestSupport.SafeRm

  setup do
    dir = SafeRm.make_tmp_dir!("bench-durable")
    scratch = Path.join(dir, "scratch")
    File.mkdir!(scratch)
    on_exit(fn -> SafeRm.rm_rf!(dir) end)
    %{scratch: scratch}
  end

  # Red case: the rescue removed the directory and left the database and the
  # history writer running.
  test "a start that fails part way stops what it started and raises its own failure",
       %{scratch: scratch} do
    unique = System.unique_integer([:positive])
    handler = "fermix-bench-durable-#{unique}"
    :ok = :telemetry.attach(handler, [:fermix, :bench_test, :never], &__MODULE__.ignore/4, nil)

    try do
      assert_raise MatchError, ~r/already_exists/, fn ->
        Durable.start!("durable_test", unique, scratch)
      end

      assert GenServer.whereis(:"durable_test_repo_#{unique}") == nil
      assert GenServer.whereis(:"durable_test_writer_#{unique}") == nil
      assert GenServer.whereis(:"durable_test_writer_#{unique}_tasks") == nil
      assert File.ls!(scratch) == []
      # The handler that was there before is someone else's, and stays.
      assert [%{id: ^handler}] = :telemetry.list_handlers([:fermix, :bench_test, :never])
    after
      :telemetry.detach(handler)
    end
  end

  # Red case: the cleanup listed the directory with `File.ls!`, so a cleanup
  # that ran after a failure replaced that failure with its own.
  test "stopping never raises, even with its directory already gone", %{scratch: scratch} do
    durable = Durable.start!("durable_test", System.unique_integer([:positive]), scratch)
    SafeRm.rm_rf!(durable.dir)

    log = capture_log(fn -> assert :ok = Durable.stop(durable) end)

    assert log =~ "benchmark database not removed: #{durable.dir}"
    assert GenServer.whereis(durable.repo) == nil
  end

  describe "the wait for a turn's rows" do
    setup do
      chat_id = "durable_test_#{System.unique_integer([:positive])}"
      %{env: %{name: "durable_test"}, turn: %{chat_id: chat_id, received_us: 1_000}}
    end

    # What the handler forwards, stamped by hand: the wait ends at the later
    # stamp, whichever row's it is.
    test "ends at the later of the two rows' writes", %{env: env, turn: turn} do
      row_taken(turn, true)
      row_taken(turn, true)
      send(self(), {:bench_row_written, turn.chat_id, "assistant", 1, :ok, nil, 1_900})
      send(self(), {:bench_row_written, turn.chat_id, "user", 1, :ok, nil, 1_400})

      assert Durable.await_rows!(env, turn) == 900
    end

    test "waits out a write that fails before its last attempt", %{env: env, turn: turn} do
      turn = %{turn | received_us: System.monotonic_time(:microsecond)}
      row_taken(turn, true)
      row_taken(turn, true)
      write_attempt(turn, "user", 1, :error, :busy)
      write_attempt(turn, "user", 2, :ok, nil)
      write_attempt(turn, "assistant", 1, :ok, nil)

      assert Durable.await_rows!(env, turn) in 0..5_000_000
    end

    test "a row the store took no durable write for makes the run invalid",
         %{env: env, turn: turn} do
      row_taken(turn, true)
      row_taken(turn, false)

      error = assert_raise InvalidRun, fn -> Durable.await_rows!(env, turn) end

      assert %{scenario: "durable_test", reason: :durable_write_dropped} = error
      assert error.detail =~ "the store took no durable write for a row"
    end

    test "a write that fails on every attempt makes the run invalid", %{env: env, turn: turn} do
      row_taken(turn, true)
      row_taken(turn, true)
      write_attempt(turn, "user", 1, :error, :busy)
      write_attempt(turn, "user", 2, :error, :busy)
      write_attempt(turn, "user", 3, :error, :locked)

      error = assert_raise InvalidRun, fn -> Durable.await_rows!(env, turn) end

      assert %{scenario: "durable_test", reason: :durable_write_failed} = error
      assert error.detail =~ "the user row's write 3 failed, the last: :locked"
    end

    test "a write the database is disabled for makes the run invalid", %{env: env, turn: turn} do
      row_taken(turn, true)
      row_taken(turn, true)
      write_attempt(turn, "user", 1, :disabled, :disabled)

      error = assert_raise InvalidRun, fn -> Durable.await_rows!(env, turn) end

      assert %{scenario: "durable_test", reason: :durable_write_dropped} = error
      assert error.detail =~ "the user row's write 1 ended :disabled"
    end
  end

  # The store's report of a row it took and the history writer's of one
  # attempt at writing it, each given to the run's handler as telemetry gives
  # it, from this process, which the handler takes for the run's own.
  defp row_taken(turn, durable?) do
    metadata = %{channel: "bench", chat_id: turn.chat_id, durable?: durable?}
    Durable.handle_event([:fermix, :memory, :message], %{count: 1}, metadata, handler_config())
  end

  defp write_attempt(turn, role, attempt, status, reason) do
    metadata = %{
      channel: "bench",
      chat_id: turn.chat_id,
      role: role,
      kind: "chat_message",
      attempt: attempt,
      status: status,
      reason: reason
    }

    measurements = %{count: 1, duration_us: 5}
    event = [:fermix, :memory, :message_persist]
    Durable.handle_event(event, measurements, metadata, handler_config())
  end

  defp handler_config, do: %{owner: self(), scope: Recorder.scope(self())}

  def ignore(_event, _measurements, _metadata, _config), do: :ok
end
