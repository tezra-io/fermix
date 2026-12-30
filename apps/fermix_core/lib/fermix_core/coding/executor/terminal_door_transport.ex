defmodule FermixCore.Coding.Executor.TerminalDoorTransport do
  @moduledoc """
  ThousandIsland's own transport for the terminal door's socket, which answers
  no command Fermix confines, as none of Fermix's sockets does
  (`FermixCore.SocketPeer.admit/2`). The peer is judged in its connection's own
  process, before a byte of it is read, and one that is refused is closed
  unanswered. Every other call is the stock one.

  A request here can wait for hours, and whoever asked can go before it is
  answered. HTTP says nothing of that, so the process that serves a connection can
  ask its socket (`watch/0`, `gone?/1`). It serves one request, and reads no other
  after it.
  """
  @behaviour ThousandIsland.Transport

  alias FermixCore.SocketPeer
  alias ThousandIsland.Transport
  alias ThousandIsland.Transports.TCP

  @impl Transport
  @spec handshake(Transport.socket()) :: Transport.on_handshake()
  def handshake(socket) do
    with {:ok, socket} <- admitted(socket, &SocketPeer.admit/1) do
      # In the connection's own process, which is the one that asks: a request
      # comes to it with no socket.
      _none_before = Process.put(__MODULE__, socket)
      {:ok, socket}
    end
  end

  @impl Transport
  @spec handshake(Transport.socket(), timeout()) :: Transport.on_handshake()
  def handshake(socket, _timeout), do: handshake(socket)

  @doc "`socket` when `gate` admits its peer; otherwise it is closed, and the log says why."
  @spec admitted(Transport.socket(), (Transport.socket() -> :ok | {:error, term()})) ::
          Transport.on_handshake()
  def admitted(socket, gate) when is_function(gate, 1) do
    case gate.(socket) do
      :ok ->
        {:ok, socket}

      {:error, reason} ->
        :ok = SocketPeer.refuse(socket, "The terminal door", reason)
        {:error, :closed}
    end
  end

  @doc """
  Has the socket of the calling process tell it, once, when the one who asked hangs
  up, which `gone?/1` knows by its message. An error is one that has already.
  """
  @spec watch() :: :ok | {:error, :inet.posix()}
  def watch, do: __MODULE__ |> Process.get() |> TCP.setopts(active: :once)

  @doc """
  Whether `message` says that the caller of this process's connection is gone. One
  that says more after its request waits for no answer to it either.
  """
  @spec gone?(term()) :: boolean()
  def gone?({:tcp_closed, socket}), do: own?(socket)
  def gone?({:tcp_error, socket, _reason}), do: own?(socket)
  def gone?({:tcp, socket, _more}), do: own?(socket)
  def gone?(_message), do: false

  defp own?(socket), do: Process.get(__MODULE__) == socket

  @impl Transport
  @spec listen(:inet.port_number(), Transport.listen_options()) :: Transport.on_listen()
  defdelegate listen(port, options), to: TCP

  @impl Transport
  @spec accept(Transport.listener_socket()) :: Transport.on_accept()
  defdelegate accept(listener_socket), to: TCP

  @impl Transport
  @spec upgrade(Transport.socket(), term()) :: Transport.on_upgrade()
  defdelegate upgrade(socket, options), to: TCP

  @impl Transport
  @spec controlling_process(Transport.socket(), pid()) :: Transport.on_controlling_process()
  defdelegate controlling_process(socket, pid), to: TCP

  @impl Transport
  @spec recv(Transport.socket(), non_neg_integer(), timeout()) :: Transport.on_recv()
  defdelegate recv(socket, length, timeout), to: TCP

  @impl Transport
  @spec send(Transport.socket(), iodata()) :: Transport.on_send()
  defdelegate send(socket, data), to: TCP

  @impl Transport
  @spec sendfile(Transport.socket(), String.t(), non_neg_integer(), non_neg_integer()) ::
          Transport.on_sendfile()
  defdelegate sendfile(socket, filename, offset, length), to: TCP

  @impl Transport
  @spec getopts(Transport.socket(), Transport.socket_get_options()) :: Transport.on_getopts()
  defdelegate getopts(socket, options), to: TCP

  @impl Transport
  @spec setopts(Transport.socket(), Transport.socket_set_options()) :: Transport.on_setopts()
  defdelegate setopts(socket, options), to: TCP

  @impl Transport
  @spec shutdown(Transport.socket(), Transport.way()) :: Transport.on_shutdown()
  defdelegate shutdown(socket, way), to: TCP

  @impl Transport
  @spec close(Transport.socket() | Transport.listener_socket()) :: Transport.on_close()
  defdelegate close(socket), to: TCP

  @impl Transport
  @spec sockname(Transport.socket() | Transport.listener_socket()) :: Transport.on_sockname()
  defdelegate sockname(socket), to: TCP

  @impl Transport
  @spec peername(Transport.socket()) :: Transport.on_peername()
  defdelegate peername(socket), to: TCP

  @impl Transport
  @spec peercert(Transport.socket()) :: Transport.on_peercert()
  defdelegate peercert(socket), to: TCP

  @impl Transport
  @spec secure?() :: false
  defdelegate secure?(), to: TCP

  @impl Transport
  @spec getstat(Transport.socket()) :: Transport.socket_stats()
  defdelegate getstat(socket), to: TCP

  @impl Transport
  @spec negotiated_protocol(Transport.socket()) :: Transport.on_negotiated_protocol()
  defdelegate negotiated_protocol(socket), to: TCP

  @impl Transport
  @spec connection_information(Transport.socket()) :: Transport.on_connection_information()
  defdelegate connection_information(socket), to: TCP
end
