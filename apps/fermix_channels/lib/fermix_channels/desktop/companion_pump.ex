defmodule FermixChannels.Desktop.CompanionPump do
  @moduledoc """
  One tunneled companion channel on the primary (M75 §6): the far end of an
  ordinary `Companion.Connection`'s socket, which this process owns and
  serves to the desktop over its session.

  ## The socket

  `Companion.Connection` owns a stream socket and places the process on its
  other end before it reads a line (`FermixCore.SocketPeer`). The pump gives
  it one by the shortest route that keeps the connection unchanged: a private
  Unix socket made under the home (`<home>/mobile`, `0700`), listened on with
  a backlog of one, connected to and accepted at once, and gone (file and
  listener) before the connection starts. The accepted end must name this
  engine as its peer, or nothing is served. Its peer is then the primary
  engine itself, which `SocketPeer` places as independent (the daemon is not
  its own descendant), so the connection serves the channel with the owner's
  trust: the trust the desktop's own `companion.sock` gave the one process it
  carries, the owner's app, which the desktop placed with the same resolver
  before it opened the channel. Nothing else crosses the tunnel. The one
  option it changes is file intake, which it starts the connection without
  (`takes_files: false`): the app writes its files on the desktop, where the
  primary's inbox is not, so the hello offers no attachments (companion
  protocol 7). The inbox stays, so Code history still knows the names of
  the store's copies and never sends their paths.

  A phone's list channel (`kind: :phone`, M85 E4) changes three more: the
  connection serves the lists scope (`scope: :lists`), its edits are made via
  the phone, and the phone's session (`:session`) is told when the channel
  draws lists.

  ## Lines

  Each line the connection writes goes to the desktop as one `companion_line`
  of this channel, without its newline; a line over the wire's 1 MiB cannot
  be carried, and ends the channel with its reason. Each line from the
  desktop is written to the connection.

  The lines of a Code channel are packed (`FermixCore.Coding.Deflate`) both
  ways once the other end said it takes that (`deflate: true`): a phone in
  its `companion_open` (`:deflate`), a linked computer in the header of a
  line, which its tunnel says only to a server whose Code hello it read. A
  channel whose other end did not is sent every line as it is, and a packed
  line on it ends it, as one that cannot be unpacked does.

  The connection reads and writes in one process, and so does the pump, so
  neither may wait for the other for good. The pump's side holds up to
  `@unread_bytes` the connection has not read yet, and the pump goes on reading
  what the connection writes meanwhile. Past that the pump waits, and a
  connection that has not read `@room_bytes` within `@unread_ms` ends the
  channel with its reason.

  When the connection ends, however it
  ends (its socket reads closed after its last line, so a refusal it wrote
  reaches the desktop first), the desktop is sent `companion_close`; when the desktop closes the
  channel, or its session ends, the pump stops and the connection reads its
  socket closed.
  """

  use GenServer, restart: :temporary

  require Logger

  alias FermixChannels.Companion.Connection
  alias FermixChannels.Companion.Endpoint
  alias FermixChannels.Desktop.Peer
  alias FermixChannels.Mobile.Chunks
  alias FermixCore.Coding.Deflate
  alias FermixCore.SocketPath
  alias FermixCore.SocketPeer

  @accept_timeout_ms 5_000

  # What the connection may leave unread (moduledoc): one line of the longest.
  # Past it, one line of a phone's size must be read before the pump goes on.
  @unread_bytes 1_048_576
  @room_bytes 65_536
  @unread_ms 10_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Writes one line from the desktop, under its `companion_line` header, to the connection."
  @spec line(pid(), map(), binary()) :: :ok
  def line(pump, header, line) when is_pid(pump) and is_map(header) and is_binary(line) do
    send(pump, {:pump_line, header, line})
    :ok
  end

  @impl true
  def init(opts) do
    # `terminate/2` tells the family the channel ended, however the pump ends.
    Process.flag(:trap_exit, true)
    {:ok, line_bound} = Chunks.bound("companion_line")

    state = %{
      device_id: Keyword.fetch!(opts, :device_id),
      channel: Keyword.fetch!(opts, :channel),
      registry: Keyword.fetch!(opts, :registry),
      endpoint: Keyword.fetch!(opts, :endpoint),
      supervisor: Keyword.fetch!(opts, :supervisor),
      socket_dir: Keyword.fetch!(opts, :socket_dir),
      kind: Keyword.get(opts, :kind, :desktop),
      code_pairing: Keyword.get(opts, :code_pairing),
      scope: Keyword.get(opts, :scope, :all),
      deflate: Keyword.get(opts, :deflate, false),
      session: Keyword.get(opts, :session),
      line_bound: line_bound,
      unread_ms: Keyword.get(opts, :unread_ms, @unread_ms),
      client: nil,
      buffer: "",
      closed_by: nil
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    with {:ok, connection_opts} <- Endpoint.connection_opts(state.endpoint),
         {:ok, client, server} <- socket_pair(state),
         connection_opts = for_kind(connection_opts, state),
         {:ok, _connection} <- start_connection(state.supervisor, connection_opts, server) do
      arm(%{state | client: client})
    else
      {:error, reason} ->
        Logger.error("desktop companion pump: channel #{state.channel}: #{inspect(reason)}")
        {:stop, :normal, %{state | closed_by: "The server could not open this chat."}}
    end
  end

  @impl true
  def handle_info({:tcp, client, bytes}, %{client: client} = state) do
    case lines(%{state | buffer: state.buffer <> bytes}) do
      {:ok, state} -> arm(state)
      {:error, reason, state} -> {:stop, :normal, %{state | closed_by: reason}}
    end
  end

  def handle_info({:tcp_closed, client}, %{client: client} = state),
    do: {:stop, :normal, %{state | closed_by: :connection}}

  def handle_info({:tcp_error, client, _reason}, %{client: client} = state),
    do: {:stop, :normal, %{state | closed_by: :connection}}

  def handle_info({:pump_line, header, bytes}, %{client: client} = state)
      when not is_nil(client) do
    state = heard(header, state)

    case unpacked(header, bytes, state) do
      {:ok, line} -> hand_on(line, state)
      {:error, reason} -> {:stop, :normal, %{state | closed_by: unreadable(reason, state)}}
    end
  end

  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  def handle_info(message, state) do
    Logger.debug("desktop companion pump ignored #{inspect(message)}")
    {:noreply, state}
  end

  defp hand_on(line, state) do
    case :gen_tcp.send(state.client, [line, "\n"]) do
      :ok -> {:noreply, state}
      {:error, :timeout} -> {:stop, :normal, %{state | closed_by: unread(state)}}
      {:error, _reason} -> {:stop, :normal, %{state | closed_by: :connection}}
    end
  end

  defp unread(state) do
    Logger.warning(
      "desktop companion pump: channel #{state.channel}: its connection stopped reading"
    )

    "The chat did not keep up with what this #{state.kind} sent."
  end

  # The desktop is told the channel ended when this side ended it; the
  # family forgets it in every case. Closing the socket ends the connection.
  @impl true
  def terminate(_reason, state) do
    if state.client, do: :gen_tcp.close(state.client)
    :ok = tell_desktop(state)

    _ =
      Peer.tell(state.device_id, :companion, {:pump_ended, state.channel, self()},
        registry: state.registry
      )

    :ok
  end

  defp tell_desktop(%{closed_by: nil}), do: :ok

  defp tell_desktop(state) do
    event =
      %{"t" => "companion_close", "channel" => state.channel}
      |> put_reason(state.closed_by)

    case Peer.send(state.device_id, event, <<>>, registry: state.registry) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.debug("desktop companion pump: close not sent: #{inspect(reason)}")
    end

    :ok
  end

  defp put_reason(event, reason) when is_binary(reason), do: Map.put(event, "reason", reason)
  defp put_reason(event, _connection_ended), do: event

  # -- the private socket -------------------------------------------------------

  defp socket_pair(state) do
    path =
      Path.join(
        state.socket_dir,
        "tunnel-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower) <> ".sock"
      )

    with :ok <- SocketPath.check(path),
         {:ok, listen} <- listen(path) do
      try do
        connect_and_accept(path, listen, state.unread_ms)
      after
        _ = :gen_tcp.close(listen)
        _ = File.rm(path)
      end
    end
  end

  defp listen(path) do
    with {:ok, listen} <-
           :gen_tcp.listen(0, [
             :binary,
             {:active, false},
             {:backlog, 1},
             {:ifaddr, {:local, path}}
           ]) do
      case File.chmod(path, 0o600) do
        :ok -> {:ok, listen}
        {:error, reason} -> close_all([listen], {:chmod, reason})
      end
    end
  end

  defp connect_and_accept(path, listen, unread_ms) do
    with {:ok, client} <- :gen_tcp.connect({:local, path}, 0, client_options(unread_ms)),
         {:ok, server} <- accept(listen, client) do
      own_peer(client, server)
    end
  end

  defp client_options(unread_ms) do
    [
      :binary,
      {:active, false},
      {:high_watermark, @unread_bytes},
      {:low_watermark, @unread_bytes - @room_bytes},
      {:send_timeout, unread_ms},
      {:send_timeout_close, true}
    ]
  end

  defp accept(listen, client) do
    case :gen_tcp.accept(listen, @accept_timeout_ms) do
      {:ok, server} -> {:ok, server}
      {:error, reason} -> close_all([client], {:accept, reason})
    end
  end

  # The socket file lived for an instant in a private directory; whatever
  # connected to it must still be this engine, or nothing is served.
  defp own_peer(client, server) do
    own = String.to_integer(System.pid())

    case SocketPeer.peer_os_pid(server) do
      {:ok, ^own} -> {:ok, client, server}
      {:ok, other} -> close_all([client, server], {:foreign_peer, other})
      {:error, reason} -> close_all([client, server], {:peer_unknown, reason})
    end
  end

  defp close_all(sockets, reason) do
    Enum.each(sockets, &:gen_tcp.close/1)
    {:error, reason}
  end

  # A phone's list channel serves the lists, the trips and dictation, its edits
  # made via the phone, and its session hears when it draws them (moduledoc).
  defp for_kind(connection_opts, %{scope: :code} = state),
    do:
      Keyword.merge(connection_opts,
        scope: :code,
        code_pairing: state.code_pairing,
        code_device: {state.kind, state.device_id}
      )

  defp for_kind(connection_opts, %{kind: :phone, session: session}) when is_pid(session),
    do: Keyword.merge(connection_opts, scope: :lists, made_via: "phone", draws_to: session)

  defp for_kind(connection_opts, %{kind: :desktop, device_id: id}),
    do: Keyword.put(connection_opts, :code_device, {:desktop, id})

  # The desktop's app writes its files on the desktop, which the primary's
  # inbox is not on, so the connection offers it no attachments.
  defp start_connection(supervisor, connection_opts, server) do
    spec =
      {Connection,
       connection_opts |> Keyword.put(:socket, server) |> Keyword.put(:takes_files, false)}

    with {:ok, connection} <- DynamicSupervisor.start_child(supervisor, spec),
         :ok <- hand_over(server, connection, supervisor) do
      {:ok, connection}
    else
      {:error, reason} ->
        _ = :gen_tcp.close(server)
        {:error, {:connection, reason}}
    end
  end

  defp hand_over(server, connection, supervisor) do
    case :gen_tcp.controlling_process(server, connection) do
      :ok ->
        send(connection, :socket_handover)
        :ok

      {:error, reason} ->
        _ = DynamicSupervisor.terminate_child(supervisor, connection)
        {:error, {:handover, reason}}
    end
  end

  # -- lines -----------------------------------------------------------------------

  defp arm(state) do
    case :inet.setopts(state.client, active: :once) do
      :ok -> {:noreply, state}
      {:error, _reason} -> {:stop, :normal, %{state | closed_by: :connection}}
    end
  end

  defp lines(state) do
    case :binary.split(state.buffer, "\n") do
      [line, rest] -> state |> Map.put(:buffer, rest) |> carry(line)
      [partial] -> bounded(partial, state)
    end
  end

  defp carry(state, ""), do: lines(state)

  defp carry(state, line) when byte_size(line) > state.line_bound,
    do: {:error, too_long(state), state}

  defp carry(state, line) do
    event = %{"t" => "companion_line", "channel" => state.channel}
    {event, bytes} = if state.deflate, do: Deflate.pack(event, line), else: {event, line}

    case Peer.send(state.device_id, event, bytes, registry: state.registry) do
      :ok ->
        lines(state)

      {:error, reason} ->
        Logger.warning("desktop companion pump: a line was not sent: #{inspect(reason)}")
        {:error, "The chat could not reach this #{state.kind}.", state}
    end
  end

  defp bounded(partial, state) do
    if byte_size(partial) > state.line_bound,
      do: {:error, too_long(state), state},
      else: {:ok, state}
  end

  defp too_long(state), do: "A line from the server was too long to carry to this #{state.kind}."

  # A linked computer says so on the channel; a phone said it opening it.
  defp heard(%{"deflate" => true}, %{kind: :desktop} = state), do: %{state | deflate: true}
  defp heard(_header, state), do: state

  defp unpacked(%{"z" => _packed}, _bytes, %{deflate: false}), do: {:error, :not_agreed}
  defp unpacked(header, bytes, state), do: Deflate.unpack(header, bytes, state.line_bound)

  defp unreadable(reason, state) do
    Logger.warning("desktop companion pump: a packed line was refused: #{inspect(reason)}")
    unreadable_sentence(reason, state.kind)
  end

  defp unreadable_sentence({:unpacks_past, _bound, _held}, kind),
    do: "A packed line from this #{kind} was too long."

  defp unreadable_sentence(_reason, kind),
    do: "A packed line from this #{kind} could not be read."
end
