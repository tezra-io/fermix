defmodule FermixTestSupport.SlowTests do
  @moduledoc """
  Names the tests of a run that took ten seconds or more, the slowest first, as the run ends.

  A test that runs past its minute on a busy runner was near it in runs before, and nothing said
  so: ExUnit gives each test's time only with `--trace` or `--slowest`, which run the tests one
  at a time. This is a formatter beside ExUnit's own (each app's `test_helper.exs`), and says
  nothing of a run that has no such test.
  """
  use GenServer

  @slow_us 10_000_000
  @named 40

  @impl true
  def init(_opts), do: {:ok, []}

  @impl true
  def handle_cast({:test_finished, %ExUnit.Test{time: us} = test}, slow) when us >= @slow_us,
    do: {:noreply, [{us, test} | slow]}

  def handle_cast({:suite_finished, _times}, [_ | _] = slow) do
    lines = slow |> Enum.sort_by(&elem(&1, 0), :desc) |> Enum.take(@named) |> Enum.map(&line/1)
    IO.puts(["\nTests of ten seconds or more (#{length(slow)}):\n" | lines])
    {:noreply, []}
  end

  def handle_cast(_event, slow), do: {:noreply, slow}

  defp line({us, %ExUnit.Test{module: module, name: name}}),
    do: "  #{Float.round(us / 1_000_000, 1)} s  #{inspect(module)} #{name}\n"
end
