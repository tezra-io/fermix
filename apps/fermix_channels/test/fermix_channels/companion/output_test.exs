defmodule FermixChannels.Companion.OutputTest do
  use ExUnit.Case, async: true

  alias FermixChannels.Companion.Output
  alias FermixCore.Capabilities.AccessGate
  alias FermixCore.Companion.Protocol
  alias FermixCore.SkillCuration.AppCard
  alias FermixCore.Tools.RequestDirectoryAccess

  # M106 §8, D12: a heal's proposal is the approval card every app draws: its
  # lines are its text, its detail apart, its routes the heal's id, its
  # lifetime its own. The shape is the one both wires already carry.
  test "a heal's proposal is an approval card routed by its heal's id" do
    spec = %{
      kind: :job_change,
      text: "the whole card\n\nReply /confirm to make this change, or /deny.",
      lines: [~s(Change job "Harbour tide table"?), ~s(- Schedule: "every 2 hours")],
      detail: "Details: each change in full\nSchedule now: every 1 hour",
      token: "jhl_0a1b2c3d4e5f6a7b",
      ttl_s: 604_800
    }

    card = Output.approval(spec)

    assert card == %{
             "t" => "approval",
             "approval_id" => Output.approval_id(:job_change, "jhl_0a1b2c3d4e5f6a7b"),
             "kind" => "job_change",
             "text" => ~s(Change job "Harbour tide table"?\n- Schedule: "every 2 hours"),
             "detail" => "Details: each change in full\nSchedule now: every 1 hour",
             "token" => "jhl_0a1b2c3d4e5f6a7b",
             "ttl_s" => 604_800,
             "approve_command" => "/confirm jhl_0a1b2c3d4e5f6a7b",
             "deny_command" => "/deny jhl_0a1b2c3d4e5f6a7b"
           }

    assert :ok = Protocol.validate_server_payload("approval", Map.delete(card, "t"))

    assert Output.approval_resolved(:job_change, "jhl_0a1b2c3d4e5f6a7b", :expired) == %{
             "t" => "approval_resolved",
             "approval_id" => card["approval_id"],
             "outcome" => "expired"
           }

    # It lives as long as it says: one with no lifetime is no card.
    assert_raise CaseClauseError, fn -> Output.approval(Map.delete(spec, :ttl_s)) end
  end

  # A skill proposal in the Fermix app (M106 §8; `SkillCuration.AppCard`): the
  # card every app draws, of kind `skill`, its routes the commands a chat's
  # buttons synthesize, its text a question that names the skill, and the
  # proposal its detail.
  test "a skill proposal is an approval card routed by the skills command" do
    summary = "Skill proposal: invoice_chase (new skill)\nWhy: You ask for this every Monday."
    spec = AppCard.spec(summary, "TOK12345")

    card = Output.approval(spec)

    assert card == %{
             "t" => "approval",
             "approval_id" => Output.approval_id(:skill, "TOK12345"),
             "kind" => "skill",
             "text" => "Add the skill invoice_chase?",
             "detail" => "Why: You ask for this every Monday.",
             "token" => "TOK12345",
             "ttl_s" => 15 * 86_400,
             "approve_command" => "/skills approve TOK12345",
             "deny_command" => "/skills deny TOK12345"
           }

    assert :ok = Protocol.validate_server_payload("approval", Map.delete(card, "t"))

    assert Output.approval_resolved(:skill, "TOK12345", :denied) == %{
             "t" => "approval_resolved",
             "approval_id" => card["approval_id"],
             "outcome" => "denied"
           }

    # It lives as long as it says: one with no lifetime is no card.
    assert_raise CaseClauseError, fn -> Output.approval(Map.delete(spec, :ttl_s)) end
  end

  # A question that offers Always allow (a job that signs in, M84) carries its
  # third answer as a route of its own, so an app draws it as a button, and
  # shows its lines, the question and one sentence on the third answer, never
  # the chat's line on how to type an answer.
  test "a question that offers Always allow carries its route and shows its lines" do
    spec = %{
      kind: :sandbox,
      text:
        ~s(Let the new job "tides" sign in?\n\nApprove with `/confirm TOK12345` ) <>
          "(expires in 60s). `/always TOK12345` approves and stops this question.",
      lines: [
        ~s(Let the new job "tides" sign in?),
        "Always allow, or /always, approves and stops this question."
      ],
      token: "TOK12345",
      actions: %{confirm: "Approve", deny: "Deny", always_allow: "Always allow"}
    }

    card = Output.approval(spec)

    assert card["always_command"] == "/always TOK12345"
    assert card["approve_command"] == "/confirm TOK12345"
    assert card["deny_command"] == "/deny TOK12345"

    assert card["text"] ==
             ~s(Let the new job "tides" sign in?\n\n) <>
               "Always allow, or /always, approves and stops this question."

    assert card["ttl_s"] == 60
    assert :ok = Protocol.validate_server_payload("approval", Map.delete(card, "t"))
  end

  test "a card that offers no Always allow carries no third route" do
    card =
      Output.approval(%{kind: :sandbox, text: "Allow access? /confirm TOKEN", token: "TOKEN"})

    refute Map.has_key?(card, "always_command")
    assert card["text"] == "Allow access?"

    # Its words are the two answers' alone: they name no third route.
    two = %{confirm: "Approve", deny: "Deny"}
    spec = %{kind: :sandbox, text: "Allow access?", token: "TOKEN", actions: two}
    refute Map.has_key?(Output.approval(spec), "always_command")
  end

  test "a third route is a route as the other two are, or the card is refused" do
    card =
      %{kind: :sandbox, text: "Allow?", token: "TOKEN"}
      |> Output.approval()
      |> Map.delete("t")

    assert :ok = Protocol.validate_server_payload("approval", card)

    for bad <- ["", 7, String.duplicate("a", 1_025)] do
      assert {:error, {:invalid_field, "always_command"}} =
               Protocol.validate_server_payload("approval", Map.put(card, "always_command", bad))
    end

    assert :ok =
             Protocol.validate_server_payload(
               "approval",
               Map.put(card, "always_command", "/always TOKEN")
             )
  end

  # An event header is capped, so the text a failure or a tool's result
  # becomes is cut to a bound, and never inside a code point.
  test "a turn's error message is bounded in bytes on a UTF-8 boundary" do
    event = Output.turn_error("turn-1", {:provider_error, String.duplicate("é", 2_000)})

    assert event["code"] == "turn_failed"
    assert byte_size(event["message"]) <= 512
    assert String.valid?(event["message"])
    assert Output.turn_error("turn-1", :cancelled)["message"] == "cancelled"
  end

  test "a tool event's detail is bounded in bytes on a UTF-8 boundary" do
    stop = Output.tool_event("turn-1", {:tool_finish, "shell", String.duplicate("日本", 1_000)})
    assert byte_size(stop["detail"]) <= 512
    assert String.valid?(stop["detail"])

    other = Output.tool_event("turn-1", {:tool_progress, String.duplicate("x", 5_000)})
    assert byte_size(other["detail"]) <= 512
  end

  # Companion protocol 6: a tool's start on the Mac's wire says what the step
  # is; the phone's start, the shared event, does not.
  test "a tool's start for the Mac carries its activity, the shared start none" do
    assert Output.tool_start("turn-1", "web_search", "Searching the web") == %{
             "t" => "tool_event",
             "turn_id" => "turn-1",
             "tool" => "web_search",
             "phase" => "start",
             "activity" => "Searching the web"
           }

    refute Map.has_key?(Output.tool_event("turn-1", {:tool_start, "web_search"}), "activity")
    assert_raise FunctionClauseError, fn -> Output.tool_start("turn-1", "web_search", "") end
  end

  # A reply's text_done says when its row was written: the row's own time, in
  # the form its history message gives it, never a clock read here.
  test "a reply's text_done carries its row's time, as its history message does" do
    row = %{
      server_seq: 14,
      role: "assistant",
      content: "Hello",
      created_at: ~U[2026-11-02 07:00:00.123456Z]
    }

    assert Output.text_done("turn-1", row, "Hello") == %{
             "t" => "text_done",
             "turn_id" => "turn-1",
             "server_seq" => 14,
             "text" => "Hello",
             "ts" => "2026-11-02T07:00:00.123456Z"
           }

    assert {:ok, %{"ts" => ts}} = Output.timeline_message(row)
    assert Output.text_done("turn-1", row, "Hello")["ts"] == ts
    assert :ok = Protocol.validate_server_payload("text_done", text_done_payload(row))
    assert_raise FunctionClauseError, fn -> Output.text_done("turn-1", 14, "Hello") end
  end

  test "a reasoning summary is trimmed and bounded in bytes on a UTF-8 boundary" do
    summary = "\n  **Weighing it**\n\n" <> String.duplicate("日本", 1_000)
    event = Output.reasoning("turn-1", summary)

    assert %{"t" => "reasoning", "turn_id" => "turn-1", "text" => text} = event
    assert String.starts_with?(text, "**Weighing it**")
    assert byte_size(text) <= Protocol.max_reasoning_bytes()
    assert byte_size(text) > Protocol.max_reasoning_bytes() - 4
    assert String.valid?(text)
    assert :ok = Protocol.validate_server_payload("reasoning", Map.delete(event, "t"))
  end

  # One message for a failure reason on every error path, the Mac's and the
  # phone's `error` and both wires' `turn_error`: a shallow inspection, cut to
  # the 512 bytes each wire allows (R4-3).
  test "a failure reason becomes one shallow, bounded message on every error path" do
    many = Enum.to_list(1..100)
    assert Output.error_message(many) == "[1, 2, 3, 4, 5, ...]"
    assert Output.turn_error("turn-1", many)["message"] == Output.error_message(many)

    long = {:provider_error, String.duplicate("é", 2_000)}
    assert byte_size(Output.error_message(long)) <= 512
    assert String.valid?(Output.error_message(long))
    assert Output.error_message(:disk_io) == ":disk_io"
  end

  # One builder for the `row` event, in the phone's shape; `Companion.Fanout`
  # projects it to the Mac's fields (R4-4).
  test "a row is announced as the history message a phone renders" do
    row = %{
      server_seq: 8,
      role: "assistant",
      content: "the answer",
      kind: "text",
      client_msg_id: nil,
      in_reply_to: "phone-1",
      media_refs: [],
      metadata: %{"turn_id" => "turn-1", "stale" => nil},
      link_previews: [],
      created_at: ~U[2026-09-27 09:00:00Z]
    }

    assert Output.row("main", row) == %{
             "t" => "row",
             "profile_id" => "main",
             "server_seq" => 8,
             "role" => "assistant",
             "text" => "the answer",
             "ts" => "2026-09-27T09:00:00Z",
             "kind" => "text",
             "media_refs" => [],
             "in_reply_to" => "phone-1",
             "metadata" => %{"turn_id" => "turn-1"}
           }
  end

  # Links in the sentence (note 01): a stored card's image and icon ship as
  # their refs, which `media_fetch` serves through the row.
  test "a row's link previews ship as cards carrying their image and icon refs" do
    image_ref = String.duplicate("a", 64)
    icon_ref = String.duplicate("b", 64)

    row = %{
      server_seq: 9,
      role: "assistant",
      content: "see https://example.test",
      media_refs: [],
      link_previews: [
        %{
          "link" => "https://example.test",
          "url" => "https://example.test/",
          "site" => "Example",
          "title" => "A page",
          "image" => %{"ref" => image_ref, "kind" => "image", "mime" => "image/png"},
          "icon" => %{"ref" => icon_ref, "kind" => "image", "mime" => "image/x-icon"}
        }
      ],
      created_at: ~U[2026-10-27 09:00:00Z]
    }

    assert {:ok, %{"link_previews" => [card]}} = Output.timeline_message(row)

    assert card == %{
             "link" => "https://example.test",
             "url" => "https://example.test/",
             "site" => "Example",
             "title" => "A page",
             "image_ref" => image_ref,
             "icon_ref" => icon_ref
           }
  end

  defmodule AppendStore do
    def append(profile_id, attrs, _opts) do
      send(self(), {:append, profile_id, attrs})
      {:ok, Map.put(attrs, :server_seq, 1)}
    end
  end

  # FEAT-4: an absent value is an absent key, in a stored row's metadata too,
  # or history ships it as an explicit null.
  test "a reply that belongs to no turn stores no turn_id" do
    assert {:ok, {:created, _row}} = Output.persist_text(AppendStore, "main", "hello", %{})
    assert_received {:append, "main", attrs}
    assert attrs.metadata == nil

    assert {:ok, {:created, _row}} =
             Output.persist_text(AppendStore, "main", "hello", %{turn_id: "turn-1"})

    assert_received {:append, "main", %{metadata: %{"turn_id" => "turn-1"}}}
  end

  # PROTOCOL.md, *Where a message came from*: a scheduled job's or a cue's
  # message stores its origin with its row, its text and its media alike.
  test "a job's or a cue's message stores where it came from with its row" do
    origin = %{"kind" => "cue", "name" => "codex-limits"}

    assert {:ok, {:created, row}} =
             Output.persist_text(AppendStore, "main", "Codex limits", %{origin: origin})

    assert row.metadata == %{"origin" => origin}
    assert {:ok, %{"metadata" => %{"origin" => ^origin}}} = Output.timeline_message(row_at(row))

    assert Output.media_metadata(%{origin: origin}) == %{"origin" => origin}
    assert Output.media_metadata(%{proactive_key: "reminder:r1"}) == nil
  end

  test "an origin outside its shape writes nothing" do
    for origin <- [%{"kind" => "reminder", "name" => "x"}, %{"kind" => "job", "name" => ""}] do
      assert {:error, {:invalid_field, _field}} =
               Output.persist_text(AppendStore, "main", "hi", %{origin: origin})
    end

    refute_received {:append, "main", _attrs}
  end

  # An answer that only repeats how an approval card ended names that card:
  # the row stores its `approval_id` with its metadata, and its history
  # message, its `row` and its `text_done` carry it as `echoes_approval`,
  # beside the metadata, never inside it.
  test "a reply that only echoes a card's end names the card on its row, history and text_done" do
    approval_id = Output.approval_id(:sandbox, "TOK12345")
    attrs = %{turn_id: "turn-phone-1", echoes_approval: approval_id}

    assert {:ok, {:created, stored}} = Output.persist_text(AppendStore, "main", "Denied.", attrs)

    assert_received {:append, "main",
                     %{
                       metadata: %{"turn_id" => "turn-phone-1", "echoes_approval" => ^approval_id}
                     }}

    row = row_at(stored)
    assert {:ok, message} = Output.timeline_message(row)
    assert message["echoes_approval"] == approval_id
    assert message["metadata"] == %{"turn_id" => "turn-phone-1"}

    event = Output.row("main", row)
    assert %{"echoes_approval" => ^approval_id, "metadata" => %{"turn_id" => _turn}} = event
    refute Map.has_key?(event["metadata"], "echoes_approval")
    assert :ok = Protocol.validate_server_payload("row", Map.delete(event, "t"))

    done = Output.text_done("turn-phone-1", row, "Denied.")
    assert done["echoes_approval"] == approval_id
    assert :ok = Protocol.validate_server_payload("text_done", Map.delete(done, "t"))

    # Metadata that held only the echo is no metadata.
    {:ok, {:created, bare}} =
      Output.persist_text(AppendStore, "main", "Denied.", %{echoes_approval: approval_id})

    assert {:ok, %{"echoes_approval" => ^approval_id} = bare_message} =
             Output.timeline_message(row_at(bare))

    refute Map.has_key?(bare_message, "metadata")
  end

  # FEAT-4 again: a row that echoes no card has no such key, never a null.
  test "a reply that echoes no card carries no echoes_approval key" do
    {:ok, {:created, stored}} =
      Output.persist_text(AppendStore, "main", "Sandbox updated.", %{turn_id: "turn-phone-1"})

    row = row_at(stored)
    {:ok, message} = Output.timeline_message(row)

    for event <- [message, Output.row("main", row), Output.text_done("turn-1", row, "Hello")] do
      refute Map.has_key?(event, "echoes_approval")
    end
  end

  # The card the user's row answered is stored in its metadata and shipped
  # beside it: what was asked and how it ended, cut to a bound, no token.
  test "a row that answered a card ships the card beside its metadata, never the token" do
    card =
      Output.approval(%{
        kind: :sandbox,
        text: "Allow /tmp/echo?",
        token: "TOK12345",
        detail: "cat notes.txt",
        lines: AccessGate.always_card_lines("Allow /tmp/echo?"),
        actions: %{always_allow: "Always allow"}
      })

    assert card["text"] =~ "Always allow"
    answer = Output.answered_approval(card, "approved", true)

    assert answer == %{
             "approval_id" => Output.approval_id(:sandbox, "TOK12345"),
             "kind" => "sandbox",
             "text" => "Allow /tmp/echo?",
             "detail" => "cat notes.txt",
             "outcome" => "approved",
             "always" => true
           }

    assert :ok = Protocol.validate_answered_approval(answer)

    row = %{row_at(%{server_seq: 8, content: "/always TOK12345"}) | role: "user"}

    assert {:ok, %{"answers_approval" => ^answer} = message} =
             Output.timeline_message(Map.put(row, :metadata, %{"answers_approval" => answer}))

    refute Map.has_key?(message, "metadata")
    {:ok, plain} = Output.timeline_message(row)
    refute Map.has_key?(plain, "answers_approval")
  end

  # The prompt's last line tells a chat how to answer. A card has buttons, so
  # it says only how long it waits; a row that was answered says neither.
  test "a card says how long it waits, and the row that answered it only what was asked" do
    line = RequestDirectoryAccess.approval_line("TOK12345", %{chat_type: "private"})
    asked = "Let me read /tmp/echo?\n\nReason: a test"
    spec = %{kind: :sandbox, text: asked <> "\n\n" <> line, token: "TOK12345"}

    card = Output.approval(spec)

    assert card["text"] ==
             asked <> "\n\nExpires in 60s. Once you confirm, I'll resume automatically."

    assert Output.answered_approval(card, "denied")["text"] == asked
  end

  test "a card's text never names its token, whatever else it says of it" do
    text = "Apply it?\n\nSee it again with `/soul diff TOK12345`."
    card = Output.approval(%{kind: :soul, text: text, token: "TOK12345"})
    refute card["text"] =~ "TOK12345"
  end

  test "what a row keeps of a long card is cut, and what it lacks is left out" do
    card = %{
      "t" => "approval",
      "approval_id" => "soul-1",
      "kind" => "soul",
      "text" => String.duplicate("é", 5_000),
      "detail" => String.duplicate("d", 9_000)
    }

    answer = Output.answered_approval(card, "denied")
    assert byte_size(answer["text"]) == 8_192
    assert byte_size(answer["detail"]) == 8_192
    refute Map.has_key?(answer, "always")

    refute Map.has_key?(Output.answered_approval(Map.delete(card, "detail"), "denied"), "detail")
    refute Map.has_key?(Output.answered_approval(%{card | "detail" => ""}, "denied"), "detail")
  end

  test "an echo that names no card writes nothing" do
    for bad <- ["", :sandbox, 7] do
      assert {:error, {:invalid_field, "echoes_approval"}} =
               Output.persist_text(AppendStore, "main", "Denied.", %{echoes_approval: bad})
    end

    refute_received {:append, "main", _attrs}
  end

  defp row_at(row), do: Map.merge(row, %{role: "assistant", created_at: ~U[2026-11-02 07:00:00Z]})

  defp text_done_payload(row),
    do: "turn-1" |> Output.text_done(row, "Hello") |> Map.delete("t")
end
