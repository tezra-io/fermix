defmodule FermixCore.Coding.SessionToolsTest do
  @moduledoc """
  What a session's agent is told by the two tools it reaches other sessions
  with: the list, what comes of a message, and why one is refused.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.SessionTools
  alias FermixTestSupport.CodingPeers
  alias FermixTestSupport.TelemetryCapture
  import FermixTestSupport.CodingPeers

  setup do
    ctx = CodingPeers.start!()
    registry = :"code_tools_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, Activity.messages_key(), nil)
    {:ok, _} = Registry.register(registry, {:index, "home1", "owner"}, "app")

    scope = %{
      client: :phone,
      device: "phone",
      actor: "phone",
      epoch: 1,
      binding_revision: 7,
      store: ctx.store,
      opts: [registry: registry]
    }

    ctx = Map.put(ctx, :scope, Map.merge(ctx.source, scope))
    Map.put(ctx, :turn, running(ctx, ctx.apples))
  end

  defp caller(ctx, over \\ false) do
    %{scope: ctx.scope, task_id: ctx.apples, turn_id: ctx.turn.turn_id, agent: "claude"}
    |> Map.put(:over, over)
  end

  defp write(ctx, to, text, reply \\ false) do
    arguments = %{"session" => to, "message" => text, "reply" => reply}
    SessionTools.call(caller(ctx), "message_session", arguments)
  end

  defp listed(ctx, arguments) do
    assert {text, false} = SessionTools.call(caller(ctx), "list_sessions", arguments)
    Jason.decode!(text)
  end

  test "both tools say what they take, in the schema a CLI hands its model" do
    assert SessionTools.server() == "fermix_sessions"
    assert [list, message] = SessionTools.specs()
    assert %{name: "list_sessions", input_schema: %{"type" => "object"}} = list
    assert %{name: "message_session", input_schema: schema} = message
    assert schema["required"] == ["session", "message", "reply"]
    for spec <- [list, message], do: assert(spec.description != "")

    assert list.description =~
             "newest first: Antigravity, Claude Code and Codex sessions, running or not."
  end

  # A call lost on its way back can have been written, and is not sent twice.
  test "a call that came to no answer says what the agent may do next" do
    assert {lost, true} = SessionTools.failed("message_session", :outcome_unknown)
    assert lost =~ "Do not send it again"

    assert {"Nothing was done" <> _, true} =
             SessionTools.failed("list_sessions", :outcome_unknown)

    assert {over, true} = SessionTools.failed("message_session", :inactive)
    assert over =~ "stopping or over"
  end

  describe "list_sessions" do
    test "tells of the other sessions what an agent needs to choose one", ctx do
      git = %{branch: "calm-water", commit: "abc1234", changed: 0, worktree: nil}
      catalog(ctx, {:git, ctx.source, ctx.boats, git})
      running(ctx, ctx.boats)
      assert %{"sessions" => [boats, ropes]} = page = listed(ctx, %{})
      refute Map.has_key?(page, "more")

      assert %{
               "title" => "Paint the boats",
               "agent" => "claude",
               "folder" => "harbour",
               "branch" => "calm-water",
               "state" => "working",
               "last_worked" => _
             } = boats

      assert boats["session"] == ctx.boats
      refute Map.has_key?(boats, "project")
      assert %{"title" => "Splice the ropes", "state" => "idle"} = ropes
      refute Map.has_key?(ropes, "branch")
    end

    test "says how many more there are, and how to see them", ctx do
      assert %{"sessions" => [_], "more" => more} = listed(ctx, %{"limit" => 1})
      assert more =~ "1 more"

      assert %{"sessions" => [%{"title" => "Splice the ropes"}]} =
               listed(ctx, %{"query" => "rope"})
    end

    test "refuses what it cannot read, in words", ctx do
      for arguments <- [%{"limit" => 0}, %{"limit" => 51}, %{"query" => 7}, "words"] do
        assert {"Nothing was done. " <> _, true} =
                 SessionTools.call(caller(ctx), "list_sessions", arguments)
      end
    end
  end

  describe "message_session" do
    test "says that the session starts on it, and has it delivered", ctx do
      assert {text, false} = write(ctx, ctx.boats, "Is the hull done?")
      assert text =~ "Paint the boats"
      assert text =~ ctx.boats
      assert text =~ "starts on it now"
      refute text =~ "answer"
      assert_received :look
      refute_received {:coding_index, _}
      assert {:ok, %{binding: binding}} = message(ctx, {:next, ctx.boats})
      assert %{"via" => "link", "client" => "phone", "binding_revision" => 7} = binding
    end

    test "says how the answer comes when one is wanted, and shows the wait on the row", ctx do
      assert {text, false} = write(ctx, "Paint the boats", "Is the hull done?", true)
      assert text =~ "as your next message"
      assert text =~ "end your turn"
      assert_received :look
      assert_received {:coding_index, _}
    end

    # The list is read once before the refusal, so a terminal closed a moment
    # ago keeps no message out.
    test "looks once at who has the session open before it refuses, and sends to one let go",
         ctx do
      seen(ctx, "boats", %{title: "Paint the boats", holder: "external", quiet: true})
      test = self()
      held = [%{"sessionId" => "boats", "pid" => 99, "status" => "idle"}]

      answering = fn list ->
        holds = fn "claude", _opts ->
          send(test, :listed)
          with {:ok, entries} <- list, do: {:ok, ClaudeHost.holds(entries)}
        end

        put_in(ctx.scope.opts[:holds], holds)
      end

      for list <- [{:ok, held}, {:error, :agent_list_unavailable}] do
        assert {text, true} = write(answering.(list), ctx.boats, "Is the hull done?")

        assert text ==
                 "Nothing was sent: that session is open in another app, such as a terminal."

        assert_received :listed
        refute_received :listed
      end

      assert {text, false} = write(answering.({:ok, []}), ctx.boats, "Is the hull done?")
      assert text =~ "starts on it now"
      assert_received :listed
      refute_received :listed
    end

    # So is any harness that can be asked, and about its own session alone.
    test "looks once at who has the session of a third harness open too", ctx do
      pencil = %{ctx.source | vendor: "pencil"}
      catalog(ctx, {:activate, pencil})
      place = %{cwd: ctx.harbour, root: ctx.harbour, folder_id: "harbour"}
      map = %{title: "Draw the map", agent: "pencil", holder: "external"}
      seen(%{ctx | source: pencil}, "map", Map.merge(place, map))
      test = self()

      for {held, said} <- [{%{"map" => :quiet}, "open in another app"}, {%{}, "starts on it now"}] do
        holds = fn -> send(test, :asked) && {:ok, %{held: held, processes: []}} end

        opts =
          Keyword.put(Keyword.delete(ctx.scope.opts, :holds), :vendor_opts, pencil_holds: holds)

        assert {text, _refused} =
                 write(put_in(ctx.scope.opts, opts), "Draw the map", "Is it done?")

        assert text =~ said
        assert_received :asked
        refute_received :asked
      end
    end

    # No look would say that it is free, so none is asked for and nothing waits for it.
    test "sends nothing to a session that may be open elsewhere, and lists it as one", ctx do
      chalk = %{ctx.source | vendor: "chalk"}
      catalog(ctx, {:activate, chalk})
      place = %{cwd: ctx.harbour, root: ctx.harbour, folder_id: "harbour"}
      board = %{title: "Clean the board", agent: "chalk", holder: "idle", source: "listed"}
      seen(%{ctx | source: chalk}, "board", Map.merge(place, board))
      ctx = put_in(ctx.scope.opts[:holds], fn _harness, _opts -> flunk("asked") end)

      assert {text, true} = write(ctx, "Clean the board", "Is it clean?")
      assert text =~ "started outside Fermix and may still be open in another app"
      assert message(ctx, :due) == {:ok, []}
      %{"sessions" => sessions} = listed(ctx, %{"query" => "board"})
      assert [%{"state" => state}] = sessions
      assert state == "may be open in another app, so it takes no message"
    end

    # Codex's locks are looked at every few seconds, and Claude Code may not even
    # be installed.
    test "asks Claude Code nothing of a Codex session another app has open", ctx do
      codex = %{ctx.source | vendor: "codex"}
      catalog(ctx, {:activate, codex})
      place = %{cwd: ctx.harbour, root: ctx.harbour, folder_id: "harbour"}
      oars = %{title: "Shape the oars", agent: "codex", holder: "external"}
      seen(%{ctx | source: codex}, "oars", Map.merge(place, oars))
      test = self()
      asked = fn _harness, _opts -> send(test, :listed) && {:ok, ClaudeHost.holds([])} end
      ctx = put_in(ctx.scope.opts[:holds], asked)
      assert {text, true} = write(ctx, "Shape the oars", "Are the oars done?")
      assert text =~ "open in another app"
      refute_received :listed
    end

    test "says that a session at work takes it in, and what another waits for", ctx do
      r = running(ctx, ctx.boats)
      assert {text, false} = write(ctx, ctx.boats, "Is the hull done?")
      assert text =~ "takes it in"
      # The two sessions share a folder, where both can work at once.
      assert {text, false} = write(ctx, ctx.ropes, "Are the ropes done?")
      assert text =~ "starts on it now"
      question = {:question, "q1", "digest", "worker"}
      {:ok, _} = operation(ctx, {:turn, {:transition, r, question}})
      assert {text, false} = write(ctx, ctx.boats, "And the mast?")
      assert text =~ "until the person answers"
    end

    test "says that the person stopped that session, which takes it once they go on there", ctx do
      r = running(ctx, ctx.boats)
      stop(ctx, r)
      settled(ctx, r, "interrupted", %{failure: "owner_stop"})
      assert {text, false} = write(ctx, ctx.boats, "Is the hull done?", true)
      assert text =~ "The person stopped that session"
      assert text =~ "when they go on there"
      assert text =~ "end your turn"
    end

    test "says how many more questions of that session wait, as one answers another", ctx do
      r = running(ctx, ctx.boats)

      for text <- ["Are the apples counted?", "And the pears?", "And the plums?"] do
        ask = %{to: ctx.apples, text: text, reply: true}
        {:ok, %{message_id: id}} = message(ctx, {:send, ctx.source, sender(r), ask})
        {:ok, :handed} = message(ctx, {:hand, id, ctx.turn.turn_id})
        {:ok, _} = message(ctx, {:read, id, ctx.turn.turn_id})
      end

      assert {text, false} = write(ctx, ctx.boats, "All forty.")
      assert text =~ "2 more of them wait for your answer"
      assert {text, false} = write(ctx, ctx.boats, "All ten.")
      assert text =~ "1 more of them waits for your answer"
      assert {text, false} = write(ctx, ctx.boats, "None.")
      assert text =~ "as the answer to the message it sent you"
      refute text =~ "more of them"
    end

    test "says that it went as the answer that session waits for", ctx do
      r = running(ctx, ctx.boats)
      ask = %{to: ctx.apples, text: "Are the apples counted?", reply: true}
      {:ok, %{message_id: id}} = message(ctx, {:send, ctx.source, sender(r), ask})
      {:ok, :handed} = message(ctx, {:hand, id, ctx.turn.turn_id})
      {:ok, _} = message(ctx, {:read, id, ctx.turn.turn_id})
      TelemetryCapture.attach([[:fermix, :code, :message]], :emitter)
      assert {text, false} = write(ctx, ctx.boats, "All forty.")
      assert text =~ "Paint the boats" and text =~ ctx.boats
      assert text =~ "as the answer to the message it sent you"
      refute text =~ "takes it in"
      # That session's row no longer names this one.
      assert_received :look
      assert_received {:coding_index, _}
      assert_received {:telemetry, _, _, %{message_id: ^id, state: "answered"}}
      assert_received {:telemetry, _, _, %{kind: "answer", state: "waiting"}}
    end

    test "says in one sentence why it sent nothing", ctx do
      seen(ctx, "gulls", %{title: "Count the gulls", cwd: "/x", root: "/x", folder_id: "beach"})

      for {to, text, words} <- [
            {"nowhere", "Hi", "no session"},
            {ctx.apples, "Hi", "itself"},
            {"Count the gulls", "Hi", "not approved"},
            {ctx.boats, " ", "empty"},
            {ctx.boats, String.duplicate("a", 32_769), "32 KB"}
          ] do
        assert {"Nothing was sent: " <> why, true} = write(ctx, to, text)
        assert why =~ words
      end

      catalog(ctx, {:update, ctx.source, archiving(ctx, ctx.ropes)})
      assert {"Nothing was sent: that session is archived.", true} = write(ctx, ctx.ropes, "Hi")
      seen(ctx, "boats", %{holder: "external", title: "Paint the boats", cwd: ctx.harbour})
      assert {why, true} = write(ctx, ctx.boats, "Hi")
      assert why =~ "open in another app"
      refute_received :look
    end

    defp archiving(ctx, id),
      do: %{"task_id" => id, "expected_rev" => open(ctx, id).revision, "archived" => true}

    test "names the sessions that share a title, with their IDs", ctx do
      seen(ctx, "ropes", listed_as("Paint the boats", ctx.harbour))
      assert {text, true} = write(ctx, "Paint the boats", "Hi")
      assert text =~ ctx.boats
      assert text =~ ctx.ropes
    end

    defp listed_as(title, dir),
      do: %{title: title, cwd: dir, root: dir, folder_id: Path.basename(dir)}

    test "has the session tell the owner after twenty messages in a row", ctx do
      :ok = deep(ctx, 20)
      assert {why, true} = write(ctx, ctx.boats, "Again?")
      assert why =~ "20 messages in a row"
      assert why =~ "Tell the person"
    end

    defp deep(ctx, depth) do
      {:ok, conn} = Exqlite.Sqlite3.open(ctx.path, mode: :readwrite)
      :ok = Exqlite.Sqlite3.execute(conn, "UPDATE coding_turns SET depth=#{depth}")
      Exqlite.Sqlite3.close(conn)
    end

    test "refuses arguments that are not a session, a text and a choice", ctx do
      for arguments <- [%{}, %{"session" => ctx.boats, "message" => "Hi"}, ["Hi"]] do
        assert {"Nothing was done. " <> _, true} =
                 SessionTools.call(caller(ctx), "message_session", arguments)
      end
    end

    test "says when Fermix cannot tell whether a message was written", ctx do
      gone = put_in(ctx.scope.store, faulty({:error, {:store_unavailable, :timeout}}))
      assert {text, true} = write(gone, ctx.boats, "Hi")
      assert text =~ "could not tell"
      gone = put_in(ctx.scope.store, faulty({:error, {:store_unavailable, :closed}}))
      assert {"Nothing was done: " <> _, true} = write(gone, ctx.boats, "Hi")
    end
  end

  test "a call after its turn's end does nothing, whoever notices first", ctx do
    hello = %{"session" => ctx.boats, "message" => "Hi", "reply" => false}

    for name <- ["list_sessions", "message_session"] do
      assert {why, true} = SessionTools.call(caller(ctx, true), name, hello)
      assert why =~ "this turn has yet to start, or is stopping or over"
    end

    settled(ctx, ctx.turn)
    assert {why, true} = write(ctx, ctx.boats, "Hi")
    assert why =~ "this turn has yet to start, or is stopping or over"
    assert SessionTools.call(caller(ctx), "delete_session", %{}) == :unknown
  end

  test "a call is one tool event and a message one point, with no word of either", ctx do
    TelemetryCapture.attach([[:fermix, :tool, :exec], [:fermix, :code, :message]], :emitter)
    write(ctx, ctx.boats, "a secret plan")
    assert_received {:telemetry, [:fermix, :code, :message], _, %{state: "waiting"} = point}
    assert_received {:telemetry, [:fermix, :tool, :exec], %{duration_ms: _}, event}
    assert %{tool: "message_session", success: true, agent: "harness:claude"} = event
    assert event.session_id == "harness_code_" <> ctx.turn.turn_id
    refute inspect({point, event}) =~ "secret"
    refute_received {:telemetry, _, _, _}
    write(ctx, "nowhere", "a secret plan")
    assert_received {:telemetry, [:fermix, :tool, :exec], _, %{success: false} = event}
    refute inspect(event) =~ "secret"
  end

  # A store that answers every call with `reply`.
  defp faulty(reply) do
    start_supervised!(Supervisor.child_spec({Task, fn -> answers(reply) end}, id: make_ref()))
  end

  defp answers(reply) do
    receive do
      {:"$gen_call", from, _op} -> GenServer.reply(from, reply)
    end

    answers(reply)
  end
end
