defmodule FermixCore.Coding.ListenerTest do
  @moduledoc """
  The process that hears for a linked home between its watches: which watch it
  answers, and when it ends. What it tells is `SyncTest`'s.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Listener
  alias FermixTestSupport.CodingDriver

  setup do
    registry = :"listener_streams_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    opts = [registry: registry] ++ CodingDriver.listening()
    %{lab: %{home: "home", owner: "main", executor_id: "lab", opts: opts}}
  end

  defp said(scope, task),
    do: :ok = Activity.announce(scope, {:coding_activity, "lab", task, "running"})

  # A watch that waits, asked by the test's own process, so that what the test
  # says next comes after it.
  defp ask(pid, again? \\ false),
    do: :gen_server.send_request(pid, {:take, [], again?, 60_000})

  defp answer(request) do
    assert {:reply, answer} = :gen_server.receive_response(request, 10_000)
    answer
  end

  test "each home has one, and hears only what is of this computer and for it", ctx do
    assert {:ok, pid} = Listener.open(ctx.lab)
    assert {:ok, ^pid} = Listener.open(ctx.lab)
    assert {:ok, other} = Listener.open(%{ctx.lab | home: "another"})
    assert other != pid

    said(ctx.lab, "t1")
    :ok = Activity.announce(ctx.lab, {:coding_index, "elsewhere"})
    assert {:ok, [%{task: "t1"}]} = Listener.take(pid, [], false, 0)
    assert {:ok, []} = Listener.take(other, [], false, 0)
  end

  test "a watch that waits is answered by the first word, or with nothing at its end", ctx do
    {:ok, pid} = Listener.open(ctx.lab)
    watch = ask(pid)
    said(ctx.lab, "t1")
    assert {:ok, [%{task: "t1"}]} = answer(watch)

    watch = ask(pid)
    send(pid, {:timeout, :sys.get_state(pid).watch.timer, :answer})
    assert {:ok, []} = answer(watch)
  end

  test "what is said together goes in one answer", ctx do
    {:ok, pid} = Listener.open(ctx.lab)
    watch = ask(pid)
    :ok = :sys.suspend(pid)
    for task <- ~w(t1 t2), do: said(ctx.lab, task)
    :ok = :sys.resume(pid)
    assert {:ok, [%{task: "t1"}, %{task: "t2"}]} = answer(watch)
  end

  # The link of the first was lost, and the home asks again before it ends.
  # What the home had taken in before that is not told to it again.
  test "a newer watch takes the place of one that still waits", ctx do
    {:ok, pid} = Listener.open(ctx.lab)
    said(ctx.lab, "t1")
    assert {:ok, [%{task: "t1"}]} = Listener.take(pid, [], false, 0)
    first = ask(pid)
    second = ask(pid, true)
    assert {:error, :newer_watch} = answer(first)
    said(ctx.lab, "t2")
    assert {:ok, [%{task: "t2"}]} = answer(second)
  end

  test "an answer to a watch that is gone is told again to the next", ctx do
    {:ok, pid} = Listener.open(ctx.lab)
    test = self()

    start_supervised!(
      {Task,
       fn ->
         _request = ask(pid)
         send(test, :asked)
         Process.sleep(:infinity)
       end}
    )

    assert_receive :asked, 10_000
    :ok = stop_supervised(Task)
    said(ctx.lab, "t1")
    # The answer is due behind the word it answers, so the second look is after it.
    _ = :sys.get_state(pid)
    assert %{watch: nil} = :sys.get_state(pid)
    said(ctx.lab, "t2")
    assert {:ok, [%{task: "t1"}, %{task: "t2"}]} = Listener.take(pid, [], true, 0)
  end

  test "one that no watch asks for two minutes ends, and the next watch has another", ctx do
    {:ok, pid} = Listener.open(ctx.lab)
    ref = Process.monitor(pid)
    timer = :sys.get_state(pid).idle
    assert Process.read_timer(timer) in 1..120_000

    # A watch starts the two minutes again, so this end is no longer the one.
    assert {:ok, []} = Listener.take(pid, [], false, 0)
    send(pid, {:timeout, timer, :idle})
    send(pid, {:timeout, :sys.get_state(pid).idle, :idle})
    assert_receive {:DOWN, ^ref, :process, _, :normal}

    assert {:error, :listener_ended} = Listener.take(pid, [], false, 0)
    assert {:ok, next} = Listener.open(ctx.lab)
    assert {:ok, []} = Listener.take(next, [], true, 0)
  end

  test "one that would hold without end for a home that is away lets it all go", ctx do
    {:ok, pid} = Listener.open(ctx.lab)
    ref = Process.monitor(pid)

    log =
      capture_log(fn ->
        for n <- 1..513, do: said(ctx.lab, "t#{n}")
        assert_receive {:DOWN, ^ref, :process, _, :normal}
      end)

    assert log =~ "Code held too much for a linked home"
  end
end
