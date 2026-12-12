defmodule FermixChannels.Channels.MobileTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixChannels.Channels.Companion
  alias FermixChannels.Channels.Mobile
  alias FermixChannels.Companion.Approvals
  alias FermixChannels.Companion.Output
  alias FermixChannels.Companion.Turns
  alias FermixChannels.Gateway.Message
  alias FermixChannels.Gateway.Queue
  alias FermixChannels.Mobile.DeviceRegistry
  alias FermixChannels.Mobile.MediaStore
  alias FermixChannels.Mobile.SocketHandler
  alias FermixChannels.Mobile.Supervisor, as: MobileSupervisor
  alias FermixChannels.Test.PhonesServed
  alias FermixCore.Companion.Protocol, as: ChatProtocol
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.ReplyBlocks
  alias FermixCore.Tools.EmailDraft
  alias FermixCore.Tools.OfferReplies
  alias FermixCore.Tools.SendAttachment

  defmodule StoreStub do
    def append(profile_id, attrs, _opts) do
      send(self(), {:timeline_append, profile_id, attrs})

      row =
        Map.merge(attrs, %{
          profile_id: profile_id,
          server_seq: 73,
          created_at: ~U[2026-09-26 09:00:00Z]
        })

      Process.put({__MODULE__, :last_row}, row)
      {:ok, row}
    end

    def append_client_output(profile, client_id, attempt, key, attrs, _opts) do
      send(self(), {:fenced_output, profile, client_id, attempt, key})

      append(profile, Map.put(attrs, :role, "assistant"), [])
      |> then(fn {:ok, row} -> {:ok, {:created, row}} end)
    end

    def append_client_response(profile, client_id, attempt, attrs, _opts) do
      send(self(), {:fenced_response, profile, client_id, attempt})

      append(profile, Map.put(attrs, :role, "assistant"), [])
      |> then(fn {:ok, row} -> {:ok, {:created, row}} end)
    end

    def append_proactive(profile, key, attrs, _opts) do
      seen = Process.get({__MODULE__, :proactive}, MapSet.new())

      if MapSet.member?(seen, key) do
        {:ok, {:existing, Process.get({__MODULE__, {:proactive_row, key}})}}
      else
        {:ok, row} = append(profile, attrs, [])
        Process.put({__MODULE__, :proactive}, MapSet.put(seen, key))
        Process.put({__MODULE__, {:proactive_row, key}}, row)
        {:ok, {:created, row}}
      end
    end

    def complete_client_request(profile, client_id, attempt, fields, _opts) do
      send(self(), {:request_completed, profile, client_id, attempt, fields})
      {:ok, %{status: "completed", attempt: attempt, result_server_seq: 73}}
    end

    def fail_client_request(profile, client_id, attempt, fields, _opts) do
      send(self(), {:request_failed, profile, client_id, attempt, fields})
      {:ok, %{status: "failed", attempt: attempt, result_server_seq: 73}}
    end

    def history_page(_profile, _opts) do
      case Process.get({__MODULE__, :history}) do
        nil -> {:ok, %{messages: [Process.get({__MODULE__, :last_row})], next_after_seq: nil}}
        answer -> answer
      end
    end

    def advance_push_cursor(profile, server_seq, _opts) do
      send(self(), {:push_cursor, profile, server_seq})
      {:ok, server_seq}
    end

    def get_client_request(profile, client_id, _opts),
      do: {:ok, %{profile_id: profile, client_msg_id: client_id, cancelled_at: nil}}

    def attach_link_preview(profile, server_seq, preview, _opts) do
      send(self(), {:preview_attached, profile, server_seq, preview})
      {:ok, %{server_seq: server_seq, media_refs: [], link_previews: [preview]}}
    end
  end

  # Tells the test which process read the row: the push task.
  defmodule LaunchedStore do
    def history_page(_profile, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:task_ran, Process.get(:"$ancestors")})
      {:error, :stand_in}
    end
  end

  # A store that cannot answer, a Repo down or late, exits its caller.
  defmodule ExitingStore do
    def advance_push_cursor(_profile, _server_seq, _opts),
      do: exit({:noproc, {GenServer, :call, [FermixCore.Memory.Repo]}})
  end

  # Reports each request settlement to the test by name: the Queue fires a
  # turn's outcome from a process of its own, not from the test process.
  defmodule SettlementStore do
    def fail_client_request(profile, client_id, attempt, fields, _opts) do
      send(:mobile_settlement_test, {:request_failed, profile, client_id, attempt, fields})
      {:ok, %{status: "failed", attempt: attempt, result_server_seq: 73}}
    end

    def get_client_request(profile, client_id, _opts),
      do: {:ok, %{profile_id: profile, client_msg_id: client_id, cancelled_at: nil}}
  end

  # The queue a tracked turn is handed to: it takes the message and reports it.
  defmodule QueueSink do
    use GenServer

    def start_link(test_pid), do: GenServer.start_link(__MODULE__, test_pid)

    @impl true
    def init(test_pid), do: {:ok, test_pid}

    @impl true
    def handle_cast({:enqueue, message}, test_pid) do
      send(test_pid, {:enqueued, message.id})
      {:noreply, test_pid}
    end
  end

  # Stands in for MainAgent's turn-state checkout.
  defmodule CheckoutStub do
    use GenServer

    def start_link(test_pid), do: GenServer.start_link(__MODULE__, test_pid)

    @impl true
    def init(test_pid), do: {:ok, test_pid}

    @impl true
    def handle_call({:checkout_turn_state, _msg}, _from, test_pid),
      do: {:reply, {:ok, %{test_pid: test_pid}, :hit}, test_pid}
  end

  # Announces its turn, then holds it until the test stops it.
  defmodule HeldRunner do
    def run(msg, turn_state, _deliver) do
      send(turn_state.test_pid, {:turn_started, msg.content})

      receive do
        :never -> {:ok, "", 0}
      after
        15_000 -> {:error, :held_runner_timeout}
      end
    end

    def error_reply(_reason), do: "error reply"
  end

  defmodule HealthyManagement do
    def health, do: {:ok, %{listener: :ready, identity: :ready, paired_devices: 2}}
  end

  defmodule DownManagement do
    def health, do: {:error, {:listener_unavailable, :down}}
  end

  setup do
    test_pid = self()
    previous = Application.fetch_env(:fermix_channels, :mobile_event_sink)
    previous_store = Application.fetch_env(:fermix_channels, :mobile_store)
    previous_media = Application.fetch_env(:fermix_channels, :mobile_media_resolver)
    previous_push = Application.fetch_env(:fermix_channels, :mobile_push)
    previous_push_launcher = Application.fetch_env(:fermix_channels, :mobile_push_launcher)
    previous_resolver = Application.fetch_env(:fermix_channels, :link_preview_resolver)
    previous_preview_launcher = Application.fetch_env(:fermix_channels, :link_preview_launcher)

    previous_approvals = Application.fetch_env(:fermix_channels, :companion_approvals)
    previous_approval_push = Application.fetch_env(:fermix_channels, :mobile_approval_push)

    approvals =
      start_supervised!(
        {Approvals, name: nil, schedule: fn _message, _delay -> make_ref() end},
        id: :mobile_test_approvals
      )

    Application.put_env(:fermix_channels, :companion_approvals, approvals)

    Application.put_env(:fermix_channels, :mobile_approval_push, fn profile_id,
                                                                    approval_id,
                                                                    ttl_s ->
      send(test_pid, {:approval_push, profile_id, approval_id, ttl_s})
      {:ok, %{status: :sent, sent: 1}}
    end)

    Application.put_env(:fermix_channels, :mobile_event_sink, fn profile_id, event ->
      send(test_pid, {:mobile_event, profile_id, event})
      :ok
    end)

    Application.put_env(:fermix_channels, :mobile_store, StoreStub)
    start_supervised!(Turns)
    start_supervised!({DeviceRegistry, name: DeviceRegistry})

    # Phones are served: their channel is on and the subtree's name is registered.
    :ok = PhonesServed.start!(:phone_subtree)

    Application.put_env(:fermix_channels, :mobile_media_resolver, fn media ->
      {:ok,
       %{
         "ref" => "sha256:image",
         "kind" => Atom.to_string(media.kind),
         "mime" => media.mime_type,
         "size_bytes" => 5,
         "sha256" => String.duplicate("a", 64),
         "path" => media.path
       }}
    end)

    Application.put_env(:fermix_channels, :mobile_push, fn profile_id, server_seq, preview ->
      send(test_pid, {:push_notify, profile_id, server_seq, preview})
      {:ok, %{status: :sent, sent: 1}}
    end)

    Application.put_env(:fermix_channels, :mobile_push_launcher, fn task ->
      task.()
      :ok
    end)

    Application.put_env(:fermix_channels, :link_preview_resolver, fn links, _store, on_preview ->
      send(test_pid, {:previews_resolve, links})

      on_preview.(%{
        link: "https://example.com",
        url: "https://example.com",
        site: "Example",
        title: "Example title",
        description: "Description",
        image: nil
      })

      {:ok, []}
    end)

    Application.put_env(:fermix_channels, :link_preview_launcher, fn task ->
      task.()
      :ok
    end)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:fermix_channels, :mobile_event_sink, value)
        :error -> Application.delete_env(:fermix_channels, :mobile_event_sink)
      end

      case previous_store do
        {:ok, value} -> Application.put_env(:fermix_channels, :mobile_store, value)
        :error -> Application.delete_env(:fermix_channels, :mobile_store)
      end

      case previous_media do
        {:ok, value} -> Application.put_env(:fermix_channels, :mobile_media_resolver, value)
        :error -> Application.delete_env(:fermix_channels, :mobile_media_resolver)
      end

      restore_env(:mobile_push, previous_push)
      restore_env(:mobile_push_launcher, previous_push_launcher)
      restore_env(:link_preview_resolver, previous_resolver)
      restore_env(:link_preview_launcher, previous_preview_launcher)
      restore_env(:companion_approvals, previous_approvals)
      restore_env(:mobile_approval_push, previous_approval_push)
    end)

    {:ok, approvals: approvals}
  end

  # M56 §4.7: what `Delivery.OwnerInbox` answers for this channel. A send to
  # the phones is a row and a push, and the push needs the phone channel, so
  # the inbox is there only while it runs (`Mobile.Supervisor.running?/1`).
  describe "owner_inbox/0" do
    test "is the shared chat's profile only while the phone channel runs" do
      assert MobileSupervisor.running?()
      assert Mobile.owner_inbox() == {:ok, "main"}

      :ok = stop_supervised(:phone_subtree)

      refute MobileSupervisor.running?()
      assert Mobile.owner_inbox() == :unavailable
    end
  end

  describe "parse_event/1" do
    test "normalizes a message onto the shared main profile conversation" do
      event = %{
        type: "msg",
        payload: %{
          "client_msg_id" => "client-1",
          "profile_id" => "main",
          "text" => "hello",
          "attach_ids" => []
        }
      }

      assert {:ok, [%Message{} = message]} = Mobile.parse_event(event)
      assert message.id == "client-1"
      assert message.content == "hello"
      assert message.channel == "mobile"
      assert message.chat_id == "main"
      assert message.reply_target == "main"
      assert message.thread_scope == :root
      assert message.metadata.client_msg_id == "client-1"
      refute Map.has_key?(message.metadata, :transport_auth)
    end

    test "normalizes a command through the ordinary slash-command pipeline" do
      event = %{
        type: "command",
        payload: %{
          "client_msg_id" => "client-2",
          "profile_id" => "main",
          "name" => "sandbox",
          "args" => "status"
        }
      }

      assert {:ok, [%Message{content: "/sandbox status", chat_id: "main"}]} =
               Mobile.parse_event(event)
    end

    # What the phone draws is read off its session's event, never the payload
    # (M85 E4, M89 §06): its lists and trips once its channel pulled each
    # index, its events from mobile 3, and the block types its hello named.
    test "a message carries what its phone draws into the turn's metadata" do
      payload = %{
        "client_msg_id" => "client-3",
        "profile_id" => "main",
        "text" => "What is on Saturday?",
        "attach_ids" => [],
        "draws_lists" => true,
        "draws_email_drafts" => true
      }

      event = %{
        type: "msg",
        payload: payload,
        draws_trips: true,
        draws_events: true,
        draws_choices: true
      }

      assert {:ok, [%Message{metadata: metadata}]} = Mobile.parse_event(event)
      assert %{draws_trips: true, draws_events: true, draws_choices: true} = metadata
      refute Map.has_key?(metadata, :draws_lists)
      refute Map.has_key?(metadata, :draws_email_drafts)

      named = %{event | draws_choices: false} |> Map.put(:draws_email_drafts, true)
      assert {:ok, [%Message{metadata: metadata}]} = Mobile.parse_event(named)
      assert %{draws_email_drafts: true} = metadata
      refute Map.has_key?(metadata, :draws_choices)
    end

    test "refuses a raw wire envelope: only decoded protocol events parse" do
      assert {:error, :invalid_event} =
               Mobile.parse_event(%{
                 "v" => 1,
                 "t" => "msg",
                 "seq" => 1,
                 "client_msg_id" => "client-1",
                 "profile_id" => "main",
                 "text" => "hello",
                 "attachments" => [%{"path" => "/etc/passwd"}]
               })
    end

    test "rejects unsupported profiles and malformed commands" do
      assert {:error, :unsupported_profile} =
               Mobile.parse_event(%{
                 type: "msg",
                 payload: %{
                   "client_msg_id" => "c",
                   "profile_id" => "other",
                   "text" => "x",
                   "attach_ids" => []
                 }
               })

      assert {:error, :invalid_command} =
               Mobile.parse_event(%{
                 type: "command",
                 payload: %{
                   "client_msg_id" => "c",
                   "profile_id" => "main",
                   "name" => "bad name"
                 }
               })
    end
  end

  # PERF-2 (D8): the phone has no platform edit budget, so its drafts stream
  # at a tenth of a second, from the first character, with no edit cap.
  # M85 E4: a phone turn takes the lists its tools touched once, as a Mac
  # turn does, and writes their block with the reply's row; nothing is left
  # for the next Mac reply in the shared conversation to inherit.
  describe "a phone turn's lists" do
    setup do
      previous = Application.fetch_env(:fermix_channels, :mobile_reply_blocks)
      on_exit(fn -> restore_env(:mobile_reply_blocks, previous) end)
      holder = start_supervised!({ReplyBlocks, name: nil}, id: :phone_turn_blocks)
      Application.put_env(:fermix_channels, :mobile_reply_blocks, holder)
      key = Companion.conversation_key("main")
      touch = %{list_id: "ck_abcdefghij", title: "Groceries", rows: ["ci_abcdefghij"]}
      :ok = ReplyBlocks.put_checklists(holder, key, [touch])

      block = %{
        "type" => "checklists",
        "lists" => [
          %{"list_id" => "ck_abcdefghij", "title" => "Groceries", "rows" => ["ci_abcdefghij"]}
        ]
      }

      %{holder: holder, key: key, block: block}
    end

    test "a streamed reply carries their block on its row and text_done, once", ctx do
      %{block: block} = ctx
      message = mobile_message()
      {:ok, handle} = Mobile.open_draft(message, "Added")
      assert {:ok, nil} = Mobile.seal_draft(message, handle, "Added eggs to Groceries.")

      assert_received {:timeline_append, "main",
                       %{content: "Added eggs to Groceries.", blocks: [^block]}}

      assert_receive {:mobile_event, "main", %{"t" => "text_done", "blocks" => [^block]}}
      assert ReplyBlocks.take(ctx.holder, ctx.key) == []

      {:ok, handle} = Mobile.open_draft(message, "And")
      assert {:ok, nil} = Mobile.seal_draft(message, handle, "And that is all.")
      assert_received {:timeline_append, "main", %{content: "And that is all."} = second}
      refute Map.has_key?(second, :blocks)
    end

    test "a reply sent whole for the turn carries them too", ctx do
      %{block: block} = ctx
      reply = Mobile.build_text_reply(mobile_message())
      assert :ok = reply.("Added eggs to Groceries.")

      assert_received {:timeline_append, "main",
                       %{content: "Added eggs to Groceries.", blocks: [^block]}}

      assert_receive {:mobile_event, "main", %{"t" => "text_done", "blocks" => [^block]}}
      assert ReplyBlocks.take(ctx.holder, ctx.key) == []
    end
  end

  # A turn from a phone that draws chips: the answers `offer_replies` kept
  # ride its reply's row and text_done as the `choices` block, once, and leave
  # by the one filter every row leaves by: a phone that named `choices` is
  # sent them, the Mac and a phone that named none the row without them.
  describe "a phone turn's chips" do
    setup do
      previous = Application.fetch_env(:fermix_channels, :mobile_reply_blocks)
      on_exit(fn -> restore_env(:mobile_reply_blocks, previous) end)
      holder = start_supervised!({ReplyBlocks, name: nil}, id: :phone_turn_chips)
      Application.put_env(:fermix_channels, :mobile_reply_blocks, holder)
      key = Companion.conversation_key("main")

      turn = %{
        agent_name: "main",
        conversation_key: key,
        reply_blocks: holder,
        channel: "mobile",
        draws_choices: true,
        source_trust: :operator,
        computer_use_origin: :interactive
      }

      %{holder: holder, key: key, turn: turn}
    end

    test "the reply carries them on its row and text_done, sent only where drawn", ctx do
      chips = ["Book Thursday", "Friday instead", "Not now"]
      block = %{"type" => "choices", "choices" => chips}
      assert {:ok, %{success: true}} = OfferReplies.execute(%{"choices" => chips}, ctx.turn)

      text = "Shall I book Thursday, move it to Friday instead, or leave it for now?"
      message = mobile_message()
      {:ok, handle} = Mobile.open_draft(message, "Shall")
      assert {:ok, nil} = Mobile.seal_draft(message, handle, text)

      assert_received {:timeline_append, "main", %{content: ^text, blocks: [^block]}}
      assert_receive {:mobile_event, "main", %{"t" => "text_done", "blocks" => [^block]} = done}
      assert ReplyBlocks.take(ctx.holder, ctx.key) == []

      assert :ok = ChatProtocol.validate_server_payload("text_done", Map.delete(done, "t"))
      row = Output.row("main", Process.get({StoreStub, :last_row}))
      assert row["blocks"] == [block]

      for {type, payload} <- [{"text_done", done}, {"row", row}] do
        drawn = ReplyBlocks.for_session(type, payload, :mobile, 3, ["choices"])
        assert drawn["blocks"] == [block]
        assert drawn["text"] == text

        for {wire, version} <- [{:companion, 8}, {:mobile, 3}] do
          sent = ReplyBlocks.for_session(type, payload, wire, version, [])
          assert sent == Map.delete(payload, "blocks"), "#{type} on #{wire}"
        end
      end
    end

    test "the next reply in the conversation carries none", ctx do
      {:ok, %{success: true}} = OfferReplies.execute(%{"choices" => ["Yes", "No"]}, ctx.turn)
      message = mobile_message()

      {:ok, handle} = Mobile.open_draft(message, "Send")
      assert {:ok, nil} = Mobile.seal_draft(message, handle, "Send it now?")
      assert_received {:timeline_append, "main", %{blocks: [%{"type" => "choices"}]}}

      {:ok, handle} = Mobile.open_draft(message, "Sent")
      assert {:ok, nil} = Mobile.seal_draft(message, handle, "Sent.")
      assert_received {:timeline_append, "main", %{content: "Sent."} = second}
      refute Map.has_key?(second, :blocks)
    end
  end

  # A turn from a phone that draws email drafts: the drafts `email_draft`
  # kept are sealed as the turn ends and their words written after its
  # sentence (`Agents.TurnRunner`, as `ReplyBlocks.seal_drafts/2` and
  # `stored_text/2` here), and the reply's row and text_done carry them as the
  # `email_drafts` block, once. A phone that named `email_drafts` is sent the
  # sentence and the card, the Mac and a phone that named none the whole text
  # without it.
  describe "a phone turn's email drafts" do
    setup do
      previous = Application.fetch_env(:fermix_channels, :mobile_reply_blocks)
      on_exit(fn -> restore_env(:mobile_reply_blocks, previous) end)
      holder = start_supervised!({ReplyBlocks, name: nil}, id: :phone_turn_drafts)
      Application.put_env(:fermix_channels, :mobile_reply_blocks, holder)
      key = Companion.conversation_key("main")

      turn = %{
        agent_name: "main",
        conversation_key: key,
        reply_blocks: holder,
        channel: "mobile",
        draws_email_drafts: true,
        mailboxes: [%{plugin: "gmail", name: "Gmail", address: "me@example.com"}],
        source_trust: :operator,
        computer_use_origin: :interactive
      }

      %{holder: holder, key: key, turn: turn}
    end

    defp mail(subject),
      do: %{
        "mailbox" => "gmail",
        "to" => ["anna@example.com"],
        "subject" => subject,
        "body" => "Hi Anna,\nLunch?"
      }

    # The turn's end, as the turn runner writes it: the drafts sealed, their
    # words after the sentence.
    defp turn_end(ctx, sentence) do
      drafts = ReplyBlocks.seal_drafts(ctx.holder, ctx.key)
      {drafts, ReplyBlocks.stored_text(sentence, drafts)}
    end

    defp seal(text) do
      message = mobile_message()
      {:ok, handle} = Mobile.open_draft(message, "Draft")
      assert {:ok, nil} = Mobile.seal_draft(message, handle, text)
    end

    test "the reply carries them on its row and text_done, its text cut only where drawn", ctx do
      for subject <- ["Lunch", "Dinner"] do
        assert {:ok, %{success: true}} = EmailDraft.execute(mail(subject), ctx.turn)
      end

      sentence = "Shall I send both?"
      {drafts, text} = turn_end(ctx, sentence)
      block = %{"type" => "email_drafts", "drafts" => drafts}
      assert Enum.map(drafts, & &1["subject"]) == ["Lunch", "Dinner"]
      seal(text)

      assert_received {:timeline_append, "main", %{content: ^text, blocks: [^block]}}
      assert_receive {:mobile_event, "main", %{"t" => "text_done", "blocks" => [^block]} = done}
      assert ReplyBlocks.take(ctx.holder, ctx.key) == []

      assert :ok = ChatProtocol.validate_server_payload("text_done", Map.delete(done, "t"))
      row = Output.row("main", Process.get({StoreStub, :last_row}))
      assert row["blocks"] == [block]

      for {type, payload} <- [{"text_done", done}, {"row", row}] do
        drawn = ReplyBlocks.for_session(type, payload, :mobile, 3, ["email_drafts"])
        assert drawn["blocks"] == [block]
        assert drawn["text"] == sentence

        for {wire, version} <- [{:companion, 8}, {:mobile, 3}] do
          sent = ReplyBlocks.for_session(type, payload, wire, version, [])
          assert sent == Map.delete(payload, "blocks"), "#{type} on #{wire}"
          assert sent["text"] == text
        end
      end
    end

    test "a reply that is its drafts alone carries no chips, and is drawn as its card alone",
         ctx do
      chips = Map.put(ctx.turn, :draws_choices, true)

      {:ok, %{success: true}} =
        OfferReplies.execute(%{"choices" => ["Send it", "Not now"]}, chips)

      {:ok, %{success: true}} = EmailDraft.execute(mail("Lunch"), ctx.turn)

      {drafts, text} = turn_end(ctx, "")
      block = %{"type" => "email_drafts", "drafts" => drafts}
      assert text == hd(drafts)["text"]
      seal(text)

      assert_received {:timeline_append, "main", %{content: ^text, blocks: [^block]}}
      assert_receive {:mobile_event, "main", %{"t" => "text_done", "blocks" => [^block]} = done}

      named = ["choices", "email_drafts"]

      assert %{"text" => "", "blocks" => [^block]} =
               ReplyBlocks.for_session("text_done", done, :mobile, 3, named)
    end

    test "a draft kept after the turn sealed its drafts joins neither the words nor the card",
         ctx do
      {:ok, %{success: true}} = EmailDraft.execute(mail("Lunch"), ctx.turn)
      {drafts, text} = turn_end(ctx, "Send it?")
      {:ok, %{success: true}} = EmailDraft.execute(mail("Dinner"), ctx.turn)
      seal(text)

      assert_received {:timeline_append, "main", %{content: ^text, blocks: [block]}}
      assert block == %{"type" => "email_drafts", "drafts" => drafts}
      refute text =~ "Dinner"
    end

    test "the next reply in the conversation carries none", ctx do
      {:ok, %{success: true}} = EmailDraft.execute(mail("Lunch"), ctx.turn)
      {_drafts, text} = turn_end(ctx, "Send it?")
      seal(text)
      assert_received {:timeline_append, "main", %{blocks: [%{"type" => "email_drafts"}]}}

      seal("Sent.")
      assert_received {:timeline_append, "main", %{content: "Sent."} = second}
      refute Map.has_key?(second, :blocks)
    end

    # A command answered while the turn runs (an approval's "Approved.", a
    # /status) is a reply under a turn id of its own: whatever it takes, it
    # never takes the running turn's loose drafts, which are the turn's seal's
    # alone.
    test "a command answered while the turn runs leaves its drafts to the turn's seal", ctx do
      {:ok, %{success: true}} = EmailDraft.execute(mail("Lunch"), ctx.turn)

      command = %{
        mobile_message()
        | id: "client-cmd",
          content: "/confirm TOKEN",
          metadata: %{
            client_msg_id: "client-cmd",
            turn_id: "turn-client-cmd",
            mobile_request_type: "command"
          }
      }

      assert :ok = Mobile.build_text_reply(command).("Approved.")
      assert_received {:timeline_append, "main", %{content: "Approved."} = approved}
      refute Map.has_key?(approved, :blocks)

      {[draft], text} = turn_end(ctx, "Shall I send it?")
      seal(text)

      assert_received {:timeline_append, "main", %{content: ^text, blocks: [block]}}
      assert block == %{"type" => "email_drafts", "drafts" => [draft]}
    end

    # A reply the queue sends whole (no delta reached the phone, a provider
    # that does not stream, a seal that failed) previews its sentence's links
    # as a sealed one does: a draft's body is mail, never fetched.
    test "a reply sent whole previews its sentence's links, never its drafts' bodies'", ctx do
      body = "Hi Anna,\nThe deck is at https://deck.example.org/q3 if you want it."
      {:ok, %{success: true}} = EmailDraft.execute(Map.put(mail("Lunch"), "body", body), ctx.turn)
      {_drafts, text} = turn_end(ctx, "See https://menu.example.org/today first.")
      assert :ok = Mobile.build_text_reply(mobile_message()).(text)

      assert_receive {:mobile_event, "main",
                      %{"t" => "text_done", "blocks" => [%{"type" => "email_drafts"}]}}

      assert_receive {:previews_resolve, ["https://menu.example.org/today"]}
    end
  end

  test "the phone paces its drafts for a socket, not a chat platform" do
    assert Mobile.draft_pacing() == %{
             edit_interval_ms: 100,
             min_draft_chars: 1,
             max_edits: :infinity
           }
  end

  test "draft, activity, terminal, reaction, approval, text, and media callbacks fan out by profile" do
    message = mobile_message()

    assert Mobile.stream_capability() == :draft_edit
    assert {:ok, handle} = Mobile.open_draft(message, "draft")
    turn_id = handle.turn_id
    assert_receive {:mobile_event, "main", %{"t" => "turn_started", "turn_id" => ^turn_id}}
    assert_receive {:mobile_event, "main", %{"t" => "text_delta", "text" => "draft"}}

    assert :ok = Mobile.edit_draft(message, handle, "draft grows")
    assert_receive {:mobile_event, "main", %{"t" => "text_delta", "text" => " grows"} = grown}
    refute Map.has_key?(grown, "replace")

    # A draft rewritten rather than grown is sent whole, to replace the
    # phone's, never appended to it.
    assert :ok = Mobile.edit_draft(message, handle, "a rewritten draft")

    assert_receive {:mobile_event, "main",
                    %{"t" => "text_delta", "text" => "a rewritten draft", "replace" => true}}

    assert {:ok, nil} = Mobile.seal_draft(message, handle, "final")
    assert_received {:fenced_response, "main", "client-1", 2}
    assert_received {:timeline_append, "main", %{role: "assistant", content: "final"}}

    assert_receive {:mobile_event, "main",
                    %{"t" => "text_done", "text" => "final", "server_seq" => 73}}

    activity = Mobile.build_activity_callback(message)
    assert :ok = activity.(:provider_start)
    assert :ok = activity.(:provider_response)
    refute_receive {:mobile_event, "main", %{"t" => "tool_event"}}

    assert :ok = activity.({:tool_start, "shell"})
    assert_receive {:mobile_event, "main", %{"t" => "tool_event", "phase" => "start"}}

    track(message)
    terminal = Mobile.build_turn_result(message)
    assert :ok = terminal.({:failed, :timeout})
    assert_receive {:mobile_event, "main", %{"t" => "turn_error", "code" => "timeout"}}
    refute_receive {:push_notify, "main", 73, "final"}

    assert :ok = Mobile.react(message, "👍")
    assert_receive {:mobile_event, "main", %{"t" => "reaction", "emoji" => "👍"}}

    assert :ok = Mobile.send_approval(message, "Allow access? /confirm TOKEN", "TOKEN")

    assert_receive {:mobile_event, "main",
                    %{
                      "t" => "approval",
                      "token" => "TOKEN",
                      "approve_command" => "/confirm TOKEN",
                      "deny_command" => "/deny TOKEN"
                    }}

    assert :ok =
             Mobile.send_approval(message, %{
               kind: :soul,
               text: "Apply this? /soul apply SOUL",
               token: "SOUL"
             })

    assert_receive {:mobile_event, "main",
                    %{
                      "kind" => "soul",
                      "ttl_s" => 300,
                      "approve_command" => "/soul apply SOUL",
                      "deny_command" => "/soul deny SOUL"
                    }}

    # A delivery no turn streamed is the row it is, never a turn's bubble.
    assert :ok = Mobile.send_message("main", "see https://example.com", [])

    assert_receive {:mobile_event, "main",
                    %{
                      "t" => "row",
                      "text" => "see https://example.com",
                      "server_seq" => 73
                    }}

    assert_receive {:push_notify, "main", 73, "see https://example.com"}
    assert_receive {:previews_resolve, ["https://example.com"]}

    assert_receive {:mobile_event, "main",
                    %{
                      "t" => "link_preview",
                      "in_reply_to" => 73,
                      "url" => "https://example.com"
                    }}

    dir = FermixTestSupport.SafeRm.make_tmp_dir!("mobile-outbound")
    path = Path.join(dir, "image.png")
    File.write!(path, "image")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)

    media = %{kind: :image, path: path, mime_type: "image/png"}
    assert :ok = Mobile.send_media("main", media, [])

    assert_receive {:timeline_append, "main",
                    %{
                      role: "assistant",
                      kind: "media",
                      media_refs: [
                        %{
                          "ref" => "sha256:image",
                          "kind" => "image",
                          "mime" => "image/png",
                          "size_bytes" => 5
                        }
                      ]
                    }}

    assert_receive {:mobile_event, "main", %{"t" => "media_begin", "kind" => "image"}}
    assert_receive {:mobile_event, "main", %{"t" => "media_chunk", "bytes" => "image"}}
    assert_receive {:mobile_event, "main", %{"t" => "media_end"}}
    assert_receive {:push_notify, "main", 73, "Sent an image"}
  end

  # FEAT-2: the phone is in the background more than not, so an approval is
  # kept for the phone that connects later, and an away phone is told, with
  # no content, that one waits.
  test "an approval is kept for a phone that connects later, and an away phone is pushed", %{
    approvals: approvals
  } do
    message = mobile_message()
    assert :ok = Mobile.send_approval(message, "Allow access? /confirm TOKEN", "TOKEN")

    assert_receive {:mobile_event, "main", %{"t" => "approval", "approval_id" => id}}

    assert [%{"approval_id" => ^id, "token" => "TOKEN"}] =
             Approvals.pending(approvals, "main", :mobile)

    assert Approvals.pending(approvals, "main", :companion) == []
    # The push lives as long as the card does (M106 §11.1), and names the card
    # whose wait it checks after holding a connected phone
    # (NOTIFY_ON_ACKNOWLEDGEMENT §3.2).
    assert_receive {:approval_push, "main", ^id, 60}
  end

  # M106 §8, D3: the question the owner's inbox rule asks this channel, the
  # one answer `Mobile.Management.phone_paired?/1` gives; with the channel
  # off, as in this suite's config, no phone counts and nothing is read.
  test "the phones' channel answers whether a phone is paired" do
    refute Mobile.phone_paired?()
  end

  # M106 §8, D9: the second question the rule asks this channel,
  # `Mobile.Management.computer_linked?/1`'s answer; off, as in this suite,
  # no computer counts and nothing is read.
  test "the phones' channel answers whether a computer of the home is linked" do
    refute Mobile.computer_linked?()
  end

  # R1-2: a card raised on the Mac resolves only from the Mac, so a phone's
  # hello is re-sent only the cards the phone raised.
  test "a phone's hello is followed only by the approvals raised on the phone", %{
    approvals: approvals
  } do
    test_pid = self()
    mac_card = Output.approval(%{kind: :sandbox, text: "Mac?", token: "MAC-T"})
    phone_card = Output.approval(%{kind: :sandbox, text: "Phone?", token: "PHONE-T"})
    assert :ok = Approvals.announce(approvals, "main", mac_card, :companion)
    assert :ok = Approvals.announce(approvals, "main", phone_card, :mobile)

    {:ok, state} =
      init_socket(
        phone_hello_state(%{
          encode_server: fn
            "hello_ack", _payload, 1 ->
              {:ok, "encoded"}

            "approval", payload, 2 ->
              send(test_pid, {:resent, payload["token"]})
              {:ok, "approval"}
          end,
          encrypt: fn
            :noise1, "encoded" -> {:ok, "hello-ack-out", :noise2}
            :noise2, "approval" -> {:ok, "approval-out", :noise3}
          end
        })
      )

    assert {:push, [{:binary, "hello-ack-out"}, {:binary, "approval-out"}], _next} =
             SocketHandler.handle_in({"ciphertext", opcode: :binary}, state)

    assert_received {:resent, "PHONE-T"}
    refute_received {:resent, "MAC-T"}
  end

  test "download_attachment accepts only an existing transport-resolved temp path" do
    dir = FermixTestSupport.SafeRm.make_tmp_dir!("mobile-upload")
    path = Path.join(dir, "upload.bin")
    File.write!(path, "bytes")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)

    assert {:ok, ^path} = Mobile.download_attachment(mobile_message(), %{path: path})

    assert {:error, :attachment_unavailable} =
             Mobile.download_attachment(mobile_message(), %{path: path <> "-missing"})
  end

  test "download_attachment unwraps a verified upload descriptor to a regular path" do
    dir = FermixTestSupport.SafeRm.make_tmp_dir!("mobile-materialized-upload")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)
    start_supervised!({MediaStore, root: dir, name: MediaStore})

    bytes = "voice-bytes"
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    spec = %{
      attach_id: "voice-1",
      kind: "audio",
      mime: "audio/mp4",
      size_bytes: byte_size(bytes),
      sha256: digest,
      name: "voice.m4a"
    }

    assert {:ok, :upload} = MediaStore.begin_upload(MediaStore, spec)
    assert :ok = MediaStore.write_chunk(MediaStore, "voice-1", 0, bytes)
    assert {:ok, ^digest} = MediaStore.finish_upload(MediaStore, "voice-1", digest)

    assert {:ok, path} =
             Mobile.download_attachment(mobile_message(), %{file_id: "voice-1", kind: :audio})

    assert is_binary(path)
    assert File.regular?(path)
    assert File.read!(path) == bytes
  end

  # A mobile request is `running` in the store from the moment it is accepted,
  # even while it waits behind another turn. A stop that drops it must settle
  # it, or it stays `running` and is re-run at the next boot.
  test "a stop settles the queued request it drops as failed, not left running" do
    FermixTestSupport.NamedTest.register!(:mobile_settlement_test)
    Application.put_env(:fermix_channels, :mobile_store, SettlementStore)

    store =
      start_supervised!(
        {ConversationStore, name: :"mobile_cs_#{System.unique_integer([:positive])}", repo: nil}
      )

    queue =
      start_supervised!(
        {Queue,
         name: :"mobile_queue_#{System.unique_integer([:positive])}",
         main_agent: start_supervised!({CheckoutStub, self()}),
         turn_runner: HeldRunner,
         task_supervisor: start_supervised!(Task.Supervisor),
         conversation_store: store}
      )

    assert :ok = Turns.handle_message(queued_mobile_turn("client-1"), queue)
    assert_receive {:turn_started, "client-1"}, 5_000
    assert :ok = Turns.handle_message(queued_mobile_turn("client-2"), queue)
    # The hand-off is sent, not awaited: once Turns has answered, the turn it
    # handed the queue is ahead of this stop.
    _turns = :sys.get_state(Turns)

    assert {:ok, %{active_stopped: 1, pending_cleared: 1}} =
             Queue.stop_conversation({"mobile", "main", :root}, queue)

    assert_receive {:request_failed, "main", "client-1", 2, _fields}, 5_000
    assert_receive {:request_failed, "main", "client-2", 2, _fields}, 5_000

    assert_receive {:mobile_event, "main",
                    %{"t" => "turn_error", "turn_id" => "turn-client-2", "code" => "cancelled"}},
                   5_000

    refute_received {:turn_started, "client-2"}
  end

  test "multiple output parts schedule one push at terminal completion" do
    message = mobile_message()

    opts = [
      turn_id: "turn-client-1",
      in_reply_to: "client-1",
      request_type: "msg",
      attempt: 2
    ]

    assert :ok = Mobile.send_message("main", "first", opts)
    assert :ok = Mobile.send_message("main", "final", opts)
    refute_receive {:push_notify, _, _, _}

    track(message)
    terminal = Mobile.build_turn_result(message)
    assert :ok = terminal.({:completed})
    assert_receive {:push_notify, "main", 73, "final"}
    refute_receive {:push_notify, _, _, _}

    # Each part seals its bubble of the turn, and the turn ends once, after them.
    assert [
             %{"t" => "text_done", "turn_id" => "turn-client-1", "text" => "first"},
             %{"t" => "text_done", "turn_id" => "turn-client-1", "text" => "final"},
             %{"t" => "turn_done", "turn_id" => "turn-client-1"}
           ] = turn_events()
  end

  test "proactive text retries persist, fan out, and push exactly once" do
    opts = [proactive_key: "job:run-1"]

    assert :ok = Mobile.send_message("main", "daily", opts)
    assert :ok = Mobile.send_message("main", "daily", opts)

    assert_receive {:timeline_append, "main", %{content: "daily"}}
    refute_receive {:timeline_append, "main", %{content: "daily"}}
    assert_receive {:mobile_event, "main", %{"t" => "row", "text" => "daily"}}
    refute_receive {:mobile_event, "main", %{"t" => "row", "text" => "daily"}}
    refute_received {:mobile_event, "main", %{"t" => "text_done"}}
    assert_receive {:push_notify, "main", 73, "daily"}
    refute_receive {:push_notify, _, _, _}
  end

  test "proactive media requires an explicit deterministic part id" do
    assert {:error, :proactive_media_key_requires_part_id} =
             Mobile.send_media(
               "main",
               %{kind: :image, path: "/unused", mime_type: "image/png"},
               proactive_key: "job:run-1"
             )
  end

  # A file Fermix sends with no type named reaches the phone under the type
  # its own bytes name, in the row's `media_refs[].mime` and in `media_begin`,
  # so the app can tell a PDF, Markdown or text from any other file.
  test "a file sent with no type named reaches the phone under the type its bytes name" do
    dir = FermixTestSupport.SafeRm.make_tmp_dir!("mobile-sent-type")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)
    start_supervised!({MediaStore, root: Path.join(dir, "store"), name: MediaStore})
    # The phone's own media write, not the stand-in the other cases use
    # (setup restores it).
    Application.delete_env(:fermix_channels, :mobile_media_resolver)

    context = %{
      cwd: dir,
      sandbox_config: %{mode: :strict, workspace_root: dir, allowed_roots: [dir]},
      reply_fn: fn {:media, part} -> Mobile.send_media("main", part, []) end
    }

    files = [
      {"harvest.pdf", "%PDF-1.7\n1 0 obj\n<<>>\nendobj\n", "application/pdf"},
      {"harvest.md", "# Harvest\n\n- pears — 12 crates\n", "text/markdown"},
      {"harvest.txt", "pears: 12 crates\n", "text/plain"},
      {"harvest.bin", <<0, 1, 2, 255, 0x9C, 0>>, "application/octet-stream"}
    ]

    for {name, bytes, mime} <- files do
      path = Path.join(dir, name)
      File.write!(path, bytes)

      assert {:ok, %{success: true}} = SendAttachment.execute(%{"path" => path}, context)

      assert_receive {:timeline_append, "main",
                      %{kind: "media", media_refs: [%{"filename" => ^name, "mime" => ^mime}]}}

      assert_receive {:mobile_event, "main",
                      %{"t" => "media_begin", "filename" => ^name, "mime" => ^mime}}
    end
  end

  # STB-11: the preview is the row's own card, stored on the row before the
  # phone hears of it, so a history reload rebuilds it and media_fetch serves
  # its image through it; the thumbnail is never one of the row's attachments.
  test "a mis-shaped injected seam raises instead of selecting the real implementation" do
    assert :ok = Mobile.send_message("main", "seed", [])

    assert_raise ArgumentError, ~r/mobile_push override/, fn ->
      Mobile.schedule_push("main", 73,
        push: fn _profile, _seq -> :ok end,
        push_launcher: fn task -> task.() end
      )
    end

    Application.put_env(:fermix_channels, :mobile_media_resolver, fn _media, _extra -> :ok end)

    assert_raise ArgumentError, ~r/mobile_media_resolver override/, fn ->
      Mobile.send_media("main", %{kind: :image, path: "/unused", mime_type: "image/png"}, [])
    end
  end

  # NOTIFY_ON_ACKNOWLEDGEMENT §3.4 and tests 13 and 16: the push cursor moves
  # once a row's push task has ended, whatever its sends did (a failure is
  # logged), so the start-up check passes over it. A task whose own reads
  # failed decided nothing and leaves it; a reply that only repeats how a card
  # ended decides nothing at all.
  # NOTIFY_ON_ACKNOWLEDGEMENT §3.4: a row's push task runs under the phone
  # subtree's own task supervisor, so the start-up check runs again when the
  # tasks die. While that subtree is down a launch fails, and the caller is
  # told so in the log, never crashed.
  describe "where a push task runs" do
    setup do
      Application.delete_env(:fermix_channels, :mobile_push_launcher)
      :ok
    end

    test "under the phone subtree's push tasks" do
      tasks = start_supervised!({Task.Supervisor, name: FermixChannels.Mobile.PushTasks})

      capture_log(fn ->
        assert :ok =
                 Mobile.schedule_push("main", 73,
                   store: LaunchedStore,
                   store_opts: [test_pid: self()]
                 )

        assert_receive {:task_ran, ancestors}
        assert Enum.any?(ancestors, &(&1 in [FermixChannels.Mobile.PushTasks, tasks]))
      end)
    end

    test "nowhere while the subtree is down, and the log says so" do
      refute Process.whereis(FermixChannels.Mobile.PushTasks)

      log =
        capture_log(fn ->
          assert :ok = Mobile.schedule_push("main", 73, store: LaunchedStore)
          assert :ok = Mobile.push_approval("main", "apr-1", 60)
        end)

      assert [_row, _approval] =
               Regex.scan(~r/push_launch failed: \{:push_tasks_unavailable/, log)

      refute_received {:task_ran, _ancestors}
    end
  end

  describe "the push cursor after a row's push task" do
    setup do
      assert :ok = Mobile.send_message("main", "seed", [])
      flush_effects()
      :ok
    end

    test "moves to the row once the task has ended, sent or failed" do
      schedule = fn answer ->
        capture_log(fn ->
          Mobile.schedule_push("main", 73,
            push: fn "main", 73, _preview ->
              refute_received {:push_cursor, _profile, _seq}
              answer
            end,
            push_launcher: fn task -> task.() end
          )
        end)
      end

      schedule.({:ok, %{status: :sent, sent: 1}})
      assert_received {:push_cursor, "main", 73}

      assert schedule.({:error, {:push_failed, [:one]}}) =~ "push_failed"
      assert_received {:push_cursor, "main", 73}
    end

    test "stays when the task decided nothing, read no row, or the row is an echo" do
      undecided = fn "main", 73, _preview -> {:error, {:push_undecided, :registry_down}} end

      log =
        capture_log(fn ->
          Mobile.schedule_push("main", 73,
            push: undecided,
            push_launcher: fn task -> task.() end
          )
        end)

      assert log =~ "push_undecided"
      refute_received {:push_cursor, _profile, _seq}

      Process.put({StoreStub, :history}, {:error, :repo_down})

      capture_log(fn ->
        Mobile.schedule_push("main", 73,
          push: fn _profile, _seq, _preview -> flunk("an unread row was pushed") end,
          push_launcher: fn task -> task.() end
        )
      end)

      refute_received {:push_cursor, _profile, _seq}
      Process.delete({StoreStub, :history})
      assert :ok = Mobile.send_message("main", "approved", echoes_approval: "apr-1")
      flush_effects()

      Mobile.schedule_push("main", 73,
        push: fn _profile, _seq, _preview -> flunk("an echo was pushed") end,
        push_launcher: fn task -> task.() end
      )

      refute_received {:push_cursor, _profile, _seq}
    end
  end

  # NOTIFY_ON_ACKNOWLEDGEMENT §3.4: a delivered row is pushed while phones
  # are served. Once the phone channel is switched off nobody is pushed for
  # it, then or later: the push cursor passes over it, so the start-up check,
  # which resumes only a push a stop cut, never takes it up. While the channel
  # is on and its subtree does not run, the row is left to that check.
  describe "a delivered row's push" do
    test "is made while phones are served" do
      assert :ok = Mobile.send_message("main", "your 9am summary", [])
      assert_received {:push_notify, "main", 73, "your 9am summary"}
      assert_received {:push_cursor, "main", 73}
    end

    test "is passed over for good while the phone channel is switched off" do
      :ok = PhonesServed.switch_off!()

      assert :ok = Mobile.send_message("main", "your 9am summary", [])
      assert_received {:timeline_append, "main", %{content: "your 9am summary"}}
      assert_received {:push_cursor, "main", 73}
      refute_received {:push_notify, _profile, _seq, _preview}
    end

    # A reply to a phone's request, written after the switch went off (the
    # turn was in flight), is decided as a delivery is.
    test "of a phone turn's reply is passed over too once the channel is switched off" do
      message = mobile_message()
      opts = [turn_id: "turn-client-1", in_reply_to: "client-1", request_type: "msg", attempt: 2]
      assert :ok = Mobile.send_message("main", "final", opts)
      flush_effects()
      :ok = PhonesServed.switch_off!()

      track(message)
      assert :ok = Mobile.build_turn_result(message).({:completed})
      assert_received {:push_cursor, "main", 73}
      refute_received {:push_notify, _profile, _seq, _preview}
    end

    test "is left to the start-up check while the channel is on and its subtree does not run" do
      stop_supervised!(:phone_subtree)

      assert :ok = Mobile.push_row("main", 73)
      refute_received {:push_cursor, _profile, _seq}
      refute_received {:push_notify, _profile, _seq, _preview}
    end

    test "logs a store that cannot move the cursor, and never crashes its caller" do
      :ok = PhonesServed.switch_off!()

      log = capture_log(fn -> assert :ok = Mobile.push_row("main", 73, store: ExitingStore) end)
      assert log =~ "mobile post-commit push_cursor failed: {:store_exit, {:noproc"
    end
  end

  test "delivered rows emit outbound channel telemetry exactly once" do
    handler_id = attach_message_telemetry(self())
    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert :ok = Mobile.send_message("main", "hello", [])

    assert_receive {:telemetry, [:fermix, :channel, :message], %{count: 1, duration_us: text_us},
                    %{channel: :mobile, direction: :outbound}}

    assert text_us >= 0

    dir = FermixTestSupport.SafeRm.make_tmp_dir!("mobile-telemetry")
    path = Path.join(dir, "image.png")
    File.write!(path, "image")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)

    assert :ok =
             Mobile.send_media("main", %{kind: :image, path: path, mime_type: "image/png"}, [])

    assert_receive {:telemetry, [:fermix, :channel, :message], %{count: 1},
                    %{channel: :mobile, direction: :outbound}}

    proactive = [proactive_key: "job:telemetry-1"]
    assert :ok = Mobile.send_message("main", "daily", proactive)

    assert_receive {:telemetry, [:fermix, :channel, :message], %{count: 1},
                    %{channel: :mobile, direction: :outbound}}

    assert :ok = Mobile.send_message("main", "daily", proactive)
    refute_receive {:telemetry, [:fermix, :channel, :message], _measurements, _metadata}, 100
  end

  # The phone and the Mac share one timeline: a row this channel writes is
  # announced to the Mac's companion connections as it is written, and a row the
  # store deduplicated is not announced again.
  test "every row the phone channel writes reaches the companion connections" do
    {:ok, _owner} =
      Registry.register(Companion.registry(), "main", nil)

    assert :ok = Mobile.send_message("main", "your 9am summary", [])

    assert_receive {:companion_event,
                    %{
                      "t" => "row",
                      "profile_id" => "main",
                      "server_seq" => 73,
                      "role" => "assistant",
                      "text" => "your 9am summary"
                    }}

    proactive = [proactive_key: "job:companion-row-1"]
    assert :ok = Mobile.send_message("main", "daily", proactive)
    assert_receive {:companion_event, %{"t" => "row", "text" => "daily"}}
    assert :ok = Mobile.send_message("main", "daily", proactive)
    refute_receive {:companion_event, %{"t" => "row"}}, 100
  end

  test "health delegates to the fail-closed mobile management facade" do
    assert {:ok, %{detail: detail}} = Mobile.health_check(management: HealthyManagement)
    assert detail =~ "listener ready"
    assert detail =~ "identity ready"
    assert detail =~ "2 paired device(s)"

    assert {:error, {:listener_unavailable, :down}} =
             Mobile.health_check(management: DownManagement)
  end

  # R2-3: a job or reminder delivered to the phone while the phone subtree does
  # not run is still a row of the shared timeline, and the Mac hears it; no
  # phone effect is launched, so nothing is fetched or pushed for nobody.
  # R4-5: the subtree runs while its supervisor does; a child that outlives it
  # for a moment does not stand in for it. The row's links are the timeline's,
  # previewed whether or not a phone is paired (M72).
  test "a delivery while the phone subtree is not running pushes nobody, and still previews its links" do
    test_pid = self()
    {:ok, _owner} = Registry.register(Companion.registry(), "main", nil)
    stop_supervised!(:phone_subtree)
    assert is_pid(GenServer.whereis(DeviceRegistry))

    Application.put_env(:fermix_channels, :mobile_push_launcher, fn _task ->
      send(test_pid, :push_launched)
      :ok
    end)

    Application.put_env(:fermix_channels, :link_preview_launcher, fn _task ->
      send(test_pid, :previews_launched)
      :ok
    end)

    assert :ok = Mobile.send_message("main", "read https://intranet.example/report", [])
    assert_received {:timeline_append, "main", %{content: "read https://intranet.example/report"}}
    assert_received {:companion_event, %{"t" => "row", "server_seq" => 73}}
    refute_received :push_launched
    refute_received {:push_cursor, _profile, _seq}
    assert_received :previews_launched
  end

  test "a post-commit push failure is observable and never retries timeline persistence" do
    Application.put_env(:fermix_channels, :mobile_push, fn _profile, _seq, _preview ->
      {:error, :apns_down}
    end)

    Application.put_env(:fermix_channels, :link_preview_resolver, fn _links, _store, _on ->
      {:ok, []}
    end)

    log =
      capture_log(fn ->
        assert :ok = Mobile.send_message("main", "durable once", [])
      end)

    assert log =~ "mobile post-commit push failed: :apns_down"
    assert_receive {:timeline_append, "main", %{content: "durable once"}}
    refute_receive {:timeline_append, "main", %{content: "durable once"}}
  end

  test "webhook callbacks refuse and reactions accept any emoji" do
    assert {:error, :unsupported_transport} = Mobile.parse_webhook(%{})
    assert {:error, :unsupported_transport} = Mobile.verify_webhook(%Plug.Conn{})
    assert Mobile.reaction_capability() == :any_emoji
  end

  # The Gateway's queue message for one accepted mobile request, carrying the
  # channel's real turn-result closure.
  defp queued_mobile_turn(client_id) do
    message =
      Message.new!(%{
        id: client_id,
        content: client_id,
        sender: "iPhone",
        channel: "mobile",
        chat_id: "main",
        reply_target: "main",
        metadata: %{client_msg_id: client_id, mobile_attempt: 2, turn_id: "turn-" <> client_id}
      })

    %{
      id: client_id,
      content: client_id,
      sender: "iPhone",
      channel: "mobile",
      chat_id: "main",
      metadata: message.metadata,
      reply_fn: fn _part -> :ok end,
      turn_result_fn: Mobile.build_turn_result(message)
    }
  end

  # The turn events the phones were sent so far, in order.
  defp turn_events do
    {:messages, messages} = Process.info(self(), :messages)

    for {:mobile_event, "main", %{"t" => type} = event} <- messages,
        type in ~w(text_done turn_done),
        do: event
  end

  # Hand the message to a queue through `Companion.Turns`, as the gateway does
  # for every mobile message that becomes a turn.
  defp track(message) do
    queue = start_supervised!({QueueSink, self()})
    assert :ok = Turns.handle_message(Map.from_struct(message), queue)
    assert_receive {:enqueued, "client-1"}
    message
  end

  defp mobile_message do
    Message.new!(%{
      id: "client-1",
      content: "hello",
      sender: "iPhone",
      channel: "mobile",
      chat_id: "main",
      reply_target: "main",
      metadata:
        %{client_msg_id: "client-1"}
        |> Map.put(:mobile_attempt, 2)
        |> Map.put(:turn_id, "turn-client-1")
    })
  end

  defp attach_message_telemetry(test_pid) do
    handler_id = "mobile-message-telemetry-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:fermix, :channel, :message],
        fn event, measurements, metadata, pid ->
          send(pid, {:telemetry, event, measurements, metadata})
        end,
        test_pid
      )

    handler_id
  end

  # A socket past its Noise handshake, about to read the phone's hello.
  defp phone_hello_state(overrides) do
    # A phone speaks a version this engine serves: the session negotiates a
    # hello's version itself (`Protocol.negotiate_hello/3`), so a stubbed
    # decode below the window is refused as a real one is.
    {_oldest, newest} = FermixChannels.Mobile.Protocol.supported_version_range()

    hello = %{
      version: newest,
      type: "hello",
      seq: 1,
      payload: %{
        "device_id" => "paired-device",
        "app_version" => "1.0",
        "last_server_seq" => 0,
        "protocol_v" => newest
      },
      bytes: <<>>
    }

    Map.merge(
      %{
        phase: :await_hello,
        primary_epoch: 1,
        authenticated_device: %{device_id: "paired-device"},
        device_registry: :registry,
        noise: :noise,
        decrypt: fn :noise, "ciphertext" -> {:ok, "plaintext", :noise1} end,
        decode_client: fn "plaintext", _opts -> {:ok, hello} end,
        update_device: fn _store, "paired-device", %{last_seen: %DateTime{}} ->
          {:ok, %{device_id: "paired-device"}}
        end,
        attach_socket: fn :registry, "paired-device", _pid, profile_id: "main" -> :ok end,
        history_head: fn "main" -> {:ok, 0} end,
        read_frontier: fn "main" -> {:ok, 0} end,
        discover: fn -> {:ok, []} end
      },
      overrides
    )
  end

  # The push effects a write before the test's own may have left.
  defp flush_effects do
    receive do
      {:push_cursor, _profile, _seq} -> flush_effects()
      {:push_notify, _profile, _seq, _preview} -> flush_effects()
    after
      0 -> :ok
    end
  end

  defp restore_env(key, {:ok, value}), do: Application.put_env(:fermix_channels, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:fermix_channels, key)

  # The peer `Mobile.Router` names for every WebSocket: the session requires one.
  defp init_socket(opts),
    do: opts |> Map.new() |> Map.put_new(:peer, {127, 0, 0, 1}) |> SocketHandler.init()
end
