defmodule FermixCore.PhoneCalls.Grok.VoiceTest do
  @moduledoc """
  What xAI's wire is on a phone call (`PhoneCalls.Grok.Voice`), beyond the
  exemplars the wire fixture holds (`GrokVoiceWireContractTest`): the
  session's two functions and nothing hosted, a refusal the voice can
  recover from for every function call that is no call to them, the events
  the seam has no word for, and a voice session that never opened as the
  create's result. Pure; every id and word is invented.
  """

  use ExUnit.Case, async: true

  alias FermixCore.PhoneCalls.CallControls
  alias FermixCore.PhoneCalls.Grok.Voice

  @offsets %{start_ms: nil, end_ms: nil}

  defp call(name, arguments),
    do: %{
      response_id: "resp_1",
      item_id: "item_1",
      call_id: "call_1",
      name: name,
      arguments: arguments
    }

  describe "the session" do
    test "telephone audio both ways, server VAD with no idle nudge, and the call's voice" do
      %{type: "session.update", session: session} = Voice.session_update("Be brief.", "rex")

      assert session.instructions == "Be brief."
      assert session.voice == "rex"

      assert session.audio == %{
               input: %{format: %{type: "audio/pcmu"}},
               output: %{format: %{type: "audio/pcmu"}}
             }

      assert session.turn_detection == %{type: "server_vad"}
      refute Map.has_key?(session, :model)
    end

    test "exactly the two functions, never a hosted tool" do
      %{session: %{tools: tools}} = Voice.session_update("Be brief.", "rex")

      assert Enum.map(tools, & &1.name) == [Voice.ask_fermix(), Voice.end_call()]
      assert Enum.all?(tools, &(&1.type == "function"))

      [ask, finish] = tools
      assert ask.parameters == %{type: "object", properties: %{}, additionalProperties: false}
      assert finish.parameters.required == ["reason"]
      assert finish.parameters.additionalProperties == false

      assert finish.parameters.properties.reason.enum ==
               Enum.map(CallControls.finish_reasons(), &Atom.to_string/1)
    end

    test "instructions and a voice are required" do
      assert_raise FunctionClauseError, fn -> Voice.session_update("", "rex") end
      assert_raise FunctionClauseError, fn -> Voice.session_update("Be brief.", "") end
    end
  end

  # xAI documents no `system` conversation item: the worker's words are a
  # function's output or a response's own instructions, never a message.
  describe "what the worker says" do
    test "a delegation's answer is its call's output" do
      assert Voice.commentary_event("fx_1", "call_1", "Yes.") ==
               %{
                 type: "conversation.item.create",
                 item: %{
                   id: "fx_1",
                   type: "function_call_output",
                   call_id: "call_1",
                   output: "Yes."
                 }
               }

      assert_raise FunctionClauseError, fn -> Voice.commentary_event("fx_1", nil, "Yes.") end
    end

    test "the opening is a response whose instructions are the session's, then the opening" do
      assert Voice.opening_event("c1", "Be brief.", "Greet them.") ==
               %{
                 type: "response.create",
                 response: %{
                   metadata: %{"fermix_continuation" => "c1"},
                   instructions: "Be brief.\n\nGreet them."
                 }
               }

      assert_raise FunctionClauseError, fn -> Voice.opening_event("c1", "", "Greet them.") end
      assert_raise FunctionClauseError, fn -> Voice.opening_event("c1", "Be brief.", "") end
    end
  end

  describe "function_call/1" do
    test "each of the call's reasons ends it; ask_fermix is a delegation under the call's id" do
      for reason <- CallControls.finish_reasons() do
        arguments = Jason.encode!(%{reason: reason})

        assert Voice.function_call(call("end_call", arguments)) ==
                 {:ok, {:finish, %{reason: reason, event_id: nil}}}
      end

      assert Voice.function_call(call("ask_fermix", "{}")) ==
               {:ok,
                {:delegation, %{id: "call_1", target: "client", offset_ms: nil, event_id: nil}}}
    end

    test "a refusal says what the voice can do instead, and never crashes" do
      assert {:refused, unknown} = Voice.function_call(call("press_keys", "{}"))
      assert unknown =~ "ask_fermix" and unknown =~ "end_call"

      assert {:refused, extra} = Voice.function_call(call("ask_fermix", ~s({"why":"x"})))
      assert extra =~ "no arguments"

      assert {:refused, reason} = Voice.function_call(call("end_call", ~s({"reason":"later"})))

      for word <- ["done", "needs_owner", "cannot_proceed", "voicemail"],
          do: assert(reason =~ word)

      for arguments <- ["", "null", "7", ~s("done"), "{", ~s({"reason":7})] do
        assert {:refused, _output} = Voice.function_call(call("end_call", arguments)), arguments
        assert {:refused, _output} = Voice.function_call(call("ask_fermix", arguments)), arguments
      end
    end

    test "arguments past their bound are refused unread" do
      long = Jason.encode!(%{reason: "done", pad: String.duplicate("x", 2_000)})
      assert {:refused, _output} = Voice.function_call(call("end_call", long))
    end
  end

  describe "event/2" do
    test "a transcript is the seam's fragment at the bridge's own offsets, nil when unknown" do
      assert Voice.event({:user_transcript, "item_3", "Hello?"}, @offsets) ==
               {:ok,
                {:transcript,
                 %{speaker: :remote, text: "Hello?", start_ms: nil, end_ms: nil, event_id: nil}}}

      assert Voice.event(
               {:assistant_transcript_delta, "resp_1", "item_4", "Hi."},
               %{start_ms: 40, end_ms: 900}
             ) ==
               {:ok,
                {:transcript,
                 %{speaker: :assistant, text: "Hi.", start_ms: 40, end_ms: 900, event_id: nil}}}
    end

    test "every event the seam has no word for is the bridge's own" do
      for decoded <- [
            {:session_created, "sess_1"},
            {:speech_started, "item_3"},
            {:audio_delta, "resp_1", "item_4", 0, "////"},
            {:assistant_transcript_done, "resp_1", "item_4"},
            {:response_done, "resp_1", "completed", nil},
            {:item_truncated, "item_4", nil},
            {:unhandled, "response.output_audio.done"}
          ] do
        assert Voice.event(decoded, @offsets) == :none, inspect(decoded)
      end
    end
  end

  describe "connect_failure/1" do
    test "a refused upgrade is xAI's own refusal, with its status and words" do
      assert Voice.connect_failure(%WebSockex.RequestError{code: 401, message: "Unauthorized"}) ==
               {:rejected, 401, %{message: "Unauthorized", code: nil, type: nil}}

      assert Voice.connect_failure(%WebSockex.RequestError{code: 429, message: ""}) ==
               {:rejected, 429, %{message: nil, code: nil, type: nil}}
    end

    # The voice session opens before anything is dialed.
    test "a connect that never completed sent nothing to dial" do
      assert Voice.connect_failure(%WebSockex.ConnError{original: :econnrefused}) ==
               {:not_sent, {:transport, :econnrefused}}

      assert Voice.connect_failure(%WebSockex.ConnError{original: :timeout}) ==
               {:not_sent, {:transport, :timeout}}

      assert Voice.connect_failure(%WebSockex.HandshakeError{challenge: "a", response: "b"}) ==
               {:not_sent, {:handshake, :accept_mismatch}}

      assert Voice.connect_failure(%RuntimeError{message: "Bearer xai-invented"}) ==
               {:not_sent, {:connect_failed, RuntimeError}}
    end
  end
end
