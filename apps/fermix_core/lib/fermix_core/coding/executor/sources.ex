defmodule FermixCore.Coding.Executor.Sources do
  @moduledoc """
  A look at all the sessions a harness has. The harness finds them (`c:FermixCore.Coding.Harness.scan/3`)
  and what it finds is kept here, page by page. A look can start a short-lived worker of
  its program and never issues a model turn. One that lists no sessions of its own is
  asked nothing: its part of the list is whole with the sessions Fermix started in it.
  """
  require Logger

  alias FermixCore.Coding.Executor.Discovery
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Store.Inventory
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Vendors

  @spec scan(map(), GenServer.server(), keyword()) :: {:ok, map()} | {:error, term()}
  def scan(%{vendor: vendor} = source, store, opts) when is_list(opts) do
    keep = keep(source, store, opts)

    if Harnesses.can?(vendor, :scan),
      do: Harnesses.fetch!(vendor).scan(source, keep, opts),
      else: keep.pages.(fn _place -> {:ok, [], nil} end, nil)
  end

  @spec keep(map(), GenServer.server(), keyword()) :: Harness.keep()
  defp keep(source, store, opts) do
    %{
      pages: &Discovery.batch(source, store, &1, current(opts), &2),
      settled: &catalog(store, {:settled, source, &1}),
      holds: &still(opts, store, {:holders, source, &1, &2}),
      abilities: &still(opts, store, {:abilities, source, &1}),
      listed: &still(opts, store, {:listed, source, &1})
    }
  end

  defp still(opts, store, op) do
    with true <- current(opts).() or {:error, :profile_changed}, do: catalog(store, op)
  end

  defp catalog(store, op), do: MachineStore.operation({:catalog, op}, server: store)

  @doc "Whether the source is still what it was as the look began, asked as each part of it is kept."
  @spec current(keyword()) :: (-> boolean())
  def current(opts) when is_list(opts), do: Keyword.get(opts, :profile_current?, fn -> true end)

  @doc "The harness's program, for a look at its sessions."
  @spec program(String.t(), keyword()) :: {:ok, String.t()} | {:error, :agent_unavailable}
  def program(vendor, opts) when is_binary(vendor) and is_list(opts) do
    case Vendors.binary(vendor, opts) do
      {:ok, path} ->
        {:ok, path}

      {:error, why} ->
        Logger.warning("The #{vendor} CLI is unavailable to list its sessions: #{inspect(why)}")
        {:error, :agent_unavailable}
    end
  end

  @doc "The folder of a session found in `cwd`, or why it has none, as a row holds it."
  @spec location(term(), map(), keyword()) :: map()
  def location(cwd, source, opts) when is_map(source) do
    case Folders.folder(cwd, source, opts) do
      {:ok, folder} ->
        folder

      {:error, reason} ->
        %{folder_id: Inventory.refused(cwd, reason), root: cwd, cwd: cwd, project_id: nil}
    end
  end
end
