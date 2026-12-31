defmodule FermixChannels.Desktop.Unlinked do
  @moduledoc """
  One connection to the `companion.sock` of an engine in the device role that
  has no link to a server (`FermixCore.Home.DesktopLink`): while this computer
  joins a home, while its own home moves away, and on a retired copy that
  nothing links.

  Such an engine has no home to serve and nothing to carry the app to: it
  opens no database, and its server's timeline is not reached yet. So whatever
  the client says first, the one answer is `error: primary_unreachable`, with
  the sentence that says why, and the connection is closed, as a
  `Desktop.Tunnel` answers while its server is away. The app keeps its outbox,
  reads `home.status` and connects again after its own wait; every way out of
  these states restarts the engine, which then serves the app or carries it.

  The sentence is read when the client speaks: the join's own
  (`Home.Join.view/1`), else the move's, else the device role's
  (`Home.Role.admit/1`). A client that says nothing in 5 seconds is closed.
  """

  use GenServer, restart: :temporary

  alias FermixCore.Companion.Protocol
  alias FermixCore.Home.Join
  alias FermixCore.Home.Move
  alias FermixCore.Home.Role
  alias FermixCore.Setup.ConfigStore

  @wait_ms 5_000

  @doc """
  `opts`: `:socket`, and a test's stand-ins for this engine's home (`:home`)
  and for the read of the role its boot recorded (`:role`).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Every `error.reason` this connection sends."
  @spec error_reasons() :: [String.t()]
  def error_reasons, do: ["primary_unreachable"]

  @impl true
  def init(opts) do
    state = %{
      socket: Keyword.fetch!(opts, :socket),
      home: Keyword.get_lazy(opts, :home, &ConfigStore.fermix_home/0),
      role: Keyword.get(opts, :role, &Role.recorded/0)
    }

    {:ok, state, @wait_ms}
  end

  @impl true
  def handle_info(:socket_handover, state) do
    case :inet.setopts(state.socket, active: :once) do
      :ok -> {:noreply, state, @wait_ms}
      # Nobody is left to answer.
      {:error, _reason} -> {:stop, :normal, state}
    end
  end

  def handle_info({:tcp, socket, _bytes}, %{socket: socket} = state) do
    refusal = %{"reason" => "primary_unreachable", "message" => why(state)}
    {:ok, line} = Protocol.encode_server_event("error", refusal)
    # A client gone before its answer has nothing left to be told.
    _ = :gen_tcp.send(socket, line)
    {:stop, :normal, state}
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state), do: {:stop, :normal, state}

  def handle_info({:tcp_error, socket, _reason}, %{socket: socket} = state),
    do: {:stop, :normal, state}

  def handle_info(:timeout, state), do: {:stop, :normal, state}

  defp why(%{home: home, role: role}) do
    with nil <- Join.view(home), :none <- Move.moving_to(home) do
      {:error, {:device_role, sentence}} = Role.admit(role.())
      sentence
    else
      %{"sentence" => sentence} ->
        sentence

      {:ok, name} ->
        "Fermix is moving this home to #{name}; your message is kept until it is done."
    end
  end
end
