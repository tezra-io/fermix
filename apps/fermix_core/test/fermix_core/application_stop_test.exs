defmodule FermixCore.ApplicationStopTest do
  # The core stops last, so its own `prep_stop/1` finds nothing left once the
  # web or the channels application stopped first; with neither running, it is
  # the one that ends the coding turns (`FermixCore.EngineStop`). async:
  # false: the coding registry has one name.
  use ExUnit.Case, async: false

  alias FermixTestSupport.CodingSession

  test "its stop ends the coding turns while its own tree still runs" do
    session = CodingSession.start!(CodingSession.registry!())
    assert %{home_lock: nil} = FermixCore.Application.prep_stop(%{home_lock: nil})
    assert_received {:coding_stop, ^session, trees}
    assert FermixCore.Supervisor in trees
    refute Process.alive?(session)
  end
end
