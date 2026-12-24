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
end
