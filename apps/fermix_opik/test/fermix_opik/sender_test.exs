defmodule FermixOpik.SenderTest do
  # async: false — the dropped trace's warning is read from the global log.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixOpik.Sender

  defmodule RaisingClient do
    @moduledoc false
    def send_trace(_config, _closed), do: raise(ArgumentError, "cannot encode this trace")
  end

  test "a delivery that raises drops the trace with a line naming the destination's client" do
    sender =
      start_supervised!({Sender, name: :sender_test_raising, client: RaisingClient, config: %{}})

    log =
      capture_log(fn ->
        Sender.deliver(sender, %{trace: %{}, spans: []})
        # A synchronous call orders the assertions after the cast above.
        _state = :sys.get_state(sender)
      end)

    assert log =~ "FermixOpik.SenderTest.RaisingClient"
    assert log =~ "cannot encode this trace"
    assert Process.alive?(sender)
  end
end
