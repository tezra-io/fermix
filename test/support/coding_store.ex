defmodule FermixTestSupport.CodingStore do
  @moduledoc "An independent machine ledger for a test's named home Repo."

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1, stop_supervised: 1]

  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.SafeRm

  @doc "Store options pass through, such as a test's own `:group_check`."
  @spec start!(keyword()) :: pid()
  def start!(opts \\ []) when is_list(opts) do
    home = SafeRm.make_tmp_dir!("test-coding-executor")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    start(MachineStore.path(home), opts)
  end

  @doc "The same ledger closed and opened anew, as an engine that starts again opens it."
  @spec restart!(pid(), keyword()) :: pid()
  def restart!(store, opts \\ []) when is_pid(store) and is_list(opts) do
    %{path: path} = :sys.get_state(store)
    {:ok, tests} = ExUnit.fetch_test_supervisor()
    {id, _, _, _} = tests |> Supervisor.which_children() |> List.keyfind(store, 1)
    :ok = stop_supervised(id)
    start(path, opts)
  end

  defp start(path, opts) do
    child = {MachineStore, [name: nil, path: path, open?: true] ++ opts}
    start_supervised!(Supervisor.child_spec(child, id: make_ref()))
  end
end
