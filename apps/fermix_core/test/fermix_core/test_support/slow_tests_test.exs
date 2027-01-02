defmodule FermixTestSupport.SlowTestsTest do
  @moduledoc """
  `FermixTestSupport.SlowTests` names a run's long tests, as the event manager of ExUnit tells it
  of them, and the scripts that read a run's output take none of its lines for their own.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias FermixTestSupport.SlowTests

  @counts %{run: 1, async: 1, load: 1}

  defp ended(name, us), do: {:test_finished, %ExUnit.Test{module: Fruit, name: name, time: us}}

  defp said(events) do
    capture_io(fn ->
      {:ok, state} = SlowTests.init([])

      Enum.reduce(events, state, fn event, state ->
        {:noreply, state} = SlowTests.handle_cast(event, state)
        state
      end)
    end)
  end

  test "names the tests of ten seconds or more, the slowest first" do
    events = [
      {:suite_started, []},
      ended(:"test pears", 9_999_999),
      ended(:"test plums", 10_000_000),
      ended(:"test quinces", 41_260_000),
      {:suite_finished, @counts}
    ]

    assert said(events) == """

           Tests of ten seconds or more (2):
             41.3 s  Fruit test quinces
             10.0 s  Fruit test plums

           """
  end

  test "says nothing of a run that has none" do
    assert said([ended(:"test pears", 4_000), {:suite_finished, @counts}]) == ""
  end

  test "hears of this run" do
    assert SlowTests in ExUnit.configuration()[:formatters]
  end
end
