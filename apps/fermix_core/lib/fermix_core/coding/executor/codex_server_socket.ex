defmodule FermixCore.Coding.Executor.CodexServerSocket do
  @moduledoc """
  The way to the server that the owner's Codex terminals share: a WebSocket over a Unix
  socket, `app-server-control/app-server-control.sock` in the Codex home. Codex puts a link
  there to a socket in the system's temporary folder, since the path of a socket can only
  be so long.

  Anybody can put something in a temporary folder, and this way leads to what the owner's
  sessions ask. So the socket has to be of the account that the Codex home is of.

  It is read as messages to the process that opened it, which hands each of them to
  `stream/2` and waits for nothing. Only the connect waits, for a socket on this computer.
  """

  @link "app-server-control/app-server-control.sock"
  # A Mac takes no longer one, and other systems a few bytes more.
  @longest_path 103
  @connect_ms 5_000
  @send_ms 5_000
  @most_bytes 32 * 1_024 * 1_024

  @typedoc "`held` is how much of a message that is not whole yet has come."
  @type t :: %{
          conn: Mint.HTTP.t(),
          ref: reference(),
          websocket: Mint.WebSocket.t() | nil,
          status: integer() | nil,
          held: non_neg_integer(),
          most: pos_integer()
        }

  @doc """
  The socket of the server whose Codex home is `dir`, `:none` where there is none, as when
  no terminal has started one. A test can say whose a file is (`:stat`).
  """
  @spec find(String.t(), keyword()) ::
          {:ok, String.t()} | :none | {:error, :not_the_owners | :path_too_long | File.posix()}
  def find(dir, opts \\ []) when is_binary(dir) and is_list(opts) do
    link = Path.join(dir, @link)
    stat = Keyword.get(opts, :stat, &File.stat/1)

    with {:ok, path} <- target(link),
         {:ok, %{uid: uid}} <- stat.(path),
         {:ok, %{uid: owner}} <- stat.(dir) do
      cond do
        uid != owner -> {:error, :not_the_owners}
        byte_size(path) > @longest_path -> {:error, :path_too_long}
        true -> {:ok, path}
      end
    else
      {:error, gone} when gone in [:enoent, :enotdir] -> :none
      {:error, reason} -> {:error, reason}
    end
  end

  defp target(link) do
    case File.read_link(link) do
      {:ok, path} -> {:ok, Path.expand(path, Path.dirname(link))}
      {:error, :einval} -> {:ok, link}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Connects to the socket at `path` and asks for the WebSocket, whose first word is
  `:upgraded` from `stream/2`. `:none` where nobody listens: a server that was killed leaves
  its socket behind. `:most_bytes` is the longest message that is taken.
  """
  @spec open(String.t(), keyword()) :: {:ok, t()} | :none | {:error, term()}
  def open(path, opts \\ []) when is_binary(path) and is_list(opts) do
    limits = [timeout: @connect_ms, send_timeout: @send_ms, send_timeout_close: true]
    options = [hostname: "localhost", protocols: [:http1], transport_opts: limits]

    case Mint.HTTP.connect(:http, {:local, path}, 0, options) do
      {:ok, conn} -> upgrade(conn, Keyword.get(opts, :most_bytes, @most_bytes))
      {:error, error} -> unreachable(cause(error))
    end
  end

  defp unreachable(reason) when reason in [:econnrefused, :enoent], do: :none
  defp unreachable(reason), do: {:error, reason}

  # Mint would name the port too, which a socket of this kind has none of.
  defp upgrade(conn, most) do
    case Mint.WebSocket.upgrade(:ws, conn, "/", [{"host", "localhost"}]) do
      {:ok, conn, ref} ->
        {:ok, %{conn: conn, ref: ref, websocket: nil, status: nil, held: 0, most: most}}

      {:error, conn, error} ->
        {:ok, _closed} = Mint.HTTP.close(conn)
        {:error, cause(error)}
    end
  end

  @doc """
  What `message` of this process's says of the connection: the texts that came with it,
  after `:upgraded` where the server took the WebSocket just now, and why it is over where
  it is. `:unknown` for a message of something else.
  """
  @spec stream(t(), term()) ::
          {:ok, t(), [:upgraded | String.t()]}
          | {:down, term(), [:upgraded | String.t()]}
          | :unknown
  def stream(socket, message) do
    case Mint.WebSocket.stream(socket.conn, message) do
      {:ok, conn, parts} -> read(parts, %{socket | conn: conn}, [])
      {:error, conn, error, parts} -> ended(parts, %{socket | conn: conn}, cause(error))
      :unknown -> :unknown
    end
  end

  # What came before the end still counts.
  defp ended(parts, socket, reason) do
    case read(parts, socket, []) do
      {:ok, _socket, said} -> {:down, reason, said}
      down -> down
    end
  end

  defp read([], socket, said), do: {:ok, socket, Enum.reverse(said)}

  defp read([part | parts], socket, said) do
    case part(part, socket) do
      {:ok, socket, more} -> read(parts, socket, Enum.reverse(more, said))
      {:down, reason, more} -> {:down, reason, Enum.reverse(said, more)}
    end
  end

  defp part({:status, _ref, status}, socket), do: {:ok, %{socket | status: status}, []}

  defp part({:headers, ref, headers}, socket) do
    case Mint.WebSocket.new(socket.conn, ref, socket.status, headers) do
      {:ok, conn, websocket} -> {:ok, %{socket | conn: conn, websocket: websocket}, [:upgraded]}
      {:error, _conn, _refused} -> {:down, {:upgrade_refused, socket.status}, []}
    end
  end

  defp part({:data, _ref, data}, %{websocket: %{}} = socket) do
    held = socket.held + byte_size(data)
    if held > socket.most, do: {:down, :too_large, []}, else: decoded(socket, data, held)
  end

  defp part(_other, socket), do: {:ok, socket, []}

  defp decoded(socket, data, held) do
    case Mint.WebSocket.decode(socket.websocket, data) do
      {:ok, websocket, frames} ->
        whole? = Enum.any?(frames, &match?({:text, _}, &1))
        held = if whole?, do: 0, else: held
        frames(frames, %{socket | websocket: websocket, held: held}, [])

      {:error, _websocket, _reason} ->
        {:down, :not_a_websocket, []}
    end
  end

  defp frames([], socket, said), do: {:ok, socket, Enum.reverse(said)}
  defp frames([{:text, text} | more], socket, said), do: frames(more, socket, [text | said])
  defp frames([{:pong, _} | more], socket, said), do: frames(more, socket, said)

  defp frames([{:ping, data} | more], socket, said) do
    case write(socket, {:pong, data}) do
      {:ok, socket} -> frames(more, socket, said)
      {:error, reason} -> {:down, reason, Enum.reverse(said)}
    end
  end

  defp frames([{:close, _code, _why} | _more], _socket, said),
    do: {:down, :closed, Enum.reverse(said)}

  defp frames(_unknown, _socket, said), do: {:down, :not_a_websocket, Enum.reverse(said)}

  @doc "Sends `message` as one text."
  @spec send_json(t(), map()) :: {:ok, t()} | {:error, term()}
  def send_json(socket, message) when is_map(message),
    do: write(socket, {:text, Jason.encode!(message)})

  defp write(socket, frame) do
    with {:ok, websocket, data} <- Mint.WebSocket.encode(socket.websocket, frame),
         {:ok, conn} <- Mint.WebSocket.stream_request_body(socket.conn, socket.ref, data) do
      {:ok, %{socket | websocket: websocket, conn: conn}}
    else
      {:error, _websocket_or_conn, error} -> {:error, cause(error)}
    end
  end

  @doc "Lets go of the server, which is told so where it still listens."
  @spec close(t()) :: :ok
  def close(socket) do
    _told_or_gone = if socket.websocket, do: write(socket, :close)
    {:ok, _closed} = Mint.HTTP.close(socket.conn)
    :ok
  end

  defp cause(%{reason: reason}), do: reason
  defp cause(reason), do: reason
end
