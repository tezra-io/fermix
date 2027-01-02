defmodule FermixTestSupport.CodexTerminals do
  @moduledoc """
  A stand-in for the server that the owner's Codex terminals share: a WebSocket on a Unix
  socket in a folder of the test's own, with the link to it in a Codex home as Codex puts
  one there. It says what the test says and hands the test everything it hears. It starts
  no Codex and reads no home of one.
  """
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 2, stop_supervised!: 1]

  alias FermixTestSupport.SafeRm

  # The bound on one exchange, on a busy runner.
  @arrival_ms 10_000
  @link "app-server-control/app-server-control.sock"

  defmodule Door do
    @moduledoc false
    @behaviour Plug

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, %{test: test, answer: answer}) do
      asked = %{path: conn.request_path, headers: conn.req_headers}
      send(test, {:codex_door, self(), asked})
      answered(conn, test, answer)
    end

    defp answered(conn, test, :taken) do
      connection = {FermixTestSupport.CodexTerminals.Connection, test, []}
      Plug.Conn.upgrade_adapter(conn, :websocket, connection)
    end

    defp answered(conn, _test, status) when is_integer(status),
      do: Plug.Conn.send_resp(conn, status, "")

    # Ends with the connection, which its client ends.
    defp answered(conn, _test, :never) do
      receive do
        {:EXIT, _from, _reason} -> Plug.Conn.send_resp(conn, 503, "")
      end
    end
  end

  defmodule Connection do
    @moduledoc false
    @behaviour WebSock

    @impl true
    def init(test) do
      send(test, {:codex_open, self()})
      {:ok, test}
    end

    @impl true
    def handle_in({text, opcode: :text}, test) do
      send(test, {:codex_heard, self(), Jason.decode!(text)})
      {:ok, test}
    end

    @impl true
    def handle_control({data, opcode: opcode}, test) do
      send(test, {:codex_control, self(), opcode, data})
      {:ok, test}
    end

    @impl true
    def handle_info({:push, frames}, test), do: {:push, frames, test}
    def handle_info(:hang_up, test), do: {:stop, :normal, test}
    def handle_info(_other, test), do: {:ok, test}

    @impl true
    def terminate(_reason, test) do
      send(test, {:codex_over, self()})
      :ok
    end
  end

  @doc """
  A Codex home with no server. The path of a socket has 103 bytes, and the one Codex names in
  its home takes 42 of them, so the home's own name stays at a few letters however many a run
  has made.
  """
  @spec home!() :: String.t()
  def home! do
    name = [:positive, :monotonic] |> System.unique_integer() |> Integer.to_string(36)
    home = Path.join(System.tmp_dir!(), "c" <> String.downcase(name))
    SafeRm.mark!(home)
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    home
  end

  @doc """
  Starts the server of `home`, and links to it there. `:answer` is `:taken`, the HTTP status
  that it refuses a WebSocket with, or `:never`.
  """
  @spec serve!(String.t(), keyword()) :: String.t()
  def serve!(home, opts \\ []) when is_binary(home) and is_list(opts) do
    path = Path.join(home, "s#{System.unique_integer([:positive])}")
    plug = {Door, %{test: self(), answer: Keyword.get(opts, :answer, :taken)}}

    options = [
      scheme: :http,
      ip: {:local, path},
      port: 0,
      plug: plug,
      startup_log: false,
      thousand_island_options: [shutdown_timeout: 10]
    ]

    _server = start_supervised!({Bandit, options}, id: __MODULE__)
    link!(home, path)
    path
  end

  @doc "Ends the server, as the last terminal's end does. Its link stays behind."
  @spec end!() :: :ok
  def end!, do: stop_supervised!(__MODULE__)

  @doc "Puts the link of `home` to `path`, whatever is there."
  @spec link!(String.t(), String.t()) :: :ok
  def link!(home, path) do
    link = Path.join(home, @link)
    File.mkdir_p!(Path.dirname(link))
    if match?({:ok, _}, File.lstat(link)), do: SafeRm.rm!(link)
    File.ln_s!(path, link)
  end

  @doc "The next connection that a client opened."
  @spec connection!() :: pid()
  def connection! do
    assert_receive {:codex_open, connection}, @arrival_ms
    connection
  end

  @doc "Says each of `messages`, in one go."
  @spec say(pid(), map() | [map()]) :: :ok
  def say(connection, messages) do
    push(connection, for(message <- List.wrap(messages), do: {:text, Jason.encode!(message)}))
  end

  @doc "Sends frames as they are."
  @spec push(pid(), [tuple()]) :: :ok
  def push(connection, frames) when is_pid(connection) and is_list(frames) do
    send(connection, {:push, frames})
    :ok
  end

  @spec hang_up(pid()) :: :ok
  def hang_up(connection) when is_pid(connection) do
    send(connection, :hang_up)
    :ok
  end

  @doc "Waits for the client to let go."
  @spec over!(pid()) :: :ok
  def over!(connection) do
    assert_receive {:codex_over, ^connection}, @arrival_ms
    :ok
  end

  @doc "The client's next call of `method`."
  @spec called!(pid(), String.t()) :: map()
  def called!(connection, method) do
    assert_receive {:codex_heard, ^connection, %{"method" => ^method} = called}, @arrival_ms
    called
  end

  @doc "Replies to the client's next call of `method`, and gives the call."
  @spec reply!(pid(), String.t(), map()) :: map()
  def reply!(connection, method, result) when is_map(result) do
    %{"id" => id} = called = called!(connection, method)
    :ok = say(connection, %{"id" => id, "result" => result})
    called
  end

  @doc "The client's answer to the request `id`."
  @spec answer!(pid(), term()) :: map()
  def answer!(connection, id) do
    assert_receive {:codex_heard, ^connection, %{"id" => ^id, "result" => result}}, @arrival_ms
    result
  end
end
