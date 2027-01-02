defmodule FermixTestSupport.ListApp do
  @moduledoc """
  An app that follows the list of one owner in one home, as a process of its own. What it is
  told waits with it until the test asks, so two apps that are told the same are told apart.
  """
  use GenServer

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias FermixCore.Harness.MachineStore

  @type whose :: {home :: String.t(), owner :: String.t()}

  @doc "The app of `whose` list, which it follows by the time this returns."
  @spec start!(atom(), whose()) :: pid()
  def start!(registry, {_home, _owner} = whose) when is_atom(registry) do
    app = {__MODULE__, {registry, Tuple.insert_at(whose, 0, :index)}}
    start_supervised!(Supervisor.child_spec(app, id: {__MODULE__, whose}))
  end

  @doc "One whose list has one session, in the folder `dir`, which a terminal ran there."
  @spec start!(atom(), whose(), pid(), String.t()) :: pid()
  def start!(registry, {home, owner} = whose, store, dir) when is_pid(store) do
    source = %{home: home, owner: owner, vendor: "codex", account_id: "a", generation: "p"}
    found = %{native_id: "native-#{home}-#{owner}", source: "cli", title: "Count the pears"}
    place = %{cwd: dir, root: dir, folder_id: "folder", project_id: "project"}
    row = found |> Map.merge(place) |> Map.put(:updated_at, 1_765_432_100)
    catalog = &MachineStore.operation({:catalog, &1}, server: store)
    {:ok, :active} = catalog.({:activate, source})
    {:ok, 1} = catalog.({:delta, source, [row]})
    {:ok, :approved} = catalog.({:grant, source, "folder", 1})
    start!(registry, whose)
  end

  @doc "What the app was told since it was last asked, the oldest first."
  @spec told(pid()) :: [term()]
  def told(app) when is_pid(app), do: GenServer.call(app, :told, 30_000)

  @doc false
  def start_link(follows), do: GenServer.start_link(__MODULE__, follows)

  @impl true
  def init({registry, list}) do
    {:ok, _} = Registry.register(registry, list, :phone)
    {:ok, []}
  end

  @impl true
  def handle_call(:told, _from, told), do: {:reply, Enum.reverse(told), []}

  @impl true
  def handle_info(event, told), do: {:noreply, [event | told]}
end
