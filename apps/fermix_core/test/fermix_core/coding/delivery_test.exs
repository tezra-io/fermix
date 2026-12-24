defmodule FermixCore.Coding.DeliveryTest do
  @moduledoc """
  What the delivery does when this computer's store has nothing to say of its
  messages. What it does with one that waits is `SessionExchangeTest`'s.
  """
  # async: false: these read the whole log for what must be in it once, or never.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.Delivery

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
  # and the test is told of each try after that.
  defp refusing(test, due) do
    receive do
      {:"$gen_call", from, {:sql, :operation, [{:message, op}]}} ->
        GenServer.reply(from, {:ok, refusing(op, test, due)})
        refusing(test, ["session"])
    end
  end

  defp refusing(:due, _test, due), do: due
  defp refusing({:refused, _id, "access_required"}, _test, _due), do: :waiting

  defp refusing({:next, "session"}, test, _due) do
    send(test, :tried)
    answer = %{message_id: "message", kind: "answer", expired: false, archived: false}
    Map.put(answer, :standing, {:refused, :access_required})
  end

  # Each try can start a CLI to ask for its sign-in, and such an answer can wait
  # for weeks: it is tried as something happens, and by the timer now and then.
  test "an answer only the person can let through is tried less often than others", ctx do
    test = self()
    store = start_supervised!({Task, fn -> refusing(test, []) end})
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
end
