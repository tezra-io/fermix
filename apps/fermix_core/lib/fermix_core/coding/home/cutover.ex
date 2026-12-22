defmodule FermixCore.Coding.Home.Cutover do
  @moduledoc """
  Moves the execution half of the old ledger once. Each store commits only
  its own records. A lost reply after either commit resumes from durable
  markers rather than guessing from row counts or creating a second owner.
  This is the home's half; the machine's copy of the runs is
  `Coding.Store.Cutover`, run inside `Harness.MachineStore`.
  """

  alias FermixCore.Harness.MachineStore
  alias FermixCore.Home.Epoch
  alias FermixCore.Memory.Repo

  @type context :: %{store: GenServer.server(), executor_id: String.t(), home: String.t()}

  @spec ensure(keyword()) :: {:ok, context()} | {:error, term()}
  def ensure(opts \\ []) when is_list(opts) do
    with {:ok, store} <- Repo.coding(:store, opts),
         {:ok, %{executor_id: id, root: root}} <-
           MachineStore.operation(:placement, server: store),
         {:ok, epoch} <- epoch(opts, root),
         {:ok, plan} <- Repo.coding({:prepare, id, epoch}, opts),
         :ok <- confirm(store, plan, opts) do
      {:ok, %{store: store, executor_id: id, home: plan.source}}
    end
  end

  @doc "A published run keeps its recorded executor, including during a home move."
  @spec for_run(String.t(), keyword()) :: {:ok, context()} | {:error, term()}
  def for_run(id, opts) when is_binary(id) and is_list(opts) do
    case Repo.coding({:run_route, id}, opts) do
      {:ok, :import_required} ->
        with {:ok, _} <- ensure(opts), do: published(id, opts)

      result ->
        result
    end
  end

  defp published(id, opts) do
    case Repo.coding({:run_route, id}, opts) do
      {:ok, :import_required} -> {:error, :missing_committed_ledger}
      result -> result
    end
  end

  defp epoch(opts, root) do
    case Keyword.fetch(opts, :epoch) do
      {:ok, epoch} when is_integer(epoch) and epoch > 0 -> {:ok, epoch}
      {:ok, _} -> {:error, :invalid_epoch}
      :error -> read_epoch(root)
    end
  end

  defp read_epoch(root) do
    case Epoch.read(root) do
      # A never-booted test or pre-pairing home has no peer epoch.
      :absent -> {:ok, 0}
      other -> other
    end
  end

  # A move carries the delivery projection, never another executor's ledger.
  defp confirm(_store, %{phase: "moved"}, _opts), do: :ok

  defp confirm(store, plan, opts) do
    case MachineStore.operation({:import_ledger, plan}, server: store) do
      {:ok, :imported} when plan.phase == "committed" -> :ok
      {:ok, :imported} -> commit(plan, opts)
      {:error, reason} -> {:error, reason}
    end
  end

  defp commit(plan, opts) do
    with {:ok, :committed} <- Repo.coding({:commit_import, plan.source, plan.executor_id}, opts),
         do: :ok
  end
end
