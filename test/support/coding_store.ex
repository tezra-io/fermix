defmodule FermixTestSupport.CodingStore do
  @moduledoc "An independent machine ledger for a test's named home Repo."

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.SafeRm

  @spec start!() :: pid()
  def start! do
    home = SafeRm.make_tmp_dir!("test-coding-executor")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    child = {MachineStore, name: nil, path: MachineStore.path(home), open?: true}
    start_supervised!(Supervisor.child_spec(child, id: make_ref()))
  end
end
