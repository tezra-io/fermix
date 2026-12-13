defmodule FermixCore.PhoneCalls.GrokVoiceWireContractTest do
  @moduledoc """
  The xAI realtime wire shapes of a Grok phone call, read from one file
  (`test/fixtures/phone_calls/grok_voice_wire.json`, taken from xAI's
  realtime schema and its speech-to-speech guide): every client event the
  bridge sends is the one `PhoneCalls.Grok.Voice` and
  `Realtime.XAIRealtimeClient` build, every server event the bridge reads
  decodes to its named event and maps to the seam's event it names (or to
  none), and every function call is read as named. A change to either
  side's reading of the vendor's pages fails here. Pure; nothing reaches a
  vendor.
  """

  use ExUnit.Case, async: true

  alias FermixCore.PhoneCalls.Grok.Voice
  alias FermixCore.Realtime.XAIRealtimeClient

  @fixture Path.expand("../../fixtures/phone_calls/grok_voice_wire.json", __DIR__)
  @external_resource @fixture
  @wire @fixture |> File.read!() |> Jason.decode!()
  @offsets %{start_ms: 1_200, end_ms: 3_100}

  describe "client events" do
    test "the session a call's voice is configured with is the exemplar's" do
      %{"instructions" => instructions, "voice" => voice, "event" => event} = @wire["session"]
      assert json(Voice.session_update(instructions, voice)) == event
    end

    # The eval stand-in reads the brief between these two headings
    # (`benchmark/bin/evallib/grok_sim.py`): the exemplar's instructions are
    # shaped as `Prompt` places a Grok call's brief (`PromptTest` holds that).
    test "the session's instructions end with the brief and how the call opens, each under its heading" do
      instructions = @wire["session"]["instructions"]
      assert [_behaviour, sections] = String.split(instructions, "\n\n## Call brief\n\n")

      assert [_brief, "How the call opens: " <> _rest] =
               String.split(sections, "\n\n## How the call opens\n\n")
    end

    test "the commentary, the opening and the audio are the events the bridge builds" do
      client = @wire["client_events"]

      %{"item_id" => id, "delegation_id" => delegation, "text" => text, "event" => event} =
        client["commentary_for_a_delegation"]

      assert json(Voice.commentary_event(id, delegation, text)) == event

      %{
        "continuation" => continuation,
        "instructions" => instructions,
        "opening" => opening,
        "event" => event
      } = client["response.create for the opening"]

      assert instructions == @wire["session"]["instructions"]
      assert json(Voice.opening_event(continuation, instructions, opening)) == event

      # No message item: the bridge sends none (xAI documents no `system` item).
      for {name, %{"event" => event}} <- client,
          do: refute(get_in(event, ["item", "type"]) == "message", name)

      %{"frame" => frame, "event" => append} = client["input_audio_buffer.append"]
      assert json(XAIRealtimeClient.encoded_audio_append_event(frame)) == append

      %{"item_id" => item, "content_index" => index, "audio_end_ms" => heard, "event" => cut} =
        client["conversation.item.truncate"]

      assert json(XAIRealtimeClient.truncate_event(item, index, heard)) == cut

      %{"continuation" => continuation, "event" => create} = client["response.create"]
      assert json(XAIRealtimeClient.response_create_event(continuation)) == create
    end
  end

  describe "server events" do
    test "every event the bridge reads decodes to its named event, and none is unhandled" do
      for {name, %{"event" => event, "decoded" => tag}} <- @wire["server_events"] do
        assert {:ok, decoded} = XAIRealtimeClient.decode_server_event(event), name
        assert elem(decoded, 0) == String.to_existing_atom(tag), name
      end
    end

    test "each maps to the seam's event it names, or to none" do
      for {name, %{"event" => event, "seam" => seam} = entry} <- @wire["server_events"] do
        {:ok, decoded} = XAIRealtimeClient.decode_server_event(event)
        mapped = seam_event(decoded)
        assert kind(mapped) == if(seam, do: String.to_existing_atom(seam)), name
        assert_entry(mapped, entry, name)
      end
    end
  end

  describe "function calls" do
    test "each is read as named: a delegation, a finish with its reason, or a refusal" do
      for {name, %{"name" => function, "arguments" => arguments, "read" => read} = entry} <-
            @wire["function_calls"] do
        call = %{
          response_id: "resp_wire_9",
          item_id: "item_wire_9",
          call_id: "call_wire_9",
          name: function,
          arguments: arguments
        }

        case {read, Voice.function_call(call)} do
          {"delegation", {:ok, {:delegation, delegation}}} ->
            assert delegation == %{
                     id: "call_wire_9",
                     target: "client",
                     offset_ms: nil,
                     event_id: nil
                   }

          {"finish", {:ok, {:finish, finish}}} ->
            assert finish == %{reason: String.to_existing_atom(entry["reason"]), event_id: nil}

          {"refused", {:refused, output}} ->
            assert is_binary(output) and output != "", name

          {read, other} ->
            flunk("#{name}: read as #{inspect(other)}, the fixture says #{read}")
        end
      end
    end
  end

  # The seam's event for one decoded server event: a function call through
  # `function_call/1`, every other through `event/2`; `:none` for none.
  defp seam_event({:function_call, call}), do: call |> Voice.function_call() |> elem(1)

  defp seam_event(decoded) do
    case Voice.event(decoded, @offsets) do
      {:ok, event} -> event
      :none -> :none
    end
  end

  defp kind(:none), do: nil
  defp kind(event), do: elem(event, 0)

  defp assert_entry({:transcript, fragment}, %{"speaker" => speaker, "text" => text}, name) do
    assert fragment == %{
             speaker: String.to_existing_atom(speaker),
             text: text,
             start_ms: @offsets.start_ms,
             end_ms: @offsets.end_ms,
             event_id: nil
           },
           name
  end

  defp assert_entry({:finish, finish}, %{"reason" => reason}, name),
    do: assert(finish.reason == String.to_existing_atom(reason), name)

  defp assert_entry({:vendor_error, error}, %{"event" => %{"error" => vendor}}, name) do
    assert {error.type, error.code, error.message} ==
             {vendor["type"], vendor["code"], vendor["message"]},
           name
  end

  defp assert_entry(_event, _entry, _name), do: :ok

  defp json(map), do: map |> Jason.encode!() |> Jason.decode!()
end
