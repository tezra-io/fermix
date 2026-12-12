defmodule FermixCore.Tools.OfferRepliesTest do
  use ExUnit.Case, async: true

  alias FermixCore.Capabilities.Advertisement
  alias FermixCore.Capabilities.Builtin
  alias FermixCore.Capabilities.BuiltinSeeder
  alias FermixCore.Companion.Protocol
  alias FermixCore.Prompt.RuntimeSections
  alias FermixCore.Realtime.LivePrompt
  alias FermixCore.ReplyBlocks
  alias FermixCore.Tools.OfferReplies
  alias FermixTestSupport.TelemetryCapture

  @key {"companion", "main", :root}

  setup do
    holder = start_supervised!({ReplyBlocks, name: nil})
    %{holder: holder, session: "offer-replies-#{System.unique_integer([:positive])}"}
  end

  # A turn a phone that draws chips carried: the mobile channel stamps
  # `draws_choices` on its message, and the turn runner carries it here.
  defp phone_turn(ctx) do
    %{
      agent_name: "main",
      conversation_key: @key,
      reply_blocks: ctx.holder,
      session_id: ctx.session,
      channel: "mobile",
      draws_choices: true,
      source_trust: :operator,
      computer_use_origin: :interactive
    }
  end

  # A turn a Fermix app on a computer carried, the Mac's or Linux's: its
  # connection stamps `draws_choices` when its hello named `choices`.
  defp app_turn(ctx), do: %{phone_turn(ctx) | channel: "companion"}

  # Every turn whose reply no app draws chips under: a phone or a computer's
  # app that named no `choices`, every other channel, a call's hand-off (its
  # reply is said, or shown in the chat as text), a delegated worker, a
  # background run.
  defp undrawn_turns(ctx) do
    phone = phone_turn(ctx)

    [
      {"a phone that named no choices", Map.delete(phone, :draws_choices)},
      {"an app that named no choices", Map.delete(app_turn(ctx), :draws_choices)},
      {"a stamp that is not true", %{phone | draws_choices: "true"}}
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

  # One table drives the tool and the codec: each list of answers, and the
  # rule it breaks (`:ok` for none).
  defp cases do
    taken = [
      ["Yes", "No"],
      ["Book Thursday", "Friday instead", "Not now"],
      ["Café à 8 h", "Ça marche", "Pas ce soir"],
      [String.duplicate("é", 32), "No"],
      [String.duplicate("😀", 32), "No"],
      ["Book it: 12:30", "Send it (now)"],
      ["Not now", "Love it \u{2764}", "Sounds good \u{1F44D}"],
      ["S\u{00ED}, ma\u{00F1}ana", "Si\u{0301}, man\u{0303}ana"],
      ["\u{306F}\u{3044}", "\u{0928}\u{092E}\u{0938}\u{094D}\u{0924}\u{0947}", "Yes\u{0378}x"],
      ["Approve it", "Deny all", "Always"]
    ]

    marks = for mark <- ~w(* _ ` ~ [ ] < > | #), do: {["Yes", "No #{mark} thanks"], :character}

    # A character the owner cannot see (`ReplyBlocks.unseen?/1`), U+FE0F of
    # an emoji among them, so a heart with its selector is refused.
    unseen =
      for char <- [
            "\u{FE0F}",
            "\u{3164}",
            "\u{2800}",
            "\u{E0080}",
            "\u{F8FF}",
            "\u{034F}",
            "\u{180B}",
            "\u{2065}",
            "\u{FFF0}"
          ],
          do: {["Yes", "Yes#{char}x"], :character}

    card_answers =
      for answer <- ["Approve", "Deny", "Always allow", "approve", "DENY", "always Allow"],
          do: {["Not now", answer], :card_answer}

    Enum.map(taken, &{&1, :ok}) ++
      unseen ++
      card_answers ++
      [
        {["Book it" <> String.duplicate("\u{E0100}", 25), "Not now"], :character},
        {["Love it \u{2764}\u{FE0F}", "Not now"], :character}
      ] ++
      [
        {["Yes"], :count},
        {["Yes", "No", "Maybe", "Later"], :count},
        {[], :count},
        {"Yes", :count},
        {nil, :count},
        {["Yes", 7], :not_text},
        {["Yes", nil], :not_text},
        {["Yes", <<0xFF, 0xFE>>], :not_text},
        {["Yes", ""], :empty},
        {["Yes", String.duplicate("a", 33)], :too_long},
        {["Yes", String.duplicate("😀", 33)], :too_long},
        {["Yes", " No"], :edge_space},
        {["Yes", "No "], :edge_space},
        {["Yes", "No\u00A0thanks"], :character},
        {["Yes", "No\u3000thanks"], :character},
        {["Yes", "No\tthanks"], :character},
        {["Yes", "No\nthanks"], :character},
        {["Yes", "No\u0085thanks"], :character},
        {["Yes", "No\u200Bthanks"], :character},
        {["Yes", "No\u200Dthanks"], :character},
        {["Yes", "\u202ENo"], :character},
        {["Yes", "No\u2028thanks"], :character},
        {["Yes", "No\u2029thanks"], :character},
        {["Yes", "See http://example.com"], :link},
        {["Yes", "ftp://x"], :link},
        {["Yes", "WWW.Example"], :link},
        {["Yes", "go to www.x"], :link},
        {["Yes", "/new"], :command},
        {["Yes", "yes"], :same},
        {["Not now", "Later", "NOT NOW"], :same}
      ] ++ marks
  end

  # What a phone's `text_done` with these answers as its chips is to the codec.
  defp codec(choices) do
    done = %{
      "turn_id" => "t-1",
      "server_seq" => 7,
      "text" => "Which one?",
      "blocks" => [%{"type" => "choices", "choices" => choices}]
    }

    case Protocol.validate_server_payload("text_done", done) do
      :ok -> :ok
      {:error, {:invalid_field, "blocks"}} -> :refused
    end
  end

  defp refusal_rule({:error, {rule, _chip}}), do: rule
  defp refusal_rule({:error, rule}) when is_atom(rule), do: rule

  # A word of the sentence the model is told for each rule.
  @rule_words %{
    count: "two or three",
    not_text: "plain words",
    empty: "empty",
    too_long: "32 characters",
    character: "plain words, so drop the emoji, symbol or formatting",
    edge_space: "space",
    command: "command",
    link: "link",
    same: "same",
    card_answer: "approval card"
  }

  describe "who is offered it" do
    test "a turn whose app draws chips is offered it, a phone's and a computer's alike", ctx do
      for context <- [phone_turn(ctx), app_turn(ctx)] do
        assert OfferReplies.advertise?(context), context.channel

        assert [%{name: "offer_replies"}] =
                 Advertisement.prepare([Builtin.from_tool_module(OfferReplies)], context)
      end
    end

    test "no other turn is offered it, and a call there keeps nothing", ctx do
      for {label, context} <- undrawn_turns(ctx) do
        refute OfferReplies.advertise?(context), label
        assert [] = Advertisement.prepare([Builtin.from_tool_module(OfferReplies)], context)

        assert {:ok, %{success: false, error: error}} =
                 OfferReplies.execute(%{"choices" => ["Yes", "No"]}, context)

        assert error =~ "only on a turn from a Fermix app that shows offered answers", label
        assert ReplyBlocks.take(ctx.holder, @key) == [], label
      end
    end
  end

  describe "the answers it takes" do
    test "it takes exactly what the codec takes, and says which rule a refused set breaks",
         ctx do
      for {choices, rule} <- cases() do
        {:ok, result} = OfferReplies.execute(%{"choices" => choices}, phone_turn(ctx))
        kept = ReplyBlocks.take(ctx.holder, @key)

        case rule do
          :ok ->
            assert codec(choices) == :ok, inspect(choices)
            assert result.success, inspect(choices)
            assert kept == [{:choices, choices}]

          rule ->
            assert codec(choices) == :refused, inspect(choices)
            refute result.success, inspect(choices)
            assert result.error =~ @rule_words[rule], "#{rule}: #{result.error}"
            assert result.error =~ "Nothing was offered"
            assert kept == [], inspect(choices)
            assert ReplyBlocks.check_choices(choices) |> elem(0) == :error
            assert refusal_rule(ReplyBlocks.check_choices(choices)) == rule, inspect(choices)
        end
      end
    end

    test "each rule a refusal names is one of its failure modes" do
      tags = Enum.map(OfferReplies.failure_modes(), & &1.tag)

      for {_choices, rule} <- cases(),
          rule != :ok,
          do: assert(Atom.to_string(rule) in tags, inspect(rule))
    end

    test "a call without its answers is refused", ctx do
      assert {:ok, %{success: false, error: error}} = OfferReplies.execute(%{}, phone_turn(ctx))
      assert error =~ "two or three"
    end
  end

  describe "a call that offers them" do
    test "keeps them for the reply and tells the model how to write it", ctx do
      choices = ["Book Thursday", "Friday instead", "Not now"]

      for context <- [phone_turn(ctx), app_turn(ctx)] do
        assert {:ok, %{success: true, output: output}} =
                 OfferReplies.execute(%{"choices" => choices}, context)

        assert output =~ "drawn under your reply"
        assert output =~ "end it with the question"
        assert output =~ "name every answer"
        assert output =~ "Never mention buttons or chips"
        assert output =~ "never tell the owner to tap or click"
        refute output =~ ~r/\b(phone|Mac)\b/
        assert ReplyBlocks.take(ctx.holder, @key) == [{:choices, choices}]
      end
    end

    test "a later call in the turn replaces the earlier set, and a refused one keeps it", ctx do
      {:ok, %{success: true}} =
        OfferReplies.execute(%{"choices" => ["Yes", "No"]}, phone_turn(ctx))

      {:ok, %{success: true}} =
        OfferReplies.execute(%{"choices" => ["Thursday", "Friday"]}, phone_turn(ctx))

      {:ok, %{success: false}} = OfferReplies.execute(%{"choices" => ["Only"]}, phone_turn(ctx))

      assert ReplyBlocks.take(ctx.holder, @key) == [{:choices, ["Thursday", "Friday"]}]
    end

    test "one call is one tool event under its own name, a refusal with its rule", ctx do
      TelemetryCapture.attach([[:fermix, :tool, :exec]], session_id: ctx.session)

      {:ok, %{success: true}} =
        OfferReplies.execute(%{"choices" => ["Yes", "No"]}, phone_turn(ctx))

      assert_receive {:telemetry, [:fermix, :tool, :exec], _measurements,
                      %{tool: "offer_replies", success: true} = metadata}

      refute Map.has_key?(metadata, :error_code)

      {:ok, refused} = OfferReplies.execute(%{"choices" => ["Yes", "/stop"]}, phone_turn(ctx))

      assert_receive {:telemetry, [:fermix, :tool, :exec], _measurements,
                      %{tool: "offer_replies", success: false} = metadata}

      assert {metadata[:error_code], metadata[:error_summary]} == {"command", refused.error}
      refute_received {:telemetry, [:fermix, :tool, :exec], _, _}
    end
  end

  describe "what the model reads" do
    test "the schema bounds the answers as the block does" do
      %{properties: %{choices: choices}, required: ["choices"]} = OfferReplies.parameters()

      assert {choices.minItems, choices.maxItems} == {2, ReplyBlocks.max_choices()}
      assert choices.items.maxLength == ReplyBlocks.max_choice_chars()
    end

    test "the description says when, and carries no sample answer" do
      text = OfferReplies.description() <> " " <> OfferReplies.when_to_use()

      for words <- [
            "choose among",
            "never for an open question",
            "never for a question an approval card asks",
            "plain words",
            "before",
            "no tool calls",
            "every answer",
            "never mention buttons or chips",
            "never tell the owner to tap or click"
          ] do
        assert String.downcase(text) =~ words, words
      end

      # One set of words for every app that draws them: no device named.
      for words <- [text, OfferReplies.failure_modes() |> Enum.map_join(" ", & &1.description)],
          do: refute(words =~ ~r/\b(phone|Mac)\b/i)

      refute text =~ ~r/"[^"]+"/
      assert OfferReplies.category() == :channel
    end

    # The catalog is cached per profile, which every channel shares, and a
    # voice call's is built when the call starts: neither can follow the
    # app a turn came from, so neither names the tool. The turn that is
    # offered it is told in its own line (`ChannelPresentation.choices_line/0`).
    test "no catalog names it: the runtime one and a voice call's" do
      capabilities = Enum.map(BuiltinSeeder.builtin_tool_modules(), &Builtin.from_tool_module/1)

      assert "offer_replies" in Enum.map(capabilities, & &1.name)
      refute RuntimeSections.build([], capabilities: capabilities) =~ "offer_replies"
      refute LivePrompt.capability_lines(capabilities) =~ "offer_replies"
    end
  end
end
