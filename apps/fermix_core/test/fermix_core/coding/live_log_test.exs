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

  test "a turn a driver refused logs which check failed, and that stays out of its outcome" do
    ref = make_ref()

    state = %{
      stream: %{host: start_supervised!({Worker, nil}), ref: ref},
      r: %{turn_id: "turn-7"},
      buffer: "",
      stopping: false,
      outcome: nil,
      reason: nil,
      said: nil,
      reported: false
    }

    refusal = %{"type" => "error", "code" => "incompatible", "detail" => "init in stage opening"}
    line = Jason.encode!(refusal) <> "\n"

    {result, log} = with_log(fn -> Live.handle_info({:command_host_data, ref, line}, state) end)

    assert {:noreply, %{outcome: "failed", reason: "incompatible", said: nil}} = result
    assert log =~ "Coding turn turn-7 failed incompatible: init in stage opening"
  end
end
