defmodule FermixCoding.SessionTest do
  use ExUnit.Case, async: true

  alias FermixCoding.Session

  defp stopped do
    {:ok, initial, _} = Session.init({self(), "stream", %{}})

    Map.merge(initial, %{
      pgid: 999_999_999,
      port: nil,
      stopping: "subscriber_stalled",
      bytes: 2_100_000,
      signal: fn _, _ -> {:error, :eperm} end
    })
  end

  test "a denied final signal needs proof of disappearance before reporting the actual stop reason" do
    assert {:noreply, state} = Session.handle_info(:kill, stopped())
    refute_received {:out, _, _}
    assert {:stop, :normal, done} = Session.handle_info({:confirm_exit, state.check}, state)
    assert done.pgid == nil

    assert_receive {:out, "stream",
                    %{"type" => "exit", "error" => "subscriber_stalled", "bytes" => 2_100_000}}
  end

  test "an unconfirmed group remains fenced and never produces a successful exit" do
    state = Map.put(stopped(), :probe, fn _ -> {:error, :eperm} end)
    assert {:noreply, state} = Session.handle_info(:kill, state)
    assert {:noreply, state} = Session.handle_info({:confirm_exit, state.check}, state)
    assert {:noreply, state} = Session.handle_info({:confirm_exit, state.check}, state)
    assert {:stop, _, _} = Session.handle_info({:confirm_exit, state.check}, state)
    assert_receive {:out, "stream", %{"type" => "exit", "error" => "cleanup_unconfirmed"}}
    refute_received {:out, _, _}
  end
end
