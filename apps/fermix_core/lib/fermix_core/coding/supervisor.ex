defmodule FermixCore.Coding.Supervisor do
  @moduledoc """
  The execution computer's local runtime. In the daemon tree it precedes
  the home Repo and the main agent. A connected device runs this subtree
  without starting the primary's chat or delivery services.
  """
  use Supervisor, restart: :temporary

  require Logger

  alias FermixCore.Coding.Index
  alias FermixCore.Coding.Login
  alias FermixCore.Coding.Recovery
  alias FermixCore.Coding.WorkerManager
  alias FermixCore.Harness.MachineStore

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) when is_list(opts) do
    with {:ok, pid} <- Supervisor.start_link(__MODULE__, opts, name: __MODULE__) do
      reconcile()
      {:ok, pid}
    end
  end

  defp reconcile do
    with {:ok, _} <- MachineStore.operation({:turn, :recover}),
         {:ok, _} <- Recovery.writers(MachineStore) do
      :ok
    else
      {:error, :no_coding_agent} -> :absent
      {:error, reason} -> Logger.error("Coding recovery could not finish: #{inspect(reason)}")
    end
  end

  @impl true
  def init(_opts) do
    children = [
      MachineStore,
      WorkerManager,
      Login,
      {Registry, keys: :unique, name: FermixCore.Coding.Active},
      {Registry, keys: :duplicate, name: FermixCore.Coding.Registry},
      Index,
      {DynamicSupervisor, strategy: :one_for_one, name: FermixCore.Coding.Sessions}
    ]

    Supervisor.init(children, strategy: :one_for_one, max_restarts: 3, max_seconds: 60)
  end
end
