defmodule FermixCore.PhoneCalls.Grok.Supervisor do
  @moduledoc """
  The processes Grok calls run in, which `Grok.Transport.children/1` names
  for the phone-call subtree (`PhoneCalls.Supervisor`): a unique `Registry`
  that finds a call's bridge (`Grok.Session`) by its session id, then a
  `DynamicSupervisor` of the bridges, each `:temporary`. `:rest_for_one`, so
  a registry crash ends every bridge with it, and no bridge outlives the
  registry it is found in; a bridge's crash restarts nothing.

  `names` (`:supervisor`, `:registry`, `:sessions`) are the transport's,
  overridable through its wiring the way the subtree's own names are, so
  tests run several at once.
  """

  use Supervisor

  @type names :: %{supervisor: atom(), registry: atom(), sessions: atom()}

  @doc "The child spec for `names`."
  @spec child_spec(names()) :: Supervisor.child_spec()
  def child_spec(%{supervisor: supervisor} = names) when is_atom(supervisor),
    do: %{id: supervisor, start: {__MODULE__, :start_link, [names]}, type: :supervisor}

  @doc "Starts the registry and the bridges' supervisor under `names`."
  @spec start_link(names()) :: Supervisor.on_start()
  def start_link(%{supervisor: supervisor, registry: registry, sessions: sessions} = names)
      when is_atom(supervisor) and is_atom(registry) and is_atom(sessions),
      do: Supervisor.start_link(__MODULE__, names, name: supervisor)

  @impl true
  def init(names) do
    children = [
      {Registry, keys: :unique, name: names.registry},
      {DynamicSupervisor, name: names.sessions, strategy: :one_for_one}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
