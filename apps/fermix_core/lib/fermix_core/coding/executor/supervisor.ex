defmodule FermixCore.Coding.Executor.Supervisor do
  @moduledoc """
  The execution computer's local runtime. In the daemon tree it precedes
  the home Repo and the main agent. A connected device runs this subtree
  without starting the primary's chat or delivery services.
  """
  use Supervisor

  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.AgentFacts
  alias FermixCore.Coding.Executor.Delivery
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Login
  alias FermixCore.Coding.Executor.Recaps
  alias FermixCore.Coding.Executor.RestartGuard
  alias FermixCore.Coding.Executor.SessionDoor
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.TerminalRequests
  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Harness.MachineStore

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts),
    do:
      Supervisor.child_spec({RestartGuard, {__MODULE__, opts}},
        id: __MODULE__,
        restart: :permanent,
        shutdown: :infinity
      )

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link([part]) when part in [:discovery, :requests],
    do: Supervisor.start_link(__MODULE__, [part])

  def start_link(opts) when is_list(opts) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init([:discovery]) do
    Supervisor.init(discovery(), strategy: :one_for_one, max_restarts: 3, max_seconds: 60)
  end

  @impl true
  def init([:requests]) do
    Supervisor.init([TerminalRequests], strategy: :one_for_one, max_restarts: 3, max_seconds: 60)
  end

  @impl true
  def init(_opts) do
    children = [
      {MachineStore, recover: true},
      {Registry, keys: :unique, name: FermixCore.Coding.Active},
      {Registry, keys: :duplicate, name: FermixCore.Coding.Registry},
      {DynamicSupervisor, strategy: :one_for_one, name: FermixCore.Coding.Sessions},
      # One tail per app and session that is open; past the cap an
      # app reads history again instead.
      {DynamicSupervisor,
       strategy: :one_for_one, name: FermixCore.Coding.Tails, max_children: 64},
      # One listener per linked home that watches this computer; past the cap
      # a watch is refused, and that home asks again.
      {DynamicSupervisor,
       strategy: :one_for_one, name: FermixCore.Coding.Listeners, max_children: 16},
      WorkerManager,
      # One Codex reader per home, and beside it one from before the CLI, its
      # sign-in or its settings changed while that finishes its last read.
      {DynamicSupervisor,
       strategy: :one_for_one, name: FermixCore.Coding.Readers, max_children: 8},
      # One reader per open session whose program alone says its history. Each keeps what was
      # said, up to 16 MB of it as it came; past the cap a session's history is refused.
      {DynamicSupervisor,
       strategy: :one_for_one, name: FermixCore.Coding.Replays, max_children: 16},
      Login,
      AccountCheck,
      UsageCheck,
      AgentFacts,
      # Before the deliveries, which start turns that may be Codex's.
      SessionDoor,
      Delivery,
      Recaps,
      Supervisor.child_spec({RestartGuard, {__MODULE__, [:discovery]}}, id: Index),
      # Before what opens a terminal's door, whichever harness's it is (`terminals/1`): a
      # door asks it, and it knows of no door.
      Supervisor.child_spec({RestartGuard, {__MODULE__, [:requests]}}, id: TerminalRequests)
    ]

    Supervisor.init(children ++ terminals(),
      strategy: :rest_for_one,
      max_restarts: 3,
      max_seconds: 60
    )
  end

  @doc """
  What learns of the sessions other apps have: the index of them all, and of each
  harness that `opts` offer (`Harnesses.names/1`) what learns who has its sessions open.
  That is `Shown` for one that can be asked, and the processes it names itself
  (`c:FermixCore.Coding.Harness.watches/0`). One with neither starts none.
  """
  @spec discovery(keyword()) :: [Supervisor.child_spec() | {module(), term()} | module()]
  def discovery(opts \\ []) when is_list(opts),
    do: [Index | Enum.flat_map(Harnesses.names(opts), &holders/1)]

  @doc """
  What each harness that `opts` offer runs for the requests its sessions ask in the owner's
  terminal (`c:FermixCore.Coding.Harness.terminal_children/0`). One without them starts none.
  """
  @spec terminals(keyword()) :: [Supervisor.child_spec() | {module(), term()} | module()]
  def terminals(opts \\ []) when is_list(opts) do
    asking = Enum.filter(Harnesses.names(opts), &Harnesses.can?(&1, :terminal_children))
    Enum.flat_map(asking, &Harnesses.fetch!(&1).terminal_children())
  end

  defp holders(harness) do
    asks = Supervisor.child_spec({Shown, harness: harness}, id: {Shown, harness})
    asked = if Harnesses.can?(harness, :holds), do: [asks], else: []
    asked ++ Harnesses.fetch!(harness).watches()
  end
end
