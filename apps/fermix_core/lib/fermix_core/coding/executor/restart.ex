defmodule FermixCore.Coding.Executor.Restart do
  @moduledoc """
  How many coding writers on this computer an engine restart would stop,
  read through `Harness.MachineStore`. The snapshot and the drain are
  `Coding.Store.Restart`, run inside the store.
  """
  alias FermixCore.Harness.MachineStore

  @spec active() :: non_neg_integer() | :unknown
  def active do
    case MachineStore.operation(:restart_snapshot) do
      {:ok, %{count: count}} -> count
      {:error, :no_coding_agent} -> 0
      {:error, {:store_unavailable, :not_running}} -> 0
      {:error, _reason} -> :unknown
    end
  end
end
