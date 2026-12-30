defmodule FermixCore.PhoneCalls.Grok.ConversationTest do
  @moduledoc """
  The pure core of a Grok call's live conversation
  (`PhoneCalls.Grok.Conversation`) and its order hold (`Grok.Utterances`),
  on the helper's ticks alone: the rules the bridge's own tests reach only
  through a process, held here where a thousand events cost nothing. Every
  id and word is invented.
  """

  use ExUnit.Case, async: true

  alias FermixCore.PhoneCalls.Grok.Conversation
  alias FermixCore.PhoneCalls.Grok.Utterances
  alias FermixCore.PhoneCalls.Limits

  @instructions "You are an AI assistant making a phone call.\n\n## Call brief\n\nInvented."

  defp new, do: Conversation.new(@instructions)

  defp call(response, id, name \\ "ask_fermix"),
    do: %{response_id: response, item_id: "item_#{id}", call_id: id, name: name, arguments: "{}"}

  defp run(conversation, events) do
    Enum.reduce(events, {[], conversation}, fn event, {effects, acc} ->
      {more, acc} = Conversation.voice(acc, event)
      {effects ++ more, acc}
    end)
  end

  defp ticks(conversation, count) do
    Enum.reduce(1..count//1, {[], conversation}, fn _tick, {effects, acc} ->
      {more, acc} = Conversation.tick(acc)
      {effects ++ more, acc}
    end)
  end

  defp sends(effects, type), do: for({:send, %{type: ^type} = event} <- effects, do: event)

  # The called party's speech begins: the seam's `remote_speech_started`,
  # which carries no words, so the worker knows they spoke before xAI has
  # transcribed a word of it (M108: the transcription comes when they stop).
  describe "the called party starting to speak" do
    @started {:remote_speech_started, %{event_id: nil}}

    defp started(effects), do: for({:report, {:remote_speech_started, _}} = e <- effects, do: e)

    test "is reported once per utterance, once the call is answered" do
      answered = Conversation.call_answered(new())

      {effects, conversation} =
        run(answered, [{:speech_started, "item_u1"}, {:speech_started, "item_u1"}])

      assert started(effects) == [{:report, @started}]

      {effects, _conversation} =
        run(conversation, [
          {:speech_stopped, "item_u1"},
          {:speech_started, "item_u1"},
          {:speech_started, "item_u2"}
        ])

      assert started(effects) == [{:report, @started}]
    end

    test "never before the call is answered" do
      {effects, _conversation} = run(new(), [{:speech_started, "item_u1"}])
      assert started(effects) == []
    end

    test "never for the voice's own audio" do
      answered = Conversation.call_answered(new())

      {effects, _conversation} =
        run(answered, [
          {:response_created, "resp_1", nil},
          {:audio_delta, "resp_1", "item_a", 0, Base.encode64(:binary.copy(<<0x11>>, 160))},
          {:assistant_transcript_delta, "resp_1", "item_a", "Hello."},
          {:response_done, "resp_1", "completed", nil}
        ])

      {ticked, _conversation} = ticks(answered, 3)
      assert started(effects ++ ticked) == []
    end
  end

  test "a call that can remember no more function call ids ends as voice_overrun" do
    # Eight calls a response, the most `GrokTurn` takes, until it remembers no more.
    events =
      for n <- 1..1_024 do
        {:function_call, call("resp_#{div(n - 1, 8)}", "call_#{n}")}
      end

    {effects, conversation} = run(new(), events)
    refute {:end, "voice_overrun"} in effects
    assert length(for({:report, {:delegation, _d}} <- effects, do: 1)) == 1_024

    {effects, _conversation} =
      Conversation.voice(conversation, {:function_call, call("resp_x", "call_x")})

    assert effects == [{:end, "voice_overrun"}]
  end

  test "a ninth call in one response is answered as too many, never run" do
    events = for n <- 1..9, do: {:function_call, call("resp_1", "call_#{n}")}
    {effects, _conversation} = run(new(), events)

    assert length(for({:report, {:delegation, _d}} <- effects, do: 1)) == 8
    assert [%{item: %{call_id: "call_9"}}] = sends(effects, "conversation.item.create")
  end

  test "a repeated call is no second delegation" do
    {effects, _conversation} =
      run(new(), [
        {:function_call, call("resp_1", "c1")},
        {:function_call, call("resp_1", "c1")}
      ])

    assert [{:report, {:delegation, %{id: "c1"}}}] = effects
  end

  test "the voice's own reply after speech ends the grace; with none, the continuation waits it out" do
    {_effects, conversation} =
      run(new(), [
        {:function_call, call("resp_1", "c1")},
        {:response_done, "resp_1", "completed", nil}
      ])

    {_effects, conversation} =
      run(conversation, [{:speech_started, "u1"}, {:speech_stopped, "u1"}])

    {:ok, effects, conversation} = Conversation.commentary(conversation, "c1", "Yes.", "fx_1")
    # The called party just stopped: the voice's own reply may still start.
    assert sends(effects, "response.create") == []

    grace = div(Limits.speech_end_grace_ms(), 20)
    {effects, _conversation} = ticks(conversation, grace - 1)
    assert sends(effects, "response.create") == []

    {effects, _conversation} = ticks(conversation, grace)
    assert [_asked] = sends(effects, "response.create")
  end

  # The call's opening, Talk to Fermix's greeting's way (`GrokTurn.owe/1`): no
  # item, and the reply owed says it under the session's instructions
  # followed by it, xAI's per-response instructions.
  describe "the opening" do
    @said @instructions <> "\n\nGreet them."

    # Each response asked for, as its `response` field.
    defp asked(effects),
      do: for(%{response: response} <- sends(effects, "response.create"), do: response)

    test "is no item: the one reply asked for carries the session's instructions, then it" do
      {:ok, effects, _conversation} =
        Conversation.commentary(Conversation.call_answered(new()), nil, "Greet them.", "fx_1")

      assert sends(effects, "conversation.item.create") == []
      assert [%{instructions: @said, metadata: %{"fermix_continuation" => _id}}] = asked(effects)
    end

    test "a reply not started is asked again with the same instructions, then given up" do
      {:ok, _effects, conversation} = Conversation.commentary(new(), nil, "Greet them.", "fx_1")
      wait = div(Limits.continuation_wait_ms(), 20)

      {effects, conversation} = ticks(conversation, wait)
      assert [%{instructions: @said}] = asked(effects)

      {effects, _conversation} = ticks(conversation, wait)
      assert asked(effects) == []
      assert {:warn, :continuation_not_started} in effects
    end

    # The called party speaking when it is sent: their speech starts the
    # voice's own reply, which answers what was owed, and no later
    # continuation carries the opening.
    test "waits out the called party, whose own reply then answers it" do
      {_effects, conversation} = run(Conversation.call_answered(new()), [{:speech_started, "u1"}])

      {:ok, effects, conversation} =
        Conversation.commentary(conversation, nil, "Greet them.", "fx_1")

      assert effects == []

      {effects, conversation} =
        run(conversation, [
          {:speech_stopped, "u1"},
          {:response_created, "resp_own", nil},
          {:function_call, call("resp_own", "c1")},
          {:response_done, "resp_own", "completed", nil}
        ])

      assert asked(effects) == []

      {:ok, effects, _conversation} = Conversation.commentary(conversation, "c1", "Yes.", "fx_2")
      assert [response] = asked(effects)
      refute Map.has_key?(response, :instructions)
    end
  end

  describe "the order hold" do
    test "the voice's words wait for an ended utterance's transcription, and go on after" do
      utterances =
        Utterances.new() |> Utterances.speech_started("u1") |> Utterances.speech_stopped("u1")

      {[], utterances} = Utterances.reached(utterances, [:said_1])
      {released, utterances} = Utterances.tick(utterances)
      assert released == []

      {offsets, released, _utterances} = Utterances.transcript(utterances, "u1")
      assert offsets == %{start_ms: 0, end_ms: 0}
      assert released == [:said_1]
    end

    test "a transcription that never comes releases the words after its bound, in order" do
      utterances = Utterances.new() |> Utterances.speech_stopped("u1")
      {[], utterances} = Utterances.reached(utterances, [:said_1, :said_2])

      wait = div(Limits.transcript_order_wait_ms(), 20)

      {released, utterances} =
        Enum.reduce(1..(wait - 1), {[], utterances}, fn _tick, {_released, acc} ->
          Utterances.tick(acc)
        end)

      assert released == []
      assert {[:said_1, :said_2], utterances} = Utterances.tick(utterances)

      assert {%{start_ms: nil, end_ms: nil}, [], _utterances} =
               Utterances.transcript(utterances, "u1")
    end

    test "with nothing awaited the words go on at once" do
      assert {[:said], _utterances} = Utterances.reached(Utterances.new(), [:said])
    end
  end
end
