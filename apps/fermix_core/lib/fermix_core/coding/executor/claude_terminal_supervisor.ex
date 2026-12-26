defmodule FermixCore.Coding.Executor.ClaudeTerminalSupervisor do
  @moduledoc """
  `ClaudeTerminalSwitch` with its door and its task. The end of one ends the
  others, so no door and no task outlives the switch that knows of it, and the
  one that starts again brings the door in line with what is stored.

  It stands under a `RestartGuard`: when it keeps ending it pauses by itself, and
  nothing beside it is restarted.
  """
  use Supervisor

  alias FermixCore.Coding.Executor.ClaudeTerminalSwitch
  alias FermixCore.Coding.Executor.RestartGuard

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    Supervisor.child_spec({RestartGuard, {__MODULE__, opts}},
      id: __MODULE__,
      shutdown: :infinity
    )
  end

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) when is_list(opts), do: Supervisor.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    children = [
      {DynamicSupervisor, name: ClaudeTerminalSwitch.Doors, strategy: :one_for_one},
      {Task.Supervisor, name: ClaudeTerminalSwitch.Tasks},
      {ClaudeTerminalSwitch, opts}
    ]

    Supervisor.init(children, strategy: :one_for_all, max_restarts: 3, max_seconds: 60)
  end
end
