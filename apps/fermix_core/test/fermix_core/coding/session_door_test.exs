defmodule FermixCore.Coding.SessionDoorTest do
  @moduledoc """
  Where Codex calls the tools Fermix gives a session: who may ask, what the
  protocol answers, and that a key opens one session for as long as its live
  owner is there.
  """
  # async: false: one test reads the whole log for a key that must not be in it.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.SessionDoor
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixTestSupport.CodingPeers
  import FermixTestSupport.CodingPeers

  # The live owner of a session, as the door asks one for its turn.
  defmodule Owner do
    use GenServer

    def start_link({caller, opts}), do: GenServer.start_link(__MODULE__, {caller, opts})
    @impl true
    def init({caller, opts}), do: {:ok, {caller, SessionDoor.admit(opts)}}
    @impl true
    def handle_call(:door, _from, {_caller, door} = s), do: {:reply, door, s}
    def handle_call(:tool_turn, _from, {caller, _door} = s), do: {:reply, {:ok, caller}, s}
    def handle_call({:turn, caller}, _from, {_, door}), do: {:reply, :ok, {caller, door}}
  end

  setup do
    ctx = CodingPeers.start!()
    registry = :"code_door_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    opts = [registry: registry]

    scope = %{
      client: :phone,
      device: "phone",
      actor: "phone",
      epoch: 1,
      binding_revision: 7,
      store: ctx.store,
      opts: opts
    }

    ctx = Map.merge(ctx, %{scope: Map.merge(ctx.source, scope), opts: opts})
    Map.put(ctx, :turn, running(ctx, ctx.apples))
  end

  defp caller(ctx, over \\ false) do
    %{scope: ctx.scope, task_id: ctx.apples, turn_id: ctx.turn.turn_id, agent: "codex"}
    |> Map.put(:over, over)
  end

  # The door open, and a session's owner with its key.
  defp open(ctx) do
    server = start_supervised!({SessionDoor, [name: nil] ++ ctx.opts})
    assert SessionDoor.open(ctx.opts)
    owner = start_supervised!({Owner, {caller(ctx), ctx.opts}})
    {:ok, door} = GenServer.call(owner, :door)
    %{server: server, owner: owner, door: door, port: URI.parse(door.url).port}
  end

  defp key(door), do: {"authorization", "Bearer " <> door.token}

  defp rpc(open, method, params \\ %{}, id \\ 7) do
    message = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}
    {200, _, body} = ask(open, "POST", "/mcp", [key(open.door)], Jason.encode!(message))
    assert %{"jsonrpc" => "2.0", "id" => ^id} = answer = Jason.decode!(body)
    answer
  end

  # One request as its bytes, so a test chooses every header itself.
  defp ask(open, method, path, headers, body \\ "") do
    own = %{
      "host" => "127.0.0.1:#{open.port}",
      "content-type" => "application/json",
      "content-length" => "#{byte_size(body)}",
      "connection" => "close"
    }

    lines = for {k, v} <- Map.merge(own, Map.new(headers)), v, do: "#{k}: #{v}\r\n"
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, open.port, [:binary, active: false], 10_000)
    :ok = :gen_tcp.send(socket, ["#{method} #{path} HTTP/1.1\r\n", lines, "\r\n", body])
    [head, body] = socket |> read("") |> String.split("\r\n\r\n", parts: 2)
    ["HTTP/1.1 " <> <<status::binary-size(3)>> <> _ | headers] = String.split(head, "\r\n")
    {String.to_integer(status), Enum.map(headers, &String.downcase/1), body}
  end

  defp read(socket, read) do
    case :gen_tcp.recv(socket, 0, 10_000) do
      {:ok, more} -> read(socket, read <> more)
      {:error, :closed} -> read
    end
  end

  test "Codex lists the tools and calls one, as its own client does", ctx do
    open = open(ctx)
    assert %{server: "fermix_sessions", url: "http://127.0.0.1:" <> _, token: token} = open.door
    assert byte_size(Base.url_decode64!(token, padding: false)) == 32

    assert %{"result" => hello} = rpc(open, "initialize", %{"protocolVersion" => "2025-06-18"})

    assert %{
             "protocolVersion" => "2025-06-18",
             "capabilities" => %{"tools" => %{}},
             "serverInfo" => %{"name" => "fermix_sessions", "version" => _}
           } = hello

    noted = Jason.encode!(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"})
    assert {202, _, ""} = ask(open, "POST", "/mcp", [key(open.door)], noted)
    assert %{"result" => pong} = rpc(open, "ping")
    assert pong == %{}
    assert %{"result" => %{"tools" => [list, message, backlog]}} = rpc(open, "tools/list")
    assert %{"name" => "list_sessions", "inputSchema" => %{"type" => "object"}} = list
    assert %{"name" => "message_session", "description" => _} = message
    assert %{"name" => "project_backlog", "inputSchema" => %{"type" => "object"}} = backlog

    arguments = %{"session" => ctx.boats, "message" => "Is the hull done?", "reply" => false}
    call = %{"name" => "message_session", "arguments" => arguments}
    assert %{"result" => %{"isError" => false} = sent} = rpc(open, "tools/call", call, "c-1")
    assert [%{"type" => "text", "text" => text}] = sent["content"]
    assert text =~ "Paint the boats"
    assert {:ok, %{text: "Is the hull done?"}} = message(ctx, {:next, ctx.boats})
  end

  test "a refusal is the tool's own words, and a turn that is over sends nothing", ctx do
    open = open(ctx)
    arguments = %{"session" => "none", "message" => "Is it?", "reply" => false}
    call = %{"name" => "message_session", "arguments" => arguments}

    assert %{"result" => %{"isError" => true, "content" => [said]}} =
             rpc(open, "tools/call", call)

    assert said["text"] =~ "no session has that ID"
    :ok = GenServer.call(open.owner, {:turn, caller(ctx, true)})
    call = put_in(call["arguments"]["session"], ctx.boats)

    assert %{"result" => %{"isError" => true, "content" => [said]}} =
             rpc(open, "tools/call", call)

    assert said["text"] =~ "stopping or over"
    assert {:ok, nil} = message(ctx, {:next, ctx.boats})
  end

  test "what the protocol does not have here is an error of its own", ctx do
    open = open(ctx)
    assert %{"error" => %{"code" => -32_601}} = rpc(open, "resources/list")
    assert %{"error" => %{"code" => -32_602}} = rpc(open, "tools/call", %{"name" => "shell"})
    assert %{"error" => %{"code" => -32_602}} = rpc(open, "tools/call", %{})
    assert %{"error" => %{"code" => -32_602}} = rpc(open, "initialize", %{})

    for {body, code} <- [{"{", -32_700}, {"[]", -32_600}, {~s({"id":1}), -32_600}] do
      assert {400, _, answer} = ask(open, "POST", "/mcp", [key(open.door)], body)
      assert %{"error" => %{"code" => ^code}, "id" => nil} = Jason.decode!(answer)
    end
  end

  test "only a POST of its own size, to its own address, with a key it gave is heard", ctx do
    open = open(ctx)
    body = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"})
    given = key(open.door)
    assert {200, _, _} = ask(open, "POST", "/mcp", [given], body)
    assert {404, _, _} = ask(open, "POST", "/", [given], body)

    for method <- ~w(GET DELETE) do
      assert {405, headers, _} = ask(open, method, "/mcp", [given])
      assert "allow: post" in headers
    end

    for host <- ["localhost:#{open.port}", "example.org", "127.0.0.1:1"],
        do: assert({403, _, _} = ask(open, "POST", "/mcp", [given, {"host", host}], body))

    # A page can address this port itself, and its browser says that it is one.
    for origin <- ["http://127.0.0.1:#{open.port}", "https://example.org", "null"],
        {method, path} <- [{"POST", "/mcp"}, {"OPTIONS", "/mcp"}, {"GET", "/"}],
        do: assert({403, _, _} = ask(open, method, path, [given, {"origin", origin}], body))

    other = "Bearer " <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    for wrong <- [nil, "", "Bearer ", other, open.door.token, "Basic " <> open.door.token],
        do: assert({401, _, _} = ask(open, "POST", "/mcp", [{"authorization", wrong}], body))

    long =
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => String.duplicate("a", 131_072)})

    assert {413, _, _} = ask(open, "POST", "/mcp", [given], long)
    unsaid = [given, {"content-length", nil}, {"transfer-encoding", "chunked"}]
    assert {411, _, _} = ask(open, "POST", "/mcp", unsaid, "0\r\n\r\n")
  end

  test "a key dies with its session's owner", ctx do
    open = open(ctx)
    body = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"})
    ref = Process.monitor(open.owner)
    :ok = stop_supervised(Owner)
    assert_receive {:DOWN, ^ref, :process, _, _}
    assert {401, _, _} = ask(open, "POST", "/mcp", [key(open.door)], body)
  end

  test "a listener that dies comes back at the same address, and the keys still open", ctx do
    test = self()
    schedule = fn message, ms -> send(test, {:scheduled, message, ms}) end
    opts = [name: nil, schedule: schedule] ++ ctx.opts
    server = start_supervised!({SessionDoor, opts})
    assert SessionDoor.open(ctx.opts)
    owner = start_supervised!({Owner, {caller(ctx), ctx.opts}})
    {:ok, door} = GenServer.call(owner, :door)
    open = %{door: door, port: URI.parse(door.url).port}

    log =
      capture_log(fn ->
        :ok = Supervisor.stop(:sys.get_state(server).listener)
        assert_receive {:scheduled, retry, 1_000}
        refute SessionDoor.open(ctx.opts)
        assert :error = SessionDoor.admit(ctx.opts)
        send(server, retry)
        :sys.get_state(server)
      end)

    assert log =~ "127.0.0.1:#{open.port}"
    assert SessionDoor.open(ctx.opts)
    assert %{"result" => _} = rpc(open, "ping")
  end

  # Most computers run no Codex session, and none of them listens for one.
  test "nothing listens before a Codex session is to be opened", ctx do
    refute SessionDoor.open(ctx.opts)
    server = start_supervised!({SessionDoor, [name: nil] ++ ctx.opts})
    assert %{listener: nil, port: 0} = :sys.get_state(server)
    assert SessionDoor.admit(ctx.opts) == :error
    assert SessionDoor.open(ctx.opts)
    assert %{listener: listener, port: port} = :sys.get_state(server)
    assert {:ok, {{127, 0, 0, 1}, ^port}} = ThousandIsland.listener_info(listener)
    assert SessionDoor.open(ctx.opts)
    assert %{listener: ^listener} = :sys.get_state(server)
  end

  test "a door that starts again has the address the open sessions were given", ctx do
    open = open(ctx)
    :ok = stop_supervised(SessionDoor)
    refute SessionDoor.open(ctx.opts)
    start_supervised!({SessionDoor, [name: nil] ++ ctx.opts})
    assert %{"result" => _} = rpc(open, "ping")
  end

  # The key passes through both on its way to the CLI.
  test "a crash report of what carries a key names no word of it", ctx do
    said = {:input, make_ref(), ~s({"type":"open","door":{"token":"invented-key"}})}
    r = %{task_id: ctx.apples, turn_id: "turn-1"}

    live = %{
      r: r,
      c: %{agent: "codex"},
      prompt: "invented-key",
      steers: [%{text: "invented-key"}]
    }

    entry = %{spec: %{note: "invented-key"}, ref: make_ref(), from: said}
    manager = %{stage: :ready, generation: "g1", operations: %{"turn-1" => entry}}

    for {module, state, shown} <- [
          {Live, live, ["turn-1", ctx.apples, "codex"]},
          {Live, {:waiting, self(), make_ref()}, ["waiting"]},
          {WorkerManager, manager, ["ready", "g1", "turn-1"]}
        ] do
      report = inspect(module.format_status(%{state: state, message: said}))
      refute report =~ "invented-key"
      for word <- shown, do: assert(report =~ word)
    end
  end

  test "no log, state or registry holds a key", ctx do
    log =
      capture_log([level: :debug], fn ->
        open = open(ctx)
        rpc(open, "tools/list")
        rpc(open, "tools/call", %{"name" => "list_sessions"})
        ask(open, "POST", "/mcp", [key(open.door)], "{")
        send(self(), {:open, open})
      end)

    assert_received {:open, open}
    token = open.door.token
    refute log =~ token
    refute inspect(:sys.get_state(open.server), limit: :infinity) =~ token
    every = [{{:"$1", :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}]
    entries = Registry.select(ctx.opts[:registry], every)
    assert [_] = for({{:session_key, _}, _, _} = entry <- entries, do: entry)
    refute inspect(entries, limit: :infinity) =~ token
  end
end
