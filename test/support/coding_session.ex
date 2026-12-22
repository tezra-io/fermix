defmodule FermixTestSupport.CodingSession do
  @moduledoc """
  A stand-in for a coding session at work in a coding registry, for tests of
  the engine's orderly stop (`FermixCore.EngineStop`): it tells its test it
  was asked to end, with which of the applications' trees were up then.
  """
  use GenServer, restart: :temporary
  import ExUnit.Callbacks, only: [start_supervised!: 1]

  @trees [FermixWeb.Supervisor, FermixChannels.Supervisor, FermixCore.Supervisor]

  @doc """
  Starts one in `registry`, reporting to the calling test as
  `{:coding_stop, pid, trees}`. It ends once asked, or with `ends: :told`
  once the test calls `finish/1`.
  """
  @spec start!(atom(), keyword()) :: pid()
  def start!(registry, opts \\ []) when is_atom(registry) and is_list(opts) do
    args = %{registry: registry, test: self(), ends: Keyword.get(opts, :ends, :asked)}
    start_supervised!(Supervisor.child_spec({__MODULE__, args}, id: make_ref()))
  end

  @doc "Starts the registry the engine keeps its sessions in, which no test tree runs."
  @spec registry!() :: atom()
  def registry! do
    name = FermixCore.Coding.Registry
    start_supervised!({Registry, keys: :duplicate, name: name})
    name
  end

  @spec finish(pid()) :: :ok
  def finish(session) when is_pid(session) do
    send(session, :finish)
    :ok
  end

  @spec start_link(map()) :: GenServer.on_start()
  def start_link(args) when is_map(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init(%{registry: registry} = args) do
    {:ok, _} = Registry.register(registry, :managed_turns, {"home", "folder"})
    {:ok, args}
  end

  @impl true
  def handle_info(:engine_stopping, %{test: test, ends: ends} = args) do
    send(test, {:coding_stop, self(), Enum.filter(@trees, &Process.whereis/1)})
    if ends == :asked, do: {:stop, :normal, args}, else: {:noreply, args}
  end

  def handle_info(:finish, args), do: {:stop, :normal, args}
end
