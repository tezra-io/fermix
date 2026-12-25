defmodule FermixCoding.CodexDoorTest do
  use ExUnit.Case, async: true
  alias FermixCoding.Codex

  @token "invented-token-0451"
  @url "http://127.0.0.1:49152/mcp"
  @door %{"server" => "fermix_sessions", "url" => @url, "token" => @token}
  @specimen %{
    "cwd" => "/checkout",
    "permissions" => %{
      "sandbox" => "workspace-write",
      "reviewer" => "user",
      "approval" => "on-request"
    },
    "model" => "chosen"
  }
  @opened %{
    "thread" => %{"id" => "thread-A", "status" => %{"type" => "idle"}},
    "model" => "chosen",
    "cwd" => "/checkout",
    "approvalPolicy" => "on-request",
    "approvalsReviewer" => "user",
    "modelProvider" => "openai",
    "sandbox" => %{"type" => "workspaceWrite", "networkAccess" => false, "writableRoots" => []}
  }
  @agent %{"id" => 1, "result" => %{"userAgent" => "fermix/0.180.0"}}

  # The state once Codex was asked to open the thread, and what it was asked.
  defp opening(open) do
    control = Map.merge(%{"type" => "open", "native_id" => nil}, open)
    assert {:ok, s, [{:write, hello}]} = Codex.control(Codex.new(@specimen), control)
    refute inspect(hello) =~ @token
    assert {:ok, s, [{:write, _initialized}, {:write, request}]} = Codex.native(s, @agent)
    {s, request}
  end

  defp bound(open) do
    {s, _request} = opening(open)

    assert {:ok, s, [{:event, %{"type" => "bound"}}]} =
             Codex.native(s, %{"id" => 2, "result" => @opened})

    s
  end

  defp running(s) do
    assert {:ok, s, [{:write, turn}]} = Codex.control(s, %{"type" => "send", "text" => "brief"})
    refute inspect(turn) =~ @token
    taken = %{"id" => turn["id"], "result" => %{"turn" => %{"id" => "turn-1"}}}
    assert {:ok, s, [{:event, %{"type" => "started"}}]} = Codex.native(s, taken)
    s
  end

  defp server(name, status, more \\ %{}) do
    params = Map.merge(%{"name" => name, "status" => status, "threadId" => "thread-A"}, more)
    %{"method" => "mcpServer/startupStatus/updated", "params" => params}
  end

  test "a thread started, resumed or forked with a door names Fermix's server and its key" do
    for {open, method} <- [
          {%{}, "thread/start"},
          {%{"native_id" => "thread-A"}, "thread/resume"},
          {%{"fork_of" => "thread-S"}, "thread/fork"}
        ] do
      {_s, request} = opening(Map.put(open, "door", @door))
      assert request["method"] == method

      assert request["params"]["config"] == %{
               "mcp_servers.fermix_sessions" => %{
                 "url" => @url,
                 "http_headers" => %{"Authorization" => "Bearer " <> @token},
                 "default_tools_approval_mode" => "approve",
                 "omit_tools_from" => ["deferred"]
               }
             }

      {_s, plain} = opening(open)
      refute Map.has_key?(plain["params"], "config")
      assert plain == %{request | "params" => Map.delete(request["params"], "config")}
    end
  end

  test "a door that is not whole opens nothing" do
    for wrong <- [
          %{},
          "door",
          Map.delete(@door, "token"),
          %{@door | "token" => ""},
          %{@door | "url" => nil},
          %{@door | "server" => "two.parts"},
          %{@door | "server" => ""}
        ],
        open <- [%{"native_id" => nil}, %{"native_id" => nil, "fork_of" => "thread-S"}] do
      control = Map.merge(open, %{"type" => "open", "door" => wrong})
      assert {:error, :invalid_control} = Codex.control(Codex.new(@specimen), control)
    end
  end

  test "the key is forgotten once the thread is open" do
    s = bound(%{"door" => @door})
    refute inspect(s, limit: :infinity, printable_limit: :infinity) =~ @token
  end

  # Codex can quote the settings it was given in the error it opens nothing
  # with. Its words are the owner's to read, and the key is nobody's.
  test "words that quote the key are withheld, and any other words are Codex's own" do
    {s, _request} = opening(%{"door" => @door})

    for {words, shown} <- [
          {"invalid header: Bearer #{@token}", nil},
          {"The invented account has no seat.", "The invented account has no seat."}
        ] do
      error = %{"code" => -32_603, "message" => words, "data" => %{"message" => words}}
      assert {:ok, %{stage: :done}, [{:event, event}]} = Codex.native(s, failed(error))
      assert event["code"] == "native_error"
      assert event["vendor_message"] == shown
      refute inspect(event) =~ @token
    end

    signed_out = %{"codexErrorInfo" => "unauthorized", "message" => "No #{@token}"}
    assert {:ok, _, [{:event, event}]} = Codex.native(s, failed(%{"data" => signed_out}))
    assert event == %{"type" => "error", "code" => "signed_out"}
  end

  defp failed(error), do: %{"id" => 2, "error" => error}

  test "a resume Codex refuses says so without its words" do
    {s, _request} = opening(%{"native_id" => "thread-A", "door" => @door})
    refused = failed(%{"code" => -32_600, "message" => "bad header Bearer #{@token}"})
    assert {:ok, _, [{:event, event}]} = Codex.native(s, refused)
    assert event == %{"type" => "error", "code" => "resume_unconfirmed"}
  end

  test "Codex failing to reach Fermix's server is told once, in Fermix's words, in any stage" do
    failure = server("fermix_sessions", "failed", %{"error" => "401 for Bearer #{@token}"})
    {opening, _request} = opening(%{"door" => @door})
    bound = bound(%{"door" => @door})

    for s <- [opening, bound, running(bound)],
        frame <- [failure, put_in(failure, ["params", "threadId"], nil)] do
      assert {:ok, told, [{:event, event}]} = Codex.native(s, frame)

      assert event == %{
               "type" => "tools_unavailable",
               "reason" => "Codex could not connect to Fermix's tools."
             }

      assert told.stage == s.stage
      assert {:ok, ^told, []} = Codex.native(told, frame)
    end
  end

  test "no other server, status or thread is Fermix's to tell of" do
    s = running(bound(%{"door" => @door}))

    for frame <- [
          server("owners_notes", "failed", %{"error" => "refused"}),
          server("fermix_sessions", "starting"),
          server("fermix_sessions", "ready"),
          server("fermix_sessions", "cancelled"),
          server("fermix_sessions", "failed", %{"threadId" => "thread-H"})
        ] do
      assert {:ok, ^s, []} = Codex.native(s, frame)
    end

    plain = running(bound(%{}))
    assert {:ok, ^plain, []} = Codex.native(plain, server("fermix_sessions", "failed"))
  end

  # Anything a resting session says unloads it, and the next turn finds out.
  test "a thread at rest says nothing of a server that fails" do
    done = %{"threadId" => "thread-A", "turn" => %{"id" => "turn-1", "status" => "completed"}}

    assert {:ok, %{stage: :idle} = idle, [_result]} =
             bound(%{"door" => @door})
             |> running()
             |> Codex.native(%{"method" => "turn/completed", "params" => done})

    assert {:ok, ^idle, []} = Codex.native(idle, server("fermix_sessions", "failed"))
  end
end
