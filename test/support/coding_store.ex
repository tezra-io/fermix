defmodule FermixTestSupport.CodingStore do
  @moduledoc "An independent machine ledger for a test's named home Repo."

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.SafeRm

  @doc "Store options pass through, such as a test's own `:group_check`."
  @spec start!(keyword()) :: pid()
  def start!(opts \\ []) when is_list(opts) do
    home = SafeRm.make_tmp_dir!("test-coding-executor")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    child = {MachineStore, [name: nil, path: MachineStore.path(home), open?: true] ++ opts}
    start_supervised!(Supervisor.child_spec(child, id: make_ref()))
  end
end
