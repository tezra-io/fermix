defmodule FermixChannels.Mobile.Iroh do
  @moduledoc """
  Remote reach: the rail that lets a paired phone reach this daemon from any
  network through `fermix-iroh` and Fermix's relays (M62), and the one
  carrier the home's computers reach it by (M75 §6).

  A small `rest_for_one` supervisor, the last child of `Mobile.Supervisor`,
  which runs while it serves someone (`Mobile.Served.rail?/2`): a phone from
  anywhere, which `[fermix_channels.mobile] iroh` decides, or a computer,
  which no phone setting does. It holds:

  1. the connections' `DynamicSupervisor`, one `Iroh.BridgeConnection` per iroh
     stream;
  2. `Iroh.Bridge`, the bridge socket the helper connects to;
  3. `Iroh.Helper`, the helper itself, on the fixed UDP port of an Always On
     server (`Iroh.Hints.bind_port/1`) and iroh's own port everywhere else.

  A bridge that goes down takes the helper with it, since the helper's streams
  died with the socket; a helper fault restarts nothing, because `Iroh.Helper`
  never stops over one (it reports and retries).

  `start_link/1` returns `:ignore` while its `:switch` reads off
  (`Mobile.Served.starts?/1`), so the child stays registered and an alignment
  can start it again (the subtree's own pattern).

  A rail that runs for a computer serves no phone the switches keep out: its
  sessions refuse one and tell no phone of its route (`Mobile.Session`), the
  pairing link names none (`Mobile.Management`), and `end_phones/1` ends the
  phones' sessions it carries when it stops serving them.
  """

  use Supervisor

  alias FermixChannels.Mobile.Identity
  alias FermixChannels.Mobile.Iroh.Bridge
  alias FermixChannels.Mobile.Iroh.BridgeConnection
  alias FermixChannels.Mobile.Iroh.Helper
  alias FermixChannels.Mobile.Iroh.Hints
  alias FermixChannels.Mobile.Served

  @doc """
  Ends the phones' sessions the running `rail` carries, each with the close a
  phone it does not serve is given (`Mobile.Session.not_served_close/0`). A
  computer's session, and a stream still in its handshake, are left alone:
  the handshake refuses a phone itself.
  """
  @spec end_phones(pid()) :: :ok
  def end_phones(rail) when is_pid(rail) do
    for {_id, connections, :supervisor, [DynamicSupervisor]} when is_pid(connections) <-
          Supervisor.which_children(rail),
        {_id, connection, _type, _modules} when is_pid(connection) <-
          DynamicSupervisor.which_children(connections),
        do: BridgeConnection.end_phone(connection)

    :ok
  end

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor,
      shutdown: :infinity
    }
  end

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) when is_list(opts) do
    if Served.starts?(opts), do: Supervisor.start_link(__MODULE__, opts), else: :ignore
  end

  @impl true
  def init(opts) do
    root = Keyword.fetch!(opts, :root)
    names = Keyword.fetch!(opts, :names)
    socket_path = Bridge.socket_path(root)

    children = [
      {DynamicSupervisor, name: names.bridge_connections, strategy: :one_for_one},
      {Bridge,
       name: names.bridge,
       socket_path: socket_path,
       connection_supervisor: names.bridge_connections,
       connection_opts: [session_opts: Keyword.fetch!(opts, :session_opts)]},
      Supervisor.child_spec(
        {Helper,
         Keyword.merge(
           [
             name: names.iroh_helper,
             root: root,
             bridge_socket: socket_path,
             bridge: names.bridge,
             device_store: names.device_store,
             identity_exists?: fn -> identity_exists?(root) end,
             bind_port: Hints.bind_port(root),
             emit: &FermixChannels.Telemetry.emit_transport(:mobile_iroh, &1, &2, &3)
           ],
           Keyword.get(opts, :helper_opts, [])
         )},
        shutdown: 10_000
      )
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp identity_exists?(root) do
    case Identity.paths(root: root) do
      {:ok, paths} -> File.exists?(paths.gateway_key)
      {:error, _reason} -> false
    end
  end
end
