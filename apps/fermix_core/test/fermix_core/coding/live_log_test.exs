defmodule FermixCore.Coding.LiveLogTest do
  # Reads the log, which every test in this VM writes to: it runs alone.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias FermixCore.Coding.Executor.Live

  # A worker that takes the turn's acknowledgement and its stop.
  defmodule Worker do
    @moduledoc false
    use GenServer

    def start_link(nil), do: GenServer.start_link(__MODULE__, nil)

    @impl true
    def init(nil), do: {:ok, nil}

    @impl true
    def handle_call({:cancel, _ref}, _from, state), do: {:reply, :ok, state}

    @impl true
    def handle_cast({:ack, _ref, _n}, state), do: {:noreply, state}
  end

  # A turn whose worker says `event`.
  defp told(event) do
    ref = make_ref()

    state = %{
      stream: %{host: start_supervised!({Worker, nil}, id: ref), ref: ref},
      r: %{turn_id: "turn-7"},
      buffer: "",
      stopping: false,
      outcome: nil,
      reason: nil,
      said: nil,
      reported: false
    }

    line = Jason.encode!(event) <> "\n"
    with_log(fn -> Live.handle_info({:command_host_data, ref, line}, state) end)
  end

  test "a turn a driver refused logs which check failed, and that stays out of its outcome" do
    # Each word a driver ends a refused frame on, with a check it names.
    refusals = [
      {"incompatible", "model a asked, b reported"},
      {"binding_mismatch", "init for another folder in stage opening"},
      {"unexpected_turn", "init in stage running"}
    ]

    for {word, detail} <- refusals do
      {result, log} = told(%{"type" => "error", "code" => word, "detail" => detail})
      assert {:noreply, %{outcome: "failed", reason: ^word, said: nil}} = result
      assert log =~ "Coding turn turn-7 failed #{word}: #{detail}"
    end
  end

  # The names are the owner's own, and their projects'.
  test "a list of commands in no form of a driver's ends the turn, and is not in the log" do
    {result, log} = told(%{"type" => "commands_changed", "listed" => [%{"name" => "prune"}]})
    assert {:noreply, %{outcome: "failed", reason: "invalid_event"}} = result
    refute log =~ "prune"
  end
end
