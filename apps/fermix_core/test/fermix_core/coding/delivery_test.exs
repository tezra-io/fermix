defmodule FermixCore.Coding.DeliveryTest do
  @moduledoc """
  What the delivery does when this computer's store has nothing to say of its
  messages. What it does with one that waits is `SessionExchangeTest`'s.
  """
  # async: false: these read the whole log for what must be in it once, or never.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.Delivery
  alias FermixCore.Coding.Protocol

  setup do
    registry = :"code_delivery_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    tasks = start_supervised!(Task.Supervisor)
    :ok = Logger.put_module_level(Delivery, :info)
    on_exit(fn -> Logger.delete_module_level(Delivery) end)
    %{opts: [name: nil, registry: registry, task_supervisor: tasks, every_ms: 60_000_000]}
  end

  # A store that answers every call with what `answer` holds.
  defp store(answer) do
    start_supervised!({Task, fn -> answers(answer) end})
  end

  defp answers(answer) do
    receive do
      {:"$gen_call", from, _op} -> GenServer.reply(from, Agent.get(answer, & &1))
    end

    answers(answer)
  end

  defp delivery(ctx, answer) do
    answer = start_supervised!({Agent, fn -> answer end})
    server = start_supervised!({Delivery, [store: store(answer)] ++ ctx.opts})
    1 = :erlang.trace(server, true, [:receive])
    %{server: server, answer: answer}
  end

  # The delivery looks once more and has taken in what the store said.
  defp looks(%{server: server, answer: answer}) do
    said = Agent.get(answer, & &1)
    send(server, :look)
    assert_receive {:trace, ^server, :receive, {ref, ^said}} when is_reference(ref)
    :sys.get_state(server)
  end

  # No coding agent, or none ever used here: no file holds a message.
  test "a computer without Code has none that waits, and says nothing of it", ctx do
    log =
      capture_log(fn ->
        delivery = delivery(ctx, {:error, :no_coding_agent})
        for _look <- 1..3, do: assert(%{timer: nil} = looks(delivery))
      end)

    refute log =~ "Coding messages"
  end

  test "a store that cannot be read is told of as that starts and as it ends", ctx do
    log =
      capture_log(fn ->
        delivery = delivery(ctx, {:error, {:store_unavailable, :invented}})

        for _look <- 1..3 do
          %{timer: timer} = looks(delivery)
          assert is_reference(timer)
        end

        Agent.update(delivery.answer, fn _ -> {:ok, []} end)
        for _look <- 1..2, do: looks(delivery)
      end)

    assert [_, _] = String.split(log, "could not be looked at")
    assert log =~ ":invented"
    assert [_, _] = String.split(log, "are looked at again")
  end

  # A store where the oldest message for one session is an answer, and that
  # session's folder is approved no more. Nothing waits as the delivery starts,
  # and the test is told of each try after that. `behind` is what goes back from
  # behind that answer as it is first held.
  defp refusing(test, due, behind) do
    receive do
      {:"$gen_call", from, {:sql, :operation, [{:message, op}]}} ->
        GenServer.reply(from, {:ok, refusing(op, test, due, behind)})
        refusing(test, ["session"], if(match?({:hold, _, _, _}, op), do: [], else: behind))
    end
  end

  defp refusing(:due, _test, due, _behind), do: due
  defp refusing({:hold, _id, "access_required", _why}, _test, _due, behind), do: behind

  defp refusing({:next, "session"}, test, _due, _behind) do
    send(test, :tried)

    %{
      message_id: "message",
      kind: "answer",
      expired: false,
      archived: false,
      home: "home",
      owner: "main",
      binding: %{"executor_id" => "computer"},
      standing: {:refused, :access_required}
    }
  end

  # Each try can start a CLI to ask for its sign-in, and such an answer can wait
  # for weeks: it is tried as something happens, and by the timer now and then.
  test "an answer only the person can let through is tried less often than others", ctx do
    test = self()
    store = start_supervised!({Task, fn -> refusing(test, [], []) end})
    server = start_supervised!({Delivery, [store: store] ++ ctx.opts})
    1 = :erlang.trace(server, true, [:receive])

    held = fn ->
      assert_receive :tried
      assert_receive {:trace, ^server, :receive, {_job, :held}}
      :sys.get_state(server)
    end

    tick = fn ->
      %{timer: token} = :sys.get_state(server)
      send(server, {:tick, token})
      assert_receive {:trace, ^server, :receive, {_look, {:ok, ["session"]}}}
      :sys.get_state(server)
    end

    send(server, :look)
    held.()
    assert_receive {:trace, ^server, :receive, {_look, {:ok, ["session"]}}}
    for _tick <- 1..19, do: assert(%{jobs: none} = tick.()) && assert(none == %{})
    tick.()
    held.()
    assert %{jobs: none} = tick.()
    assert none == %{}
    refute_received :tried
    send(server, :look)
    held.()
  end

  # The folder is one of those that the session works in beside its own: that is as lasting,
  # and the store keeps the word alone.
  test "an answer that a further folder of its session stands against is held the same way",
       ctx do
    test = self()
    {:refused, reason} = standing = {:refused, {:extra_folder, :folder_unavailable, "shelves"}}
    said = Protocol.error(nil, reason).message

    store =
      start_supervised!(
        {Task,
         fn ->
           for op <- [:due, :next, :hold] do
             assert_receive {:"$gen_call", from, {:sql, :operation, [{:message, asked}]}}
             GenServer.reply(from, {:ok, holding(op, asked, standing)})
             if op == :hold, do: send(test, {:held, asked})
           end
         end}
      )

    start_supervised!({Delivery, [store: store] ++ ctx.opts})
    assert_receive {:held, {:hold, "message", "folder_unavailable", ^said}}
  end

  defp holding(:due, :due, _standing), do: ["session"]
  defp holding(:hold, {:hold, _, _, _}, _standing), do: []

  defp holding(:next, {:next, "session"}, standing),
    do: %{refusing({:next, "session"}, self(), [], []) | standing: standing}

  # Each of those went back to a sender, who is told now and not half a minute
  # later. The answer itself is not tried again for that.
  test "what goes back from behind such an answer has the delivery look at once", ctx do
    test = self()

    back = %{
      message_id: "behind",
      from_task: "sender",
      to_task: "session",
      kind: "message",
      depth: 1,
      state: "returned",
      waited_ms: 5
    }

    store = start_supervised!({Task, fn -> refusing(test, [], [back]) end})
    {:ok, _} = Registry.register(ctx.opts[:registry], {:index, "home", "main"}, nil)
    server = start_supervised!({Delivery, [store: store] ++ ctx.opts})
    1 = :erlang.trace(server, true, [:receive])
    send(server, :look)
    assert_receive :tried
    assert_receive {:coding_index, "computer"}

    for _look <- 1..2,
        do: assert_receive({:trace, ^server, :receive, {_ref, {:ok, ["session"]}}})

    assert %{jobs: none, held: %{"session" => _}} = :sys.get_state(server)
    assert none == %{}
    refute_received :tried
  end
end
