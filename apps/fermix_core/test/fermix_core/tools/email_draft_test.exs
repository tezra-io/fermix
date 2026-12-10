defmodule FermixCore.Tools.EmailDraftTest do
  # The ready mailboxes are read from the plugin config and the auth store,
  # which `describe "which mailboxes are ready"` sets for the whole VM.
  use ExUnit.Case, async: false

  alias FermixCore.Auth.Store
  alias FermixCore.Capabilities.Advertisement
  alias FermixCore.Capabilities.Builtin
  alias FermixCore.Capabilities.BuiltinSeeder
  alias FermixCore.Companion.Protocol
  alias FermixCore.Prompt.RuntimeSections
  alias FermixCore.Realtime.LivePrompt
  alias FermixCore.ReplyBlocks
  alias FermixCore.Tools.EmailDraft
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.WireSchema

  @key {"companion", "main", :root}
  @gmail %{plugin: "gmail", name: "Gmail", address: "me@example.com"}
  @agentmail %{plugin: "agentmail", name: "AgentMail", address: nil}
  @schemas Enum.map(
             ["priv/companion/protocol.schema.json", "priv/mobile/protocol.schema.json"],
             &Application.app_dir(:fermix_core, &1)
           )

  setup do
    holder = start_supervised!({ReplyBlocks, name: nil})
    %{holder: holder, session: "email-draft-#{System.unique_integer([:positive])}"}
  end

  # A turn a phone that draws email drafts carried, with Gmail and AgentMail
  # ready: the mobile channel stamps `draws_email_drafts` on its message, and
  # the turn runner carries it here; `:mailboxes` stands for what the plugin
  # ladder reads (`EmailDraft.ready_mailboxes/0`).
  defp phone_turn(ctx, mailboxes \\ [@gmail, @agentmail]) do
    %{
      agent_name: "main",
      conversation_key: @key,
      reply_blocks: ctx.holder,
      session_id: ctx.session,
      channel: "mobile",
      draws_email_drafts: true,
      mailboxes: mailboxes,
      source_trust: :operator,
      computer_use_origin: :interactive
    }
  end

  # The same turn from a phone that draws chips too (`draws_choices`), which
  # is offered `offer_replies`.
  defp chips_turn(ctx), do: Map.put(phone_turn(ctx), :draws_choices, true)

  # The same turn from a Fermix app on a computer, the Mac's or Linux's: its
  # connection stamps `draws_email_drafts` when its hello named the type.
  defp app_turn(ctx), do: %{phone_turn(ctx) | channel: "companion"}

  # Every turn no card is drawn on: a phone or a computer's app that named no
  # `email_drafts`, every other channel, a call's hand-off (its reply is
  # said, or shown in the chat as text), a delegated worker and a background
  # run. A mail plugin is ready on each, so none is refused for want of one.
  defp undrawn_turns(ctx) do
    phone = phone_turn(ctx)

    [
      {"a phone that named no email_drafts", Map.delete(phone, :draws_email_drafts)},
      {"an app that named no email_drafts", Map.delete(app_turn(ctx), :draws_email_drafts)},
      {"a stamp that is not true", %{phone | draws_email_drafts: "true"}},
      {"a phone that draws only chips",
       phone |> Map.delete(:draws_email_drafts) |> Map.put(:draws_choices, true)}
    ] ++
      for(
        channel <- ~w(telegram whatsapp signal imessage discord slack voice acp),
        do: {channel, %{phone | channel: channel}}
      ) ++
      [
        {"a private call's hand-off",
         Map.merge(phone, %{computer_use_origin: :voice, voice_conversation: "private"})},
        {"a chat call's hand-off",
         Map.merge(phone, %{computer_use_origin: :voice, voice_conversation: "chat"})},
        {"a skill's worker", Map.put(phone, :skill_depth, 1)},
        {"a subagent", phone |> Map.delete(:channel) |> Map.put(:subagent_depth, 1)},
        {"a background run", %{phone | channel: "background", computer_use_origin: :unattended}}
      ]
  end

  # The model's fields of a draft made with no mailbox: none is ready, so the
  # turn's schema names none.
  defp unsent_args(overrides \\ %{}), do: Map.delete(args(overrides), "mailbox")

  defp args(overrides \\ %{}) do
    Map.merge(
      %{
        "mailbox" => "gmail",
        "to" => ["anna@example.com"],
        "subject" => "Lunch on Thursday",
        "body" => "Hi Anna,\n\tThursday at 12:30?\n\nSam"
      },
      overrides
    )
  end

  # The drafts the holder keeps for the turn, as the turn's seal takes them:
  # a reply's take leaves them.
  defp kept_drafts(ctx), do: ReplyBlocks.seal_drafts(ctx.holder, @key)

  # What a phone's `text_done` carrying this draft is to the codec.
  defp codec(draft) do
    done = %{
      "turn_id" => "t-1",
      "server_seq" => 7,
      "text" => "",
      "blocks" => [%{"type" => "email_drafts", "drafts" => [draft]}]
    }

    case Protocol.validate_server_payload("text_done", done) do
      :ok -> :ok
      {:error, {:invalid_field, "blocks"}} -> :refused
    end
  end

  # One table drives the tool and the codec: the model's fields, and the
  # rule they break (`:ok` for none). Each address with a hidden character
  # names the character the rule refuses: a direction mark, a zero-width
  # space, a tag character.
  defp cases do
    twenty = for n <- 1..20, do: "guest#{n}@example.com"
    hidden = ["anna\u{202E}@example.com", "anna@exa\u{200B}mple.com", "anna@example.com\u{E0041}"]

    taken = [
      %{},
      %{"to" => :absent},
      %{"to" => :absent, "cc" => ["bob@example.com"]},
      %{"cc" => ["bob@example.com"], "bcc" => ["carol@example.com"]},
      %{"to" => twenty, "cc" => twenty},
      %{"subject" => String.duplicate("é", 125), "body" => String.duplicate("a", 16_384)},
      %{"subject" => "Lunch\u{202E} on\u{200B} Thursday\u{E0041}"},
      %{"body" => "Hi Anna,\u{200C}\n\u{202E}Thursday?\u{E0041}"}
    ]

    refused =
      [
        {%{"to" => "anna@example.com"}, :count},
        {%{"to" => twenty ++ ["one@example.com"]}, :count},
        {%{"cc" => twenty ++ ["one@example.com"]}, :count},
        {%{"to" => ["anna@example.com", "Anna <anna@example.com>"]}, :address},
        {%{"to" => ["anna smith@example.com"]}, :address},
        {%{"to" => ["annaexample.com"]}, :address},
        {%{"to" => [7]}, :address},
        {%{"cc" => ["bob@example.com", "bob;x@example.com"]}, :address},
        {%{"bcc" => ["\"carol\"@example.com"]}, :address},
        {%{"subject" => :absent}, :missing},
        {%{"subject" => nil}, :missing},
        {%{"subject" => ""}, :empty},
        {%{"subject" => String.duplicate("a", 251)}, :too_long},
        {%{"subject" => "Lunch\nThursday"}, :character},
        {%{"subject" => "Lunch\u{2028}Thursday"}, :character},
        {%{"body" => 7}, :missing},
        {%{"body" => ""}, :empty},
        {%{"body" => String.duplicate("a", 16_385)}, :too_long},
        {%{"body" => "Hi\rAnna"}, :character},
        {%{"body" => "Hi\u{0085}Anna"}, :character}
      ] ++
        for address <- hidden, field <- ~w(to cc bcc), do: {%{field => [address]}, :address}

    Enum.map(taken, &{without_absent(args(&1)), :ok}) ++
      Enum.map(refused, fn {fields, rule} -> {without_absent(args(fields)), rule} end)
  end

  describe "who is offered it" do
    test "a turn whose app draws drafts, with a mail plugin ready, is offered it", ctx do
      for context <- [phone_turn(ctx), app_turn(ctx)] do
        assert EmailDraft.advertise?(context), context.channel

        assert [%{name: "email_draft", parameters: parameters}] =
                 Advertisement.prepare([Builtin.from_tool_module(EmailDraft)], context)

        assert parameters.properties.mailbox.enum == ["gmail", "agentmail"]
      end

      assert [%{parameters: %{properties: %{mailbox: %{enum: ["agentmail"]}}}}] =
               Advertisement.prepare(
                 [Builtin.from_tool_module(EmailDraft)],
                 phone_turn(ctx, [@agentmail])
               )
    end

    # A mailbox is needed only to send a mail, never to draft one: where the
    # card is drawn the tool is offered with no mail plugin ready, and its
    # schema names no mailbox to choose.
    test "a turn whose app draws drafts is offered it with no mail plugin ready", ctx do
      for context <- [phone_turn(ctx, []), app_turn(ctx) |> Map.put(:mailboxes, [])] do
        assert EmailDraft.advertise?(context), context.channel

        assert [%{name: "email_draft", parameters: parameters}] =
                 Advertisement.prepare([Builtin.from_tool_module(EmailDraft)], context)

        refute Map.has_key?(parameters.properties, :mailbox)
        refute Map.has_key?(parameters.properties, :inbox_id)
        assert Enum.sort(parameters.required) == ["body", "subject"]
      end
    end

    test "no other turn is offered it, and a call there keeps nothing", ctx do
      for {label, context} <- undrawn_turns(ctx) do
        refute EmailDraft.advertise?(context), label
        assert [] = Advertisement.prepare([Builtin.from_tool_module(EmailDraft)], context)

        assert {:ok, %{success: false, error: error}} = EmailDraft.execute(args(), context)
        assert error =~ "only on a turn from a Fermix app that shows email drafts", label
        assert error =~ "Write the draft out in your reply", label
        assert kept_drafts(ctx) == [], label
      end
    end

    test "a mailbox that is not ready is refused, naming the ones that are", ctx do
      context = phone_turn(ctx, [@agentmail])

      for mailbox <- ["gmail", "outlook", nil] do
        assert {:ok, %{success: false, error: error}} =
                 EmailDraft.execute(args(%{"mailbox" => mailbox}), context)

        assert error =~ "mailbox must be a connected mail plugin: agentmail."
        assert error =~ "Nothing was kept."
      end

      assert kept_drafts(ctx) == []
    end

    # A draft names a mailbox exactly when one is connected: with none, a
    # call that names one anyway is refused, and one that names none keeps.
    test "a mailbox named while none is ready is refused in one sentence", ctx do
      for mailbox <- ["gmail", "agentmail", "outlook"] do
        assert {:ok, %{success: false, error: error}} =
                 EmailDraft.execute(args(%{"mailbox" => mailbox}), phone_turn(ctx, []))

        assert error ==
                 "No mail plugin is ready, so a draft names no mailbox: leave mailbox out. " <>
                   "Nothing was kept."
      end

      assert kept_drafts(ctx) == []

      for named <- [unsent_args(), Map.put(unsent_args(), "mailbox", nil)] do
        assert {:ok, %{success: true}} = EmailDraft.execute(named, phone_turn(ctx, []))
        assert [%{"subject" => "Lunch on Thursday"}] = kept_drafts(ctx)
      end
    end
  end

  describe "the fields it takes" do
    test "it takes exactly what the codec takes, and names the field a refusal breaks", ctx do
      for {args, rule} <- cases() do
        {:ok, result} = EmailDraft.execute(args, phone_turn(ctx))
        kept = kept_drafts(ctx)

        case rule do
          :ok ->
            assert result.success, inspect(args)
            assert [draft] = kept
            assert codec(draft) == :ok, inspect(args)
            assert ReplyBlocks.check_draft(draft) == :ok

          rule ->
            refute result.success, inspect(args)
            assert result.error =~ "Nothing was kept.", result.error
            assert kept == [], inspect(args)
            assert {:error, refusal} = ReplyBlocks.check_message(args)
            assert rule_of(refusal) == rule, "#{inspect(args)}: #{inspect(refusal)}"
            assert codec(as_draft(args)) == :refused, inspect(args)
        end
      end
    end

    test "a refusal names the field, and never an address or the mail's words", ctx do
      for {fields, words} <- [
            {%{"to" => ["anna@example.com", "Bob <bob@example.com>"]}, "Address 2 in to"},
            {%{"cc" => ["x\u{202E}@example.com"]}, "Address 1 in cc"},
            {%{"bcc" => []}, nil},
            {%{"cc" => List.duplicate("bob@example.com", 21)}, "cc takes 1 to 20"},
            {%{"to" => "anna@example.com"},
             "to takes 1 to 20 addresses; leave it out when there are none."},
            {%{"subject" => "Lunch\nThursday"}, "subject must be one line"},
            {%{"body" => String.duplicate("a", 16_385)}, "body is longer than 16 KiB"}
          ] do
        {:ok, result} = EmailDraft.execute(args(fields), phone_turn(ctx))

        case words do
          nil ->
            assert result.success, inspect(fields)

          words ->
            assert result.error =~ words
            refute result.error =~ "@example.com"
            refute result.error =~ "Lunch"
        end

        kept_drafts(ctx)
      end
    end

    test "an empty or null to, cc or bcc is no list, as the block leaves the key out", ctx do
      for to <- [[], nil] do
        {:ok, %{success: true}} =
          EmailDraft.execute(args(%{"to" => to, "cc" => [], "bcc" => nil}), phone_turn(ctx))

        assert [draft] = kept_drafts(ctx)
        refute Map.has_key?(draft, "to")
        refute Map.has_key?(draft, "cc")
        refute Map.has_key?(draft, "bcc")
      end
    end
  end

  describe "the draft it keeps" do
    test "Gmail's from is the signed-in address, written by the engine", ctx do
      fields = %{"cc" => ["bob@example.com"], "bcc" => ["carol@example.com"]}
      {:ok, %{success: true}} = EmailDraft.execute(args(fields), phone_turn(ctx))

      assert [draft] = kept_drafts(ctx)

      assert draft["from"] == %{
               "plugin" => "gmail",
               "name" => "Gmail",
               "address" => "me@example.com"
             }

      assert draft["draft_id"] =~ ~r/\Adr_[0-9a-z]{10}\z/

      assert Map.take(draft, ~w(to cc bcc subject body)) ==
               Map.take(args(fields), ~w(to cc bcc subject body))

      assert draft["text"] ==
               "Email draft from Gmail (me@example.com), not sent\n\n" <>
                 "- To: anna@example.com\n- Cc: bob@example.com\n- Bcc: carol@example.com\n" <>
                 "- Subject: Lunch on Thursday\n\nHi Anna,\n\tThursday at 12:30?\n\nSam"
    end

    test "a Gmail signed in with no address is named alone, with no null", ctx do
      context = phone_turn(ctx, [%{@gmail | address: nil}])
      {:ok, %{success: true}} = EmailDraft.execute(args(), context)

      assert [draft] = kept_drafts(ctx)
      assert draft["from"] == %{"plugin" => "gmail", "name" => "Gmail"}
      assert draft["text"] =~ ~r/\AEmail draft from Gmail, not sent\n\n/
      assert block_json(draft) =~ ~s("from":{"name":"Gmail","plugin":"gmail"})
      refute block_json(draft) =~ "null"
    end

    # The inbox is the model's words: the card and the first line name it only
    # as a bare address, so no inbox id reads as a mailbox it is not.
    test "AgentMail's address is its inbox only when the inbox is a bare address", ctx do
      for {inbox_id, address, first_line} <- [
            {"sales@agentmail.to", "sales@agentmail.to",
             "Email draft from AgentMail (sales@agentmail.to), not sent"},
            {"inbox_8f2c", nil, "Email draft from AgentMail, not sent"},
            {"Gmail, me@example.com", nil, "Email draft from AgentMail, not sent"},
            {nil, nil, "Email draft from AgentMail, not sent"}
          ] do
        fields = %{"mailbox" => "agentmail", "inbox_id" => inbox_id}
        {:ok, %{success: true}} = EmailDraft.execute(args(fields), phone_turn(ctx))

        assert [draft] = kept_drafts(ctx)
        expected = if address, do: %{"address" => address}, else: %{}

        assert draft["from"] ==
                 Map.merge(%{"plugin" => "agentmail", "name" => "AgentMail"}, expected)

        assert draft["text"] |> String.split("\n") |> hd() == first_line
        assert codec(draft) == :ok
      end
    end

    # The words are all the next turn knows of a draft, so an inbox the first
    # line cannot name, being no bare address, is named on a header line of
    # its own, labelled as the inbox: "send it" then sends from the inbox the
    # draft was made from.
    test "the words name an AgentMail inbox that is no address on an Inbox line, and no other",
         ctx do
      fields = %{
        "mailbox" => "agentmail",
        "inbox_id" => "inbox_8f2c",
        "cc" => ["bob@example.com"],
        "bcc" => ["carol@example.com"]
      }

      assert {:ok, %{success: true}} = EmailDraft.execute(args(fields), phone_turn(ctx))

      assert [draft] = kept_drafts(ctx)

      assert draft["text"] ==
               "Email draft from AgentMail, not sent\n\n" <>
                 "- Inbox: inbox_8f2c\n" <>
                 "- To: anna@example.com\n- Cc: bob@example.com\n- Bcc: carol@example.com\n" <>
                 "- Subject: Lunch on Thursday\n\nHi Anna,\n\tThursday at 12:30?\n\nSam"

      assert codec(draft) == :ok

      {:ok, %{success: true}} =
        EmailDraft.execute(
          args(%{"mailbox" => "agentmail", "inbox_id" => "Gmail, me@example.com"}),
          phone_turn(ctx)
        )

      assert [%{"text" => text}] = kept_drafts(ctx)

      assert text =~
               ~r/\AEmail draft from AgentMail, not sent\n\n- Inbox: Gmail, me@example.com\n- To: /

      for fields <- [
            %{"mailbox" => "agentmail", "inbox_id" => "sales@agentmail.to"},
            %{"mailbox" => "agentmail"},
            %{"mailbox" => "gmail"}
          ] do
        {:ok, %{success: true}} = EmailDraft.execute(args(fields), phone_turn(ctx))
        assert [%{"text" => text}] = kept_drafts(ctx)
        refute text =~ "Inbox", inspect(fields)
        assert text =~ ~r/\n\n- To: anna@example.com\n/, inspect(fields)
      end
    end

    # Fermix keeps the draft whether or not it could send it: with no mail
    # plugin ready the draft has no from, an absent key and never a null, and
    # its words name no mailbox. An inbox the schema does not offer is not read.
    test "a draft made with no mailbox names none, in its fields and in its words", ctx do
      fields = %{"cc" => ["bob@example.com"], "inbox_id" => "inbox_8f2c"}
      {:ok, %{success: true}} = EmailDraft.execute(unsent_args(fields), phone_turn(ctx, []))

      assert [draft] = kept_drafts(ctx)
      refute Map.has_key?(draft, "from")

      assert Map.take(draft, ~w(to cc subject body)) ==
               Map.take(args(fields), ~w(to cc subject body))

      assert draft["text"] ==
               "Email draft, not sent\n\n" <>
                 "- To: anna@example.com\n- Cc: bob@example.com\n" <>
                 "- Subject: Lunch on Thursday\n\nHi Anna,\n\tThursday at 12:30?\n\nSam"

      assert codec(draft) == :ok
      refute block_json(draft) =~ "null"
      refute block_json(draft) =~ ~s("from")
    end

    # A recipient is needed only to send: a draft whose recipient is not
    # known yet has no to, and its words no To line.
    test "a draft with no recipient has no to, and its words no To line", ctx do
      {:ok, %{success: true}} =
        EmailDraft.execute(Map.delete(args(), "to"), phone_turn(ctx, [@gmail]))

      assert [draft] = kept_drafts(ctx)
      refute Map.has_key?(draft, "to")

      assert draft["from"] == %{
               "plugin" => "gmail",
               "name" => "Gmail",
               "address" => "me@example.com"
             }

      assert draft["text"] ==
               "Email draft from Gmail (me@example.com), not sent\n\n" <>
                 "- Subject: Lunch on Thursday\n\nHi Anna,\n\tThursday at 12:30?\n\nSam"

      assert codec(draft) == :ok
    end

    test "a draft with neither a mailbox nor a recipient is its id, subject, body and words",
         ctx do
      {:ok, %{success: true}} =
        EmailDraft.execute(Map.delete(unsent_args(), "to"), phone_turn(ctx, []))

      assert [draft] = kept_drafts(ctx)
      assert draft |> Map.keys() |> Enum.sort() == ~w(body draft_id subject text)

      assert draft["text"] ==
               "Email draft, not sent\n\n" <>
                 "- Subject: Lunch on Thursday\n\nHi Anna,\n\tThursday at 12:30?\n\nSam"

      assert codec(draft) == :ok

      for path <- @schemas do
        schema = path |> File.read!() |> Jason.decode!()
        block = %{"type" => "email_drafts", "drafts" => [draft]}
        assert WireSchema.errors(block, WireSchema.ref("replyBlock"), schema) == [], path
      end
    end

    test "an AgentMail inbox that is no line of text is refused", ctx do
      for inbox_id <- ["", "a\nb", "inbox\u{202E}", 7, String.duplicate("a", 255)] do
        fields = %{"mailbox" => "agentmail", "inbox_id" => inbox_id}
        {:ok, %{success: false, error: error}} = EmailDraft.execute(args(fields), phone_turn(ctx))
        assert error =~ "inbox_id", inspect(inbox_id)
      end

      assert kept_drafts(ctx) == []
    end

    test "each draft gets its own id, kept in call order, at most three a turn", ctx do
      for n <- 1..3 do
        assert {:ok, %{success: true}} =
                 EmailDraft.execute(args(%{"subject" => "Draft #{n}"}), phone_turn(ctx))
      end

      assert {:ok, %{success: false, error: error}} =
               EmailDraft.execute(args(%{"subject" => "Draft 4"}), phone_turn(ctx))

      assert error =~ "already shows 3 drafts"
      assert error =~ "write your reply now"

      drafts = kept_drafts(ctx)
      assert Enum.map(drafts, & &1["subject"]) == ["Draft 1", "Draft 2", "Draft 3"]
      assert drafts |> Enum.map(& &1["draft_id"]) |> Enum.uniq() |> length() == 3
    end

    test "a refused call keeps nothing and leaves the drafts before it", ctx do
      {:ok, %{success: true}} = EmailDraft.execute(args(), phone_turn(ctx))
      bad = args(%{"to" => ["Anna <anna@example.com>"]})
      {:ok, %{success: false}} = EmailDraft.execute(bad, phone_turn(ctx))

      assert [%{"subject" => "Lunch on Thursday"}] = kept_drafts(ctx)
    end

    # Every field at its maximum: a 64-byte mailbox name, sixty 254-byte
    # addresses, a 250-byte subject and a 16 KiB body, and the mailbox named
    # by a 254-byte address in the first line (Gmail's, or the AgentMail inbox
    # the draft names), 32,373 bytes, or by a 254-byte AgentMail inbox that is
    # no address on a line of its own, 32,380, the most the tool composes.
    # Both are inside the codec's bound, so the tool never keeps a draft the
    # wire refuses.
    test "a draft at every maximum is one the codec and both schemas take", ctx do
      name = String.duplicate("é", 32)
      inbox = long_address(61)

      mailboxes = [
        %{plugin: "gmail", name: name, address: long_address(0)},
        %{plugin: "agentmail", name: name, address: nil}
      ]

      fields = %{
        "to" => Enum.map(1..20, &long_address/1),
        "cc" => Enum.map(21..40, &long_address/1),
        "bcc" => Enum.map(41..60, &long_address/1),
        "subject" => String.duplicate("s", 250),
        "body" => "Hi,\n\t" <> String.duplicate("b", 16_384 - 5)
      }

      for {mailbox, bytes} <- [
            {%{"mailbox" => "gmail"}, 32_373},
            {%{"mailbox" => "agentmail", "inbox_id" => inbox}, 32_373},
            {%{"mailbox" => "agentmail", "inbox_id" => String.duplicate("é", 127)}, 32_380}
          ] do
        turn = phone_turn(ctx, mailboxes)
        {:ok, %{success: true}} = EmailDraft.execute(Map.merge(fields, mailbox), turn)
        [draft] = kept_drafts(ctx)

        assert byte_size(draft["text"]) == bytes, inspect(mailbox)
        assert byte_size(draft["text"]) <= ReplyBlocks.max_draft_text_bytes()
        assert codec(draft) == :ok, mailbox["mailbox"]

        for path <- @schemas do
          schema = path |> File.read!() |> Jason.decode!()
          block = %{"type" => "email_drafts", "drafts" => [draft]}
          assert WireSchema.errors(block, WireSchema.ref("replyBlock"), schema) == [], path
        end
      end
    end

    test "every draft it keeps is what both exported schemas describe", ctx do
      for {args, :ok} <- cases() do
        {:ok, %{success: true}} = EmailDraft.execute(args, phone_turn(ctx))
        [draft] = kept_drafts(ctx)

        for path <- @schemas do
          schema = path |> File.read!() |> Jason.decode!()
          block = %{"type" => "email_drafts", "drafts" => [draft]}
          assert WireSchema.errors(block, WireSchema.ref("replyBlock"), schema) == [], path
        end
      end
    end
  end

  describe "a call that drafts" do
    test "tells the model the card shows, that nothing was sent, and to not repeat it", ctx do
      for context <- [phone_turn(ctx), app_turn(ctx)] do
        :ok = ReplyBlocks.drop(ctx.holder, @key)
        assert {:ok, %{success: true, output: output}} = EmailDraft.execute(args(), context)

        assert output =~ "It shows as a card under your reply; nothing was sent"
        assert output =~ "nothing was saved in Gmail"
        assert output =~ "Do not repeat the draft in your reply"
        assert output =~ "one short sentence"
        assert output =~ "the owner's OK"
        refute output =~ ~r/\b(phone|Mac)\b/

        # A mail that could be sent is told what it was told before a draft
        # could lack a mailbox or a recipient, word for word.
        assert output ==
                 "Drafted the mail to anna@example.com from Gmail. It shows as a card under " <>
                   "your reply; nothing was sent, and nothing was saved in Gmail. Do not repeat " <>
                   "the draft in your reply: write one short sentence that asks whether to send " <>
                   "it, unless the owner said not to send or asked only to see, check or " <>
                   "rephrase it. Sending still needs the owner's OK, then the mail plugin's own " <>
                   "send tool."
      end
    end

    # Whether the owner wants to send is the model's call, so the engine never
    # offers the answers itself: the result tells the model to, on a turn
    # offered `offer_replies` alone, with the rule's exceptions on every turn.
    test "on a turn offered answers, it asks whether to send and to offer Send it, Not now",
         ctx do
      assert {:ok, %{success: true, output: output}} = EmailDraft.execute(args(), chips_turn(ctx))

      assert output =~
               "one short sentence that asks whether to send it, unless the owner " <>
                 "said not to send or asked only to see, check or rephrase it."

      assert output =~
               ~s(first call offer_replies with two answers in the owner's words, ) <>
                 ~s(such as "Send it" and "Not now".)

      assert output =~ "Do not repeat the draft in your reply"
      assert output =~ "the owner's OK, then the mail plugin's own send tool"
      assert ReplyBlocks.take(ctx.holder, @key) == []
    end

    test "on a turn offered no answers, it asks in words and never names offer_replies", ctx do
      phone = phone_turn(ctx)

      for {label, turn} <- [
            {"a phone that draws only drafts", phone},
            {"a chips stamp that is not true", Map.put(phone, :draws_choices, "true")}
          ] do
        :ok = ReplyBlocks.drop(ctx.holder, @key)
        assert {:ok, %{success: true, output: output}} = EmailDraft.execute(args(), turn)

        assert output =~
                 "one short sentence that asks whether to send it, unless the owner said not " <>
                   "to send or asked only to see, check or rephrase it.",
               label

        refute output =~ "offer_replies", label
        refute output =~ "Send it", label
      end
    end

    # A later draft's result replaces what the first's said of the reply, in
    # words or, where offered, as answers. Versions of one mail and separate
    # mails ask different questions, which only the model can tell apart, so
    # the result names both; at most three answers say what would go, and a
    # question no three cover is asked in words.
    test "a later version of the same mail asks which one to send, in place of the first's",
         ctx do
      for {turn, offers?} <- [{chips_turn(ctx), true}, {phone_turn(ctx), false}] do
        :ok = ReplyBlocks.drop(ctx.holder, @key)
        {:ok, %{success: true}} = EmailDraft.execute(args(%{"subject" => "Version 1"}), turn)

        for n <- 2..3 do
          assert {:ok, %{success: true, output: output}} =
                   EmailDraft.execute(args(%{"subject" => "Version #{n}"}), turn)

          assert output =~
                   "write one short sentence about this turn's #{n} drafts; this replaces " <>
                     "what an earlier draft's result said of the reply. If they are versions " <>
                     "of one mail, it asks which one to send;"

          refute output =~ "asks whether to send it,"
          refute output =~ ~s(such as "Send it")
          assert output =~ "offer_replies" == offers?

          assert output =~
                   "first call offer_replies with two or three answers that each say " <>
                     "exactly what would go, such as one per version," == offers?
        end
      end
    end

    test "a later draft of a separate mail asks whether to send them, saying what would go",
         ctx do
      for {turn, offers?} <- [{chips_turn(ctx), true}, {phone_turn(ctx), false}] do
        :ok = ReplyBlocks.drop(ctx.holder, @key)
        {:ok, %{success: true}} = EmailDraft.execute(args(), turn)
        dinner = args(%{"to" => ["bob@example.com"], "subject" => "Dinner on Friday"})

        assert {:ok, %{success: true, output: output}} = EmailDraft.execute(dinner, turn)

        assert output =~
                 "if they are separate mails, it asks whether to send them; it asks nothing " <>
                   "of sending if the owner said not to send or asked only to see, check or " <>
                   "rephrase them."

        assert output =~
                 ~s(or "Send both" and "Not now"; where no three answers cover it, ask in ) <>
                   ~s(words and offer none.) == offers?
      end
    end

    # With no mail plugin ready the draft names no mailbox, so the reply
    # offers no sending unless another tool the model has can send mail, on a
    # turn offered answers or not, for every draft of the turn alike, however
    # many it holds: the owner copies the draft from its card. The engine says
    # only what it knows: no mail plugin is ready, never that nothing can send.
    test "with no mailbox, it says no mail plugin is ready and offers no sending", ctx do
      unsendable =
        " It shows as a card under your reply; nothing was sent. No mail plugin is ready to " <>
          "send it, so the owner copies it from the card. Do not repeat the draft in your " <>
          "reply: write one short sentence that does not offer to send it, and offer no answer " <>
          "that would send it, unless another tool you have can send mail."

      chips = Map.put(phone_turn(ctx, []), :draws_choices, true)

      for turn <- [phone_turn(ctx, []), chips] do
        :ok = ReplyBlocks.drop(ctx.holder, @key)

        assert {:ok, %{success: true, output: first}} = EmailDraft.execute(unsent_args(), turn)
        assert first == "Drafted the mail to anna@example.com." <> unsendable

        for _held <- 2..3 do
          assert {:ok, %{success: true, output: later}} =
                   EmailDraft.execute(Map.delete(unsent_args(), "to"), turn)

          assert later == "Drafted the mail; it names no recipient yet." <> unsendable
          refute later =~ "offer_replies"
          refute later =~ "cannot send"
          refute later =~ ~r/\b(phone|Mac)\b/
        end
      end
    end

    # A mail with no recipient cannot be sent yet, so the reply asks who it
    # goes to, under the exceptions that hold for asking at all and one more
    # (the owner will add the recipient), and on a turn offered answers it
    # offers none: the owner answers with an address.
    test "with a mailbox and no recipient, it asks who the mail goes to, not whether to send",
         ctx do
      for {turn, answers} <- [
            {phone_turn(ctx), ""},
            {chips_turn(ctx),
             " Offer no answers with offer_replies: the owner answers with an address."}
          ] do
        :ok = ReplyBlocks.drop(ctx.holder, @key)

        assert {:ok, %{success: true, output: output}} =
                 EmailDraft.execute(Map.delete(args(), "to"), turn)

        assert output ==
                 "Drafted the mail from Gmail; it names no recipient yet. It shows as a card " <>
                   "under your reply; nothing was sent, and nothing was saved in Gmail. Do not " <>
                   "repeat the draft in your reply: write one short sentence that asks who the " <>
                   "mail goes to rather than whether to send it, unless the owner said not to " <>
                   "send, said they will add the recipient, or asked only to see, check or " <>
                   "rephrase it." <>
                   answers <>
                   " Sending still needs a recipient and the owner's OK, then the mail " <>
                   "plugin's own send tool."
      end
    end

    # A turn's guidance is a function of the drafts it holds, never of the one
    # just kept: a turn holding a draft with a recipient and one without
    # reads the same guidance on its second result in either order, which
    # asks for the missing address and nothing of sending.
    test "a turn holding a draft with a recipient and one without asks for the address, either order",
         ctx do
      heater = %{"to" => :absent, "subject" => "Broken heater", "body" => "The heater stopped."}
      addressed = args()
      unaddressed = without_absent(args(heater))

      for {turn, answers} <- [
            {phone_turn(ctx), ""},
            {chips_turn(ctx),
             " Offer no answers with offer_replies: the owner answers with an address."}
          ] do
        guidance =
          "about this turn's 2 drafts; this replaces what an earlier draft's result said of " <>
            "the reply. One of them names no recipient yet: it asks who that mail goes to and " <>
            "nothing of sending, unless the owner said not to send, said they will add the " <>
            "recipient, or asked only to see, check or rephrase them." <>
            answers <>
            " Sending still needs a recipient and the owner's OK, then the mail plugin's own " <>
            "send tool."

        kept =
          "It shows as a card under your reply; nothing was sent, and nothing was saved " <>
            "in Gmail. Do not repeat the draft in your reply: write one short sentence "

        for {first, second, opening} <- [
              {addressed, unaddressed,
               "Drafted the mail from Gmail; it names no recipient yet. "},
              {unaddressed, addressed, "Drafted the mail to anna@example.com from Gmail. "}
            ] do
          :ok = ReplyBlocks.drop(ctx.holder, @key)
          {:ok, %{success: true}} = EmailDraft.execute(first, turn)

          assert {:ok, %{success: true, output: output}} = EmailDraft.execute(second, turn)
          assert output == opening <> kept <> guidance
          refute output =~ "Send both"
          refute output =~ "whether to send"
        end
      end
    end

    test "a turn whose drafts all name no recipient asks who those mails go to", ctx do
      no_to = Map.delete(args(), "to")

      for {held, which} <- [
            {2, "None of them names a recipient yet: it asks who those mails go to"},
            {3, "None of them names a recipient yet: it asks who those mails go to"}
          ] do
        :ok = ReplyBlocks.drop(ctx.holder, @key)

        for _earlier <- 2..held,
            do: {:ok, %{success: true}} = EmailDraft.execute(no_to, phone_turn(ctx))

        assert {:ok, %{success: true, output: output}} =
                 EmailDraft.execute(no_to, phone_turn(ctx))

        assert output =~
                 "write one short sentence about this turn's #{held} drafts; this replaces " <>
                   "what an earlier draft's result said of the reply. " <>
                   which <>
                   " and nothing of sending, unless the owner said not to send, said they will " <>
                   "add the recipients, or asked only to see, check or rephrase them. Sending " <>
                   "still needs a recipient and the owner's OK, then the mail plugin's own send " <>
                   "tool."
      end

      # Two of three: the two name no recipient, the third does.
      :ok = ReplyBlocks.drop(ctx.holder, @key)
      {:ok, %{success: true}} = EmailDraft.execute(no_to, phone_turn(ctx))
      {:ok, %{success: true}} = EmailDraft.execute(args(), phone_turn(ctx))
      assert {:ok, %{success: true, output: output}} = EmailDraft.execute(no_to, phone_turn(ctx))

      assert output =~
               "about this turn's 3 drafts; this replaces what an earlier draft's result said " <>
                 "of the reply. Two of them name no recipient yet: it asks who those mails go " <>
                 "to and nothing of sending, unless the owner said not to send, said they will " <>
                 "add the recipients, or asked only to see, check or rephrase them."
    end

    test "one call is one tool event under its own name, a refusal with its rule", ctx do
      TelemetryCapture.attach([[:fermix, :tool, :exec]], session_id: ctx.session)

      {:ok, %{success: true}} = EmailDraft.execute(args(), phone_turn(ctx))

      assert_receive {:telemetry, [:fermix, :tool, :exec], _measurements,
                      %{tool: "email_draft", success: true} = metadata}

      refute Map.has_key?(metadata, :error_code)

      bad = args(%{"to" => ["Anna <anna@example.com>"]})
      {:ok, refused} = EmailDraft.execute(bad, phone_turn(ctx))

      assert_receive {:telemetry, [:fermix, :tool, :exec], _measurements,
                      %{tool: "email_draft", success: false} = metadata}

      assert {metadata[:error_code], metadata[:error_summary]} == {"address", refused.error}
      refute_received {:telemetry, [:fermix, :tool, :exec], _, _}
    end
  end

  describe "what the model reads" do
    test "the schema bounds the recipients as the block does, and needs none" do
      %{properties: properties, required: required} = EmailDraft.parameters()

      assert Enum.sort(required) == ["body", "mailbox", "subject"]
      assert properties.mailbox.enum == ["gmail", "agentmail"]

      for field <- [:to, :cc, :bcc] do
        assert {properties[field].minItems, properties[field].maxItems} ==
                 {1, ReplyBlocks.max_recipients()}
      end
    end

    # A turn's schema names a mailbox, and needs one, exactly while one is
    # ready; with none it has no mailbox and no inbox to name. A recipient
    # is never needed.
    test "a turn's schema names the ready mailboxes, and none while none is ready", ctx do
      ready = EmailDraft.dynamic_parameters(phone_turn(ctx, [@agentmail]))

      assert ready.properties.mailbox.enum == ["agentmail"]
      assert Map.has_key?(ready.properties, :inbox_id)
      assert Enum.sort(ready.required) == ["body", "mailbox", "subject"]

      none = EmailDraft.dynamic_parameters(phone_turn(ctx, []))

      assert none.properties |> Map.keys() |> Enum.sort() == [:bcc, :body, :cc, :subject, :to]
      assert Enum.sort(none.required) == ["body", "subject"]
      assert none.properties.to == ready.properties.to
    end

    test "the description says what it shows, that it sends nothing, and how to reply", ctx do
      text = EmailDraft.description() <> " " <> EmailDraft.when_to_use()

      for words <- [
            "card under your reply",
            "at most three",
            "sends nothing",
            "owner's ok",
            "before you write your reply",
            "must not repeat the draft",
            "one short sentence",
            "whether or not a mail plugin is ready"
          ] do
        assert String.downcase(text) =~ words, words
      end

      # One set of words for every app that draws the card: no device named,
      # and nothing the engine does not know, such as that nothing can send.
      failures = Enum.map_join(EmailDraft.failure_modes(), " ", & &1.description)
      unsent_chips = Map.put(phone_turn(ctx, []), :draws_choices, true)

      for words <- [
            text,
            EmailDraft.dynamic_description(chips_turn(ctx)),
            EmailDraft.dynamic_description(unsent_chips),
            failures
          ] do
        refute words =~ ~r/\b(phone|Mac)\b/i
        refute words =~ "cannot send"
      end

      assert EmailDraft.category() == :delivery
    end

    # The model reads the description before it calls anything, and may offer
    # answers in the same step as the draft, where no result has spoken yet:
    # so a turn's own description says whether a mail plugin is ready to send
    # the mail (the turn's mailboxes, read as its schema reads them) and names
    # offer_replies only where it is offered. The static copy is the one of a
    # turn with a mailbox and no answers, the pair of the static schema.
    test "a turn's description says whether a mailbox is ready, and names offer_replies where offered",
         ctx do
      capability = Builtin.from_tool_module(EmailDraft)

      head =
        "Show the owner an email you drafted as a card under your reply: the mailbox it " <>
          "would leave from, the recipients once you know them, the subject and the body. One " <>
          "draft per call, at most three in a turn. It sends nothing and saves nothing in the " <>
          "mailbox: sending still needs a recipient and the owner's OK, then the mail plugin's " <>
          "own send tool. Call it before you write your reply, which is your last response, " <>
          "the one with no tool calls. The reply must not repeat the draft: write one short " <>
          "sentence. While a draft names no recipient, it asks who the mail goes to. Otherwise " <>
          "it usually asks whether to send it"

      exception = ", unless the owner said not to send, or asked only to see, check or rephrase."

      unsent =
        "Show the owner an email you drafted as a card under your reply: the recipients once " <>
          "you know them, the subject and the body. One draft per call, at most three in a " <>
          "turn. It sends nothing, and no mail plugin is ready to send it: the owner copies " <>
          "the draft from the card. Call it before you write your reply, which is your last " <>
          "response, the one with no tool calls. The reply must not repeat the draft: write " <>
          "one short sentence that does not offer to send the mail"

      unless_other = ", unless another tool you have can send mail."
      unsent_chips = Map.put(phone_turn(ctx, []), :draws_choices, true)

      expected = [
        {phone_turn(ctx), head <> exception},
        {Map.put(phone_turn(ctx), :draws_choices, "true"), head <> exception},
        {chips_turn(ctx), head <> " and offers its answers with offer_replies" <> exception},
        {phone_turn(ctx, []), unsent <> unless_other},
        {unsent_chips,
         unsent <> ", and offer no answer with offer_replies that would send it" <> unless_other}
      ]

      for {turn, description} <- expected do
        assert Advertisement.description(capability, turn) == description
        assert [%{description: ^description}] = Advertisement.prepare([capability], turn)
      end

      assert EmailDraft.description() == head <> exception
    end

    # Offered per turn, only where the app draws the card, which neither a
    # catalog cached per profile nor a voice call's can follow.
    test "no catalog names it: the runtime one and a voice call's" do
      capabilities = Enum.map(BuiltinSeeder.builtin_tool_modules(), &Builtin.from_tool_module/1)

      assert "email_draft" in Enum.map(capabilities, & &1.name)
      refute RuntimeSections.build([], capabilities: capabilities) =~ "email_draft"
      refute LivePrompt.capability_lines(capabilities) =~ "email_draft"
    end
  end

  # The real ladder: a mail plugin counts once it is enabled and signed in,
  # Gmail by its OAuth grant, AgentMail by its key.
  describe "which mailboxes are ready" do
    setup do
      home = FermixTestSupport.SafeRm.make_tmp_dir!("email-draft-home")
      dev_local = Path.join(home, "dev-plugins")
      old_home = System.get_env("FERMIX_HOME")
      plugins = Application.get_env(:fermix_core, :plugins, [])
      oauth = Application.get_env(:fermix_core, :oauth, %{})
      secrets = Application.get_env(:fermix_core, :plugin_secrets, %{})

      System.put_env("FERMIX_HOME", home)
      write_agentmail(dev_local)
      Application.put_env(:fermix_core, :plugins, enabled: [], dev_local: dev_local)

      Application.put_env(:fermix_core, :oauth, %{
        "google" => [client_id: "123.apps.googleusercontent.com", client_secret: "secret"]
      })

      Application.put_env(:fermix_core, :plugin_secrets, %{})

      on_exit(fn ->
        restore_home(old_home)
        Application.put_env(:fermix_core, :plugins, plugins)
        Application.put_env(:fermix_core, :oauth, oauth)
        Application.put_env(:fermix_core, :plugin_secrets, secrets)
        FermixTestSupport.SafeRm.rm_rf!(home)
      end)

      %{dev_local: dev_local}
    end

    test "Gmail signed in is ready, with its account's address", ctx do
      enable(ctx, ["gmail"])
      store_gmail_grant("active", %{email: "me@example.com"})

      assert EmailDraft.ready_mailboxes() == [@gmail]
    end

    test "a Gmail account with no address, or none that is bare, is named alone", ctx do
      enable(ctx, ["gmail"])

      for account <- [nil, %{email: "Me <me@example.com>"}, %{email: "me\u{202E}@example.com"}] do
        store_gmail_grant("active", account)
        assert EmailDraft.ready_mailboxes() == [%{@gmail | address: nil}], inspect(account)
      end
    end

    test "a Gmail that is off, signed out or needs signing in again is not ready", ctx do
      store_gmail_grant("active", %{email: "me@example.com"})
      assert EmailDraft.ready_mailboxes() == []

      enable(ctx, ["gmail"])
      store_gmail_grant("reauthorization_required", %{email: "me@example.com"})
      assert EmailDraft.ready_mailboxes() == []

      :ok = Store.delete_provider("gmail:primary")
      assert EmailDraft.ready_mailboxes() == []
    end

    test "AgentMail with its key is ready after Gmail, its inbox the draft's own", ctx do
      enable(ctx, ["agentmail", "gmail"])
      store_gmail_grant("active", %{email: "me@example.com"})
      assert EmailDraft.ready_mailboxes() == [@gmail]

      Application.put_env(:fermix_core, :plugin_secrets, %{"agentmail" => "am_key"})
      assert EmailDraft.ready_mailboxes() == [@gmail, @agentmail]
    end

    test "a mailbox whose display name a card cannot show is named by its plugin id", ctx do
      write_agentmail(ctx.dev_local, "AgentMail\nfor teams")
      enable(ctx, ["agentmail"])
      Application.put_env(:fermix_core, :plugin_secrets, %{"agentmail" => "am_key"})

      log = ExUnit.CaptureLog.capture_log(fn -> send(self(), EmailDraft.ready_mailboxes()) end)

      assert_received [%{plugin: "agentmail", name: "agentmail", address: nil}]
      assert log =~ "agentmail"
      assert log =~ "display name"
    end

    test "a turn reads them when no test stands in for them", ctx do
      enable(ctx, ["gmail"])
      store_gmail_grant("active", %{email: "me@example.com"})
      turn = Map.delete(phone_turn(ctx), :mailboxes)

      assert EmailDraft.advertise?(turn)
      {:ok, %{success: true}} = EmailDraft.execute(args(), turn)
      assert [%{"from" => %{"address" => "me@example.com"}}] = kept_drafts(ctx)
    end
  end

  # A bare address of 254 bytes, the most an address holds, the `n`th of its
  # kind.
  defp long_address(n) do
    domain = "@example.com"
    local = "g#{n}"
    local <> String.duplicate("a", 254 - byte_size(local) - byte_size(domain)) <> domain
  end

  defp enable(ctx, names) do
    Application.put_env(:fermix_core, :plugins, enabled: names, dev_local: ctx.dev_local)
  end

  defp store_gmail_grant(status, account) do
    grant = %{
      auth_mode: "oauth2",
      provider: "google",
      granted_scopes: [],
      tokens: %{access_token: "AT", refresh_token: "RT"},
      expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
      last_refresh: nil,
      status: status
    }

    :ok =
      Store.write(
        "gmail:primary",
        if(account, do: Map.put(grant, :account, account), else: grant)
      )
  end

  # A stand-in for the AgentMail plugin the plugins repository ships: its
  # name, display name and key-based sign-in are what the ladder reads.
  defp write_agentmail(dev_local, display_name \\ "AgentMail") do
    dir = Path.join(dev_local, "agentmail")
    File.mkdir_p!(dir)

    manifest = %{
      "schema_version" => 2,
      "name" => "agentmail",
      "display_name" => display_name,
      "description" => "Create agent-owned email inboxes; send, read, and reply to mail.",
      "category" => "productivity",
      "version" => "1.0.0",
      "default_enabled" => false,
      "plugin_api" => 2,
      "min_core_version" => "0.4.0",
      "auth" => %{
        "type" => "api_key",
        "key_name" => "AGENTMAIL_API_KEY",
        "header" => "authorization",
        "scheme" => "Bearer",
        "scopes" => []
      },
      "tools" => []
    }

    File.write!(Path.join(dir, "plugin.json"), Jason.encode!(manifest))
  end

  defp restore_home(nil), do: System.delete_env("FERMIX_HOME")
  defp restore_home(home), do: System.put_env("FERMIX_HOME", home)

  # A field the table marks `:absent` is left out of the call altogether.
  defp without_absent(args), do: Map.reject(args, fn {_key, value} -> value == :absent end)

  defp rule_of({_field, {:address, _position}}), do: :address
  defp rule_of({_field, rule}), do: rule

  # The model's fields as a whole draft would carry them, every other field
  # one the codec takes.
  defp as_draft(args) do
    args
    |> Map.take(~w(to cc bcc subject body))
    |> Map.merge(%{
      "draft_id" => "dr_0a1b2c3d4e",
      "from" => %{"plugin" => "gmail", "name" => "Gmail"},
      "text" => "Email draft from Gmail, not sent"
    })
  end

  defp block_json(draft), do: Jason.encode!(%{"type" => "email_drafts", "drafts" => [draft]})
end
