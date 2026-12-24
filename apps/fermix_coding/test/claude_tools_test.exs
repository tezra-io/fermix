defmodule FermixCoding.ClaudeToolsTest do
  use ExUnit.Case, async: true
  alias FermixCoding.Claude
  alias FermixCoding.Driver

  @schema %{"type" => "object", "properties" => %{"words" => %{"type" => "string"}}}
  @offer %{
    "server" => "fermix_sessions",
    "tools" => [
      %{"name" => "list_sessions", "description" => "Finds.", "input_schema" => @schema},
      %{"name" => "message_session", "description" => "Sends.", "input_schema" => @schema}
    ]
  }

  # A session opened with `tools`, `initialize` written and unanswered.
  defp opening(tools \\ @offer) do
    id = Driver.uuid()
    s = Claude.new(%{"session_id" => id, "cwd" => "/project"})
    open = %{"type" => "open", "native_id" => nil, "tools" => tools}
    assert {:ok, s, [{:write, init}]} = Claude.control(s, open)
    {s, id, init}
  end

  defp bound({s, id, init}) do
    answer = %{
      "type" => "control_response",
      "response" => %{
        "subtype" => "success",
        "request_id" => init["request_id"],
        "response" => %{
          "claude_code_version" => "2.1.358",
          "current_permission_mode" => "default"
        }
      }
    }

    assert {:ok, s, [{:event, %{"type" => "bound"}}]} = Claude.native(s, answer)
    {s, id}
  end

  defp sent({s, id}) do
    assert {:ok, s, [{:write, _user}]} = Claude.control(s, %{"type" => "send", "text" => "Go"})
    {s, id}
  end

  defp running do
    {s, id} = sent(bound(opening()))
    assert {:ok, s, [{:event, %{"type" => "started"}}]} = Claude.native(s, turn(id))
    {s, id}
  end

  defp turn(id, extra \\ %{}) do
    Map.merge(
      %{
        "type" => "system",
        "subtype" => "init",
        "cwd" => "/project",
        "session_id" => id,
        "permissionMode" => "default",
        "model" => "actual"
      },
      extra
    )
  end

  defp ended(id) do
    %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "session_id" => id,
      "queued_turn_count" => 0,
      "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
    }
  end

  # The result that ends a turn with nothing waiting: Claude Code answers each
  # time it is told to refuse other sessions' messages, and the second ends it.
  defp over(s, result) do
    Enum.reduce(1..2, Claude.native(s, result), fn _, told ->
      assert {:ok, %{stage: :closing} = s, [{:write, %{"request_id" => key}}]} = told
      answer = %{"subtype" => "success", "request_id" => key}
      Claude.native(s, %{"type" => "control_response", "response" => answer})
    end)
  end

  defp rpc(key, message, server \\ "fermix_sessions") do
    %{
      "type" => "control_request",
      "request_id" => key,
      "request" => %{
        "subtype" => "mcp_message",
        "server_name" => server,
        "message" => Map.put(message, "jsonrpc", "2.0")
      }
    }
  end

  defp call(key, n, name \\ "list_sessions", arguments \\ %{"words" => "engine"}) do
    rpc(key, %{
      "id" => n,
      "method" => "tools/call",
      "params" => %{
        "name" => name,
        "arguments" => arguments,
        "_meta" => %{"claudecode/toolUseId" => "use-#{n}"}
      }
    })
  end

  # What the CLI reads back for the request `key`: its one answer, unwrapped.
  defp answer(packet, key) do
    assert %{
             "type" => "control_response",
             "response" => %{
               "subtype" => "success",
               "request_id" => ^key,
               "response" => %{"mcp_response" => %{"jsonrpc" => "2.0"} = message}
             }
           } = packet

    Map.delete(message, "jsonrpc")
  end

  defp told(s, key, message) do
    assert {:ok, ^s, [{:write, packet}]} = Claude.native(s, rpc(key, message))
    answer(packet, key)
  end

  defp may_use(key, tool, server \\ %{"name" => "fermix_sessions", "source" => "sdk"}) do
    %{
      "type" => "control_request",
      "request_id" => key,
      "request" => %{
        "subtype" => "can_use_tool",
        "tool_name" => tool,
        "tool_use_id" => "use-" <> key,
        "mcp_server" => server,
        "input" => %{"words" => "engine"}
      }
    }
  end

  test "a session opened with tools names their server, and one opened without names none" do
    {_s, _id, init} = opening()
    assert init["request"] == %{"subtype" => "initialize", "sdkMcpServers" => ["fermix_sessions"]}

    s = Claude.new(%{"session_id" => Driver.uuid(), "cwd" => "/project"})
    open = %{"type" => "open", "native_id" => nil}
    assert {:ok, s, [{:write, plain}]} = Claude.control(s, open)
    assert plain["request"] == %{"subtype" => "initialize"}
    # Nothing was offered, so nothing asks for it.
    assert {:error, :unsupported_decision} = Claude.native(s, rpc("m", %{"method" => "ping"}))
  end

  test "tools that are not whole open no session" do
    s = Claude.new(%{"session_id" => Driver.uuid(), "cwd" => "/project"})

    for bad <- [
          %{"server" => "fermix_sessions"},
          %{@offer | "server" => ""},
          %{@offer | "tools" => []},
          %{@offer | "tools" => [%{"name" => "list_sessions", "description" => "Finds."}]}
        ] do
      open = %{"type" => "open", "native_id" => nil, "tools" => bad}
      assert {:error, :invalid_control} = Claude.control(s, open)
    end
  end

  test "the tool server answers whatever stage the session is in" do
    {opening, _, _} = first = opening()
    {bound, _} = second = bound(first)
    {sent, id} = sent(second)
    assert {:ok, running, _} = Claude.native(sent, turn(id))
    assert {:ok, idle, _} = over(running, ended(id))

    assert Enum.map([opening, bound, sent, running, idle], & &1.stage) ==
             [:opening, :bound, :sent, :running, :idle]

    for s <- [opening, bound, sent, running, idle] do
      asked = %{"protocolVersion" => "2025-11-25", "capabilities" => %{}}

      assert %{"id" => 0, "result" => made} =
               told(s, "a", %{"id" => 0, "method" => "initialize", "params" => asked})

      assert %{"protocolVersion" => "2025-11-25", "capabilities" => %{"tools" => %{}}} = made
      assert %{"name" => "fermix_sessions", "version" => version} = made["serverInfo"]
      assert is_binary(version) and version != ""

      # A notification has no ID, and still waits for its request's answer.
      assert told(s, "b", %{"method" => "notifications/initialized"}) ==
               %{"id" => 0, "result" => %{}}

      assert told(s, "c", %{"id" => 1, "method" => "ping"}) == %{"id" => 1, "result" => %{}}

      assert told(s, "d", %{"id" => 2, "method" => "tools/list"}) == %{
               "id" => 2,
               "result" => %{
                 "tools" => [
                   %{
                     "name" => "list_sessions",
                     "description" => "Finds.",
                     "inputSchema" => @schema
                   },
                   %{
                     "name" => "message_session",
                     "description" => "Sends.",
                     "inputSchema" => @schema
                   }
                 ]
               }
             }

      assert %{"id" => 3, "error" => %{"code" => -32_601, "message" => _}} =
               told(s, "e", %{"id" => 3, "method" => "resources/list"})
    end
  end

  test "a call goes to the engine and its answer back to the call" do
    {s, _id} = running()

    assert {:ok, s, [{:event, event}]} = Claude.native(s, call("k1", 7))

    assert %{
             "type" => "tool_call",
             "ref" => ref,
             "name" => "list_sessions",
             "arguments" => %{"words" => "engine"}
           } = event

    # The reference is Fermix's own, never one Claude Code chose.
    assert is_binary(ref) and ref not in ["k1", "7", "use-7"]

    answered = %{
      "type" => "tool_answer",
      "ref" => ref,
      "text" => "One session.",
      "error" => false
    }

    assert {:ok, s, [{:write, packet}]} = Claude.control(s, answered)

    assert answer(packet, "k1") == %{
             "id" => 7,
             "result" => %{
               "content" => [%{"type" => "text", "text" => "One session."}],
               "isError" => false
             }
           }

    # It answers once.
    assert {:ok, ^s, []} = Claude.control(s, answered)

    assert {:ok, s, [{:event, %{"ref" => ref}}]} =
             Claude.native(s, call("k2", 8, "message_session"))

    refused = %{"type" => "tool_answer", "ref" => ref, "text" => "Archived.", "error" => true}
    assert {:ok, _, [{:write, packet}]} = Claude.control(s, refused)
    assert %{"result" => %{"isError" => true}} = answer(packet, "k2")
  end

  test "a call for a tool that was not offered, or with no arguments to read, is refused" do
    {s, _id} = running()

    assert {:ok, ^s, [{:write, packet}]} = Claude.native(s, call("k", 1, "delete_session"))
    assert %{"error" => %{"code" => -32_602}} = answer(packet, "k")
    assert {:ok, ^s, [{:write, packet}]} = Claude.native(s, call("k", 1, "list_sessions", "all"))
    assert %{"error" => %{"code" => -32_602}} = answer(packet, "k")

    # A call with no arguments at all asks with none.
    bare =
      rpc("k", %{"id" => 1, "method" => "tools/call", "params" => %{"name" => "list_sessions"}})

    assert {:ok, _, [{:event, %{"arguments" => %{}}}]} = Claude.native(s, bare)
  end

  test "arguments too large for a message are refused here" do
    {s, _id} = running()
    large = %{"words" => String.duplicate("a", 200_000)}
    assert {:ok, ^s, [{:write, packet}]} = Claude.native(s, call("k", 1, "list_sessions", large))
    assert %{"result" => %{"isError" => true}} = answer(packet, "k")
  end

  test "eight calls wait at once, and a ninth is told so" do
    {s, _id} = running()

    s =
      Enum.reduce(1..8, s, fn n, s ->
        assert {:ok, s, [{:event, %{"type" => "tool_call"}}]} = Claude.native(s, call("k#{n}", n))
        s
      end)

    assert {:ok, ^s, [{:write, packet}]} = Claude.native(s, call("k9", 9))

    assert %{"id" => 9, "result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
             answer(packet, "k9")

    assert text =~ "at once"

    assert {:ok, s, []} =
             Claude.native(s, %{"type" => "control_cancel_request", "request_id" => "k3"})

    assert {:ok, _, [{:event, %{"type" => "tool_call"}}]} = Claude.native(s, call("k9", 9))
  end

  test "a call withdrawn, or whose step has its result, takes no answer" do
    for gone <- [
          fn _id -> %{"type" => "control_cancel_request", "request_id" => "k1"} end,
          fn id ->
            block = %{"type" => "tool_result", "tool_use_id" => "use-1", "content" => "late"}
            %{"type" => "user", "session_id" => id, "message" => %{"content" => [block]}}
          end
        ] do
      {s, id} = running()
      assert {:ok, s, [{:event, %{"ref" => ref}}]} = Claude.native(s, call("k1", 1))
      assert {:ok, s, _shown} = Claude.native(s, gone.(id))
      assert {:ok, ^s, []} = Claude.control(s, tool_answer(ref))
    end
  end

  defp tool_answer(ref),
    do: %{"type" => "tool_answer", "ref" => ref, "text" => "Late.", "error" => false}

  test "a call still open when its turn ends or is stopped is forgotten" do
    {s, id} = running()
    assert {:ok, s, [{:event, %{"ref" => ref}}]} = Claude.native(s, call("k1", 1))
    assert {:ok, idle, _} = over(s, ended(id))
    assert {:ok, ^idle, []} = Claude.control(idle, tool_answer(ref))

    {s, _id} = running()
    assert {:ok, s, [{:event, %{"ref" => ref}}]} = Claude.native(s, call("k1", 1))
    assert {:ok, stopping, [{:write, _}]} = Claude.control(s, %{"type" => "interrupt"})
    assert {:ok, ^stopping, []} = Claude.control(stopping, tool_answer(ref))
    # A stop takes no new call either: the engine hears of none.
    assert {:ok, ^stopping, [{:write, packet}]} = Claude.native(stopping, call("k2", 2))
    assert %{"result" => %{"isError" => true}} = answer(packet, "k2")

    # A turn that failed takes none either.
    {s, id} = running()
    assert {:ok, s, [{:event, %{"ref" => ref}}]} = Claude.native(s, call("k1", 1))
    failed = Map.merge(ended(id), %{"subtype" => "error_during_execution", "is_error" => true})
    assert {:ok, %{stage: :done} = done, _} = Claude.native(s, failed)
    assert {:ok, ^done, []} = Claude.control(done, tool_answer(ref))
  end

  test "a call with no turn to belong to is refused, and one in Claude's own first turn is not" do
    {s, id} = bound(opening())
    assert {:ok, ^s, [{:write, packet}]} = Claude.native(s, call("k", 1))
    assert %{"result" => %{"isError" => true}} = answer(packet, "k")

    assert {:ok, own, []} = Claude.native(s, turn(id))
    assert {:ok, own, [{:event, %{"type" => "tool_call"}}]} = Claude.native(own, call("k", 1))
    assert {:ok, %{calls: calls}, []} = Claude.native(own, ended(id))
    assert calls == %{}
  end

  test "the tools Fermix offered run without a card, and nothing else does" do
    {s, _id} = running()

    for name <- ~w(list_sessions message_session) do
      asked = may_use("p", "mcp__fermix_sessions__" <> name)
      assert {:ok, ^s, [{:write, packet}]} = Claude.native(s, asked)

      assert packet == %{
               "type" => "control_response",
               "response" => %{
                 "subtype" => "success",
                 "request_id" => "p",
                 "response" => %{
                   "behavior" => "allow",
                   "updatedInput" => %{"words" => "engine"},
                   "toolUseID" => "use-p"
                 }
               }
             }
    end

    ours = "mcp__fermix_sessions__list_sessions"

    for asked <- [
          may_use("p", "mcp__fermix_sessions__delete_session"),
          may_use("p", "mcp__other__list_sessions"),
          may_use("p", ours, %{"name" => "fermix_sessions", "source" => "project"}),
          may_use("p", ours, %{"name" => "other", "source" => "sdk"}),
          may_use("p", ours, nil)
        ] do
      assert {:ok, _, [{:event, %{"choices" => [_ | _]}}]} = Claude.native(s, asked)
    end
  end

  test "a session whose CLI lists no such server says so once" do
    ours = %{"name" => "fermix_sessions", "status" => "connected"}
    {s, id} = sent(bound(opening()))
    listed = turn(id, %{"mcp_servers" => [ours]})
    assert {:ok, _, [{:event, %{"type" => "started"}}]} = Claude.native(s, listed)

    for servers <- [
          [],
          [%{"name" => "other", "status" => "connected"}],
          [%{ours | "status" => "failed"}]
        ] do
      frame = turn(id, %{"mcp_servers" => servers})

      assert {:ok, running, [{:event, %{"type" => "started"}}, {:event, unavailable}]} =
               Claude.native(s, frame)

      assert %{"type" => "tools_unavailable", "reason" => reason} = unavailable
      assert is_binary(reason) and not (reason =~ "\n")

      assert {:ok, idle, _} = over(running, ended(id))
      {again, id} = again(idle, id)
      assert {:ok, _, [{:event, %{"type" => "started"}}]} = Claude.native(again, frame |> as(id))
    end
  end

  defp again(idle, id) do
    assert {:ok, s, _writes} = Claude.control(idle, %{"type" => "send", "text" => "Again"})
    {s, id}
  end

  defp as(frame, id), do: %{frame | "session_id" => id}
end
