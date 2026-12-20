defmodule FermixCore.ComputerUse.TaskDeadlineTest do
  use ExUnit.Case, async: true

  alias FermixCore.ComputerUse.PortDriver
  alias FermixCore.ComputerUse.TaskDeadline

  defp at(now), do: fn -> now end

  test "rides a request and comes off it whole" do
    deadline = {12_000, at(0)}
    request = TaskDeadline.put(%{"action" => "elements"}, deadline)

    assert {^deadline, %{"action" => "elements"} = bare} = TaskDeadline.pop(request)
    refute Map.has_key?(bare, TaskDeadline.key())
    assert {nil, ^bare} = TaskDeadline.pop(bare)
  end

  test "a request's budget is what is left when it is read, never less than the floor" do
    least = TaskDeadline.least_ms()

    assert {:ok, %{"action" => "toggle"} = budgeted} =
             TaskDeadline.budgeted(%{"action" => "toggle"}, {12_000, at(4_000)})

    assert budgeted[PortDriver.budget_key()] == 8_000

    assert {:ok, %{} = edge} = TaskDeadline.budgeted(%{}, {least, at(0)})
    assert edge[PortDriver.budget_key()] == least

    assert {:error, {:refused, :task_deadline}} =
             TaskDeadline.budgeted(%{}, {least - 1, at(0)})

    assert {:error, {:refused, :task_deadline}} = TaskDeadline.budgeted(%{}, {12_000, at(20_000)})

    assert {:ok, %{"action" => "elements"}} =
             TaskDeadline.budgeted(%{"action" => "elements"}, nil)
  end

  # compux keeps 250 ms of a request's deadline for its reply (PROTOCOL.md §5.1).
  test "the floor is above the helper's reply margin" do
    assert TaskDeadline.least_ms() > 250
  end

  test "a wait leaves its own reply and the request after it their share" do
    least = TaskDeadline.least_ms()

    assert {:ok, 3_000} = TaskDeadline.wait_ms(3_000, nil)
    assert {:ok, 3_000} = TaskDeadline.wait_ms(3_000, {12_000, at(0)})
    assert {:ok, 1_000} = TaskDeadline.wait_ms(3_000, {1_000 + 2 * least, at(0)})
    assert {:ok, 1} = TaskDeadline.wait_ms(3_000, {1 + 2 * least, at(0)})
    assert {:error, {:refused, :task_deadline}} = TaskDeadline.wait_ms(3_000, {2 * least, at(0)})
  end
end
