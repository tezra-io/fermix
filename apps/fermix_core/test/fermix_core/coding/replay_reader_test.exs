defmodule FermixCore.Coding.ReplayReaderTest do
  @moduledoc """
  The copy of a session that is kept while an app reads it
  (`FermixCore.Coding.Executor.ReplayReader`): when one is made, who waits for it, and when it
  goes. Each copy here is made once the test says what it is.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.ReplayReader
  alias FermixCore.Coding.Executor.Supervisor, as: CodingSupervisor

  @session %{agent: "chalk", native_id: "wall", cwd: "/wall"}

  setup do
    active = :"readers_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: active})
    replays = start_supervised!({DynamicSupervisor, strategy: :one_for_one, max_children: 2})
    %{opts: [active: active, replays: replays], replays: replays}
  end

  test "whoever asks for the newest while a copy is made has the next one, all of them", ctx do
    first = asks(ctx, :newest)
    made = making()
    [{_, reader, _, _}] = DynamicSupervisor.which_children(ctx.replays)
    others = for _ <- 1..2, do: :gen_server.send_request(reader, {:newest, answered(self())})
    :sys.get_state(reader)

    say(made, {:ok, copy(2)})
    assert Task.await(first) == {:ok, reader}
    next = making()
    # Those who asked while the first was made have yet to be answered.
    for other <- others, do: assert(:gen_server.wait_response(other, 0) == :timeout)
    say(next, {:ok, copy(3)})
    for other <- others, do: assert({:reply, :ok} = :gen_server.wait_response(other, 10_000))
    refute_received {:making, _}
    assert {:ok, [%{place: 3}], 2} = ReplayReader.back(reader, nil, 1)
  end

  test "a place in it is read from the copy there is, whatever a program does meanwhile", ctx do
    reader = made(ctx, copy(3))
    hangs = asks(ctx, :newest)
    made = making()

    assert ReplayReader.kept(@session, fn -> flunk("made another") end, ctx.opts) ==
             {:ok, reader}

    assert {:ok, [%{place: 2}, %{place: 1}], nil} = ReplayReader.back(reader, 2, 5)
    assert ReplayReader.back(reader, 9, 1) == {:error, :stale_page}
    say(made, {:ok, copy(1)})
    assert Task.await(hangs) == {:ok, reader}
    assert ReplayReader.back(reader, 2, 1) == {:error, :stale_page}
  end

  test "a copy that failed leaves the one before it, and the reader without one ends", ctx do
    first = asks(ctx, :newest)
    made = making()
    [{_, reader, _, _}] = DynamicSupervisor.which_children(ctx.replays)
    ended = Process.monitor(reader)
    say(made, {:error, :signed_out})
    assert Task.await(first) == {:error, :signed_out}
    assert_receive {:DOWN, ^ended, :process, _, :normal}

    reader = made(ctx, copy(2))

    log =
      capture_log(fn ->
        again = asks(ctx, :newest)
        Process.exit(making(), :kill)
        assert Task.await(again) == {:error, :history_unavailable}
      end)

    assert log =~ "The copy of a session ended without an answer: :killed"
    assert {:ok, [%{place: 2}], 1} = ReplayReader.back(reader, nil, 1)
  end

  test "it goes once nobody has read it for a while, and a place makes it again", ctx do
    reader = made(ctx, copy(2))
    earlier = idle(reader)
    assert {:ok, _entries, _next} = ReplayReader.back(reader, nil, 1)
    # A read puts its end off, so the end that was due before it means nothing.
    send(reader, {:idle, earlier})
    assert {:ok, _entries, _next} = ReplayReader.back(reader, nil, 1)

    ended = Process.monitor(reader)
    send(reader, {:idle, idle(reader)})
    assert_receive {:DOWN, ^ended, :process, _, :normal}
    assert ReplayReader.back(reader, 1, 1) == {:error, :stale_page}

    again = asks(ctx, :kept)
    say(making(), {:ok, copy(2)})
    assert {:ok, other} = Task.await(again)
    assert other != reader
    assert {:ok, [%{place: 1}], nil} = ReplayReader.back(other, 1, 1)
  end

  test "it stays while a copy is made, however long that takes", ctx do
    reader = made(ctx, copy(1))
    slow = asks(ctx, :newest)
    made = making()
    send(reader, {:idle, idle(reader)})
    say(made, {:ok, copy(2)})
    assert Task.await(slow) == {:ok, reader}
  end

  test "one that ends as it is asked is asked for nothing more: the next one is", ctx do
    reader = made(ctx, copy(1))
    :ok = :sys.suspend(reader)
    test = self()

    asked =
      Task.async(fn ->
        assert_receive :go
        ReplayReader.kept(@session, answered(test), ctx.opts)
      end)

    :erlang.trace(asked.pid, true, [:send])
    send(asked.pid, :go)
    assert_receive {:trace, _, :send, {:"$gen_call", _from, {:kept, _copy}}, ^reader}
    :ok = :sys.terminate(reader, :normal)
    say(making(), {:ok, copy(2)})
    assert {:ok, next} = Task.await(asked)
    assert next != reader
    assert {:ok, [%{place: 2}], 1} = ReplayReader.back(next, nil, 1)
  end

  test "the execution runtime is where they run", ctx do
    {:ok, {_flags, children}} = CodingSupervisor.init([])
    start_supervised!(Enum.find(children, &(&1.id == FermixCore.Coding.Replays)))
    reader = made(%{ctx | opts: [active: ctx.opts[:active]]}, copy(1))
    assert [{_, ^reader, _, _}] = DynamicSupervisor.which_children(FermixCore.Coding.Replays)
  end

  test "there are only so many at once, and none where nothing runs them", ctx do
    for n <- 1..2, do: made(ctx, copy(1), %{@session | native_id: "wall-#{n}"})
    none = fn -> flunk("made a copy") end
    assert ReplayReader.newest(@session, none, ctx.opts) == {:error, :executor_busy}

    {:ok, gone} = DynamicSupervisor.start_link(strategy: :one_for_one)
    :ok = DynamicSupervisor.stop(gone)

    for opts <- [[active: ctx.opts[:active], replays: gone], [active: :none, replays: spare()]],
        do: assert(ReplayReader.newest(@session, none, opts) == {:error, :executor_unavailable})
  end

  test "an empty session has a copy with nothing in it", ctx do
    assert ReplayReader.back(made(ctx, []), nil, 5) == {:ok, [], nil}
  end

  # --- the copies --------------------------------------------------------------

  defp copy(count), do: for(n <- count..1//-1, do: %{place: n})

  # Asks in a process of its own, for a copy that this test answers with `say/2`.
  defp asks(ctx, which, session \\ @session) do
    copy = answered(self())
    Task.async(fn -> apply(ReplayReader, which, [session, copy, ctx.opts]) end)
  end

  defp answered(test) do
    fn ->
      send(test, {:making, self()})

      receive do
        {:said, result} -> result
      end
    end
  end

  defp making do
    assert_receive {:making, pid}
    pid
  end

  defp say(making, result), do: send(making, {:said, result})

  defp made(ctx, copy, session \\ @session) do
    asked = asks(ctx, :newest, session)
    say(making(), {:ok, copy})
    assert {:ok, reader} = Task.await(asked)
    reader
  end

  defp idle(reader), do: reader |> :sys.get_state() |> Map.fetch!(:idle) |> elem(1)

  defp spare,
    do: start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :spare)
end
