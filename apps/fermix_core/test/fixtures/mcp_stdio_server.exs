# A minimal MCP server over stdio for the tests of the real stdio MCP client
# (`AnubisStdioTest`, `StdioTransportTest`): the real Anubis client talks to it
# through a real OS process, so a library upgrade or a transport change is
# proven on the wire instead of through stubs.
#
#   elixir mcp_stdio_server.exs [PROTOCOL_VERSION] [MODE] [FILE]
#
# It answers `initialize` with PROTOCOL_VERSION (default 2025-11-25), so a test
# can stand in for an older server. Two tools: `echo` returns its text, and
# `refuse` answers with `isError: true` the way a child reports a failed call.
# MODE:
#
#   * `serve` (default): as above.
#   * `probe`: also `environment`, the variables it was started with as JSON,
#     and `cwd`, the folder it runs in.
#   * `crash`: writes 30 numbered lines to stderr and exits with status 3
#     before it reads anything.
#   * `silent`: reads its input and never answers.
#   * `held`: serves once FILE is there, as a first `uvx` or `npx -y` start
#     downloads its package before it reads anything. It exits with status 5
#     when FILE has not come in a minute.
#   * `reject`: answers `initialize` with an error, as a server that refuses
#     the handshake, and nothing else.
#   * `nameless`: answers `initialize` with a result that leaves out the
#     `serverInfo` the protocol requires, and nothing else.
#   * `chatty`: writes 400 numbered lines to stderr before it reads anything,
#     then serves, with one more tool, `finish`, which writes three last lines
#     to stderr and exits with status 4.
#
# Standard library only; it exits when stdin closes.

defmodule McpStdioFixture do
  @tools [
    %{
      "name" => "echo",
      "description" => "Returns the text it was given.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{"text" => %{"type" => "string"}},
        "required" => ["text"]
      }
    },
    %{
      "name" => "refuse",
      "description" => "Always reports a failed call.",
      "inputSchema" => %{"type" => "object", "properties" => %{}}
    }
  ]

  @probe_tools [
    %{
      "name" => "environment",
      "description" => "Returns the variables the server was started with.",
      "inputSchema" => %{"type" => "object", "properties" => %{}}
    },
    %{
      "name" => "cwd",
      "description" => "Returns the folder the server runs in.",
      "inputSchema" => %{"type" => "object", "properties" => %{}}
    }
  ]

  @finish_tool %{
    "name" => "finish",
    "description" => "Writes its last lines to stderr and exits.",
    "inputSchema" => %{"type" => "object", "properties" => %{}}
  }

  def run(_protocol_version, "crash") do
    Enum.each(1..30, &IO.puts(:stderr, "fixture stderr line #{&1}"))
    System.halt(3)
  end

  def run(_protocol_version, "silent") do
    :stdio |> IO.stream(:line) |> Stream.run()
  end

  def run(_protocol_version, "reject") do
    :stdio |> IO.stream(:line) |> Enum.each(&refuse_handshake/1)
  end

  def run(protocol_version, "nameless") do
    :stdio |> IO.stream(:line) |> Enum.each(&answer_handshake_nameless(&1, protocol_version))
  end

  def run(protocol_version, "chatty") do
    Enum.each(1..400, &IO.puts(:stderr, "fixture chatty line #{&1}"))
    serve(protocol_version, @tools ++ [@finish_tool])
  end

  def run(protocol_version, mode) do
    tools = if mode == "probe", do: @tools ++ @probe_tools, else: @tools
    serve(protocol_version, tools)
  end

  def run(protocol_version, "held", file) do
    wait_for(file, 1_200)
    serve(protocol_version, @tools)
  end

  defp wait_for(_file, 0), do: System.halt(5)

  defp wait_for(file, looks) do
    if not File.exists?(file) do
      Process.sleep(50)
      wait_for(file, looks - 1)
    end
  end

  defp serve(protocol_version, tools) do
    :stdio
    |> IO.stream(:line)
    |> Enum.each(&handle_line(&1, protocol_version, tools))
  end

  defp handle_line(line, protocol_version, tools) do
    case line |> String.trim() |> decode() do
      %{"id" => id, "method" => method} = message ->
        reply(id, answer(method, Map.get(message, "params", %{}), protocol_version, tools))

      _notification_or_blank ->
        :ok
    end
  end

  defp refuse_handshake(line) do
    case line |> String.trim() |> decode() do
      %{"id" => id, "method" => "initialize"} ->
        reply(id, {:error, %{"code" => -32_602, "message" => "Unsupported protocol version"}})

      _other ->
        :ok
    end
  end

  defp answer_handshake_nameless(line, protocol_version) do
    case line |> String.trim() |> decode() do
      %{"id" => id, "method" => "initialize"} ->
        reply(id, {:result, %{"protocolVersion" => protocol_version, "capabilities" => %{}}})

      _other ->
        :ok
    end
  end

  defp decode(""), do: nil
  defp decode(text), do: JSON.decode!(text)

  defp answer("initialize", _params, protocol_version, _tools) do
    {:result,
     %{
       "protocolVersion" => protocol_version,
       "capabilities" => %{"tools" => %{}},
       "serverInfo" => %{"name" => "fermix-stdio-fixture", "version" => "1.0.0"}
     }}
  end

  defp answer("ping", _params, _protocol_version, _tools), do: {:result, %{}}
  defp answer("tools/list", _params, _protocol_version, tools), do: {:result, %{"tools" => tools}}

  defp answer("tools/call", %{"name" => "echo", "arguments" => %{"text" => text}}, _version, _) do
    text_result("echo: " <> text)
  end

  defp answer("tools/call", %{"name" => "refuse"}, _protocol_version, _tools) do
    {:result,
     %{"isError" => true, "content" => [%{"type" => "text", "text" => "the fixture refused"}]}}
  end

  defp answer("tools/call", %{"name" => "environment"}, _protocol_version, _tools) do
    text_result(JSON.encode!(System.get_env()))
  end

  defp answer("tools/call", %{"name" => "finish"}, _protocol_version, _tools) do
    Enum.each(1..3, &IO.puts(:stderr, "fixture last words #{&1}"))
    System.halt(4)
  end

  defp answer("tools/call", %{"name" => "cwd"}, _protocol_version, _tools) do
    text_result(File.cwd!())
  end

  defp answer(method, _params, _protocol_version, _tools) do
    {:error, %{"code" => -32_601, "message" => "Method not found: " <> method}}
  end

  defp text_result(text), do: {:result, %{"content" => [%{"type" => "text", "text" => text}]}}

  defp reply(id, {kind, body}) do
    IO.puts(JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, Atom.to_string(kind) => body}))
  end
end

case System.argv() do
  [] -> McpStdioFixture.run("2025-11-25", "serve")
  [protocol_version] -> McpStdioFixture.run(protocol_version, "serve")
  [protocol_version, mode] -> McpStdioFixture.run(protocol_version, mode)
  [protocol_version, mode, file] -> McpStdioFixture.run(protocol_version, mode, file)
end
