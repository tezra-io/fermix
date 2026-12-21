defmodule FermixCore.Realtime.LiveTranscriptTest do
  use ExUnit.Case, async: true

  alias FermixCore.Realtime.LiveTranscript

  describe "append/5" do
    test "keeps fragment bytes verbatim and joins them without inserting spaces" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "book ", 0, 400)
        |> LiveTranscript.append(:user, "the ", 400, 700)
        |> LiveTranscript.append(:user, "room", 700, 1_000)

      assert LiveTranscript.context_since(transcript, 1_000, 30_000) == "user: book the room"
    end

    test "bounds the buffer to the most recent fragments" do
      transcript =
        Enum.reduce(1..200, LiveTranscript.new(), fn index, acc ->
          LiveTranscript.append(acc, :user, "f#{index} ", index * 10, index * 10 + 5)
        end)

      assert length(LiveTranscript.fragments(transcript)) == 128
      context = LiveTranscript.context_since(transcript, 2_000, 30_000)
      refute context =~ "f1 "
      assert context =~ "f200"
    end
  end

  describe "context_since/3" do
    test "labels each speaker and orders fragments by start_ms" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:assistant, "sure", 2_000, 2_400)
        |> LiveTranscript.append(:user, "what is the weather", 500, 1_800)
        |> LiveTranscript.append(:user, "in Berlin", 2_600, 3_100)

      assert LiveTranscript.context_since(transcript, 3_100, 30_000) ==
               "user: what is the weather\nassistant: sure\nuser: in Berlin"
    end

    test "drops fragments that ended before the window opened" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "old news", 0, 500)
        |> LiveTranscript.append(:user, "fresh", 9_000, 9_500)

      assert LiveTranscript.context_since(transcript, 10_000, 2_000) == "user: fresh"
    end

    test "is empty when nothing falls inside the window" do
      transcript = LiveTranscript.append(LiveTranscript.new(), :user, "old", 0, 500)

      assert LiveTranscript.context_since(transcript, 60_000, 1_000) == ""
    end
  end

  # What a hand-off in the chat's conversation persists (M56 §4.1): the
  # exchange since the previous hand-off, not an overlapping time window.
  describe "exchange_since/2" do
    test "is the whole held exchange when no hand-off came before" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "hi there", 0, 900)
        |> LiveTranscript.append(:assistant, "hello", 1_000, 1_500)
        |> LiveTranscript.append(:user, "open the link", 40_000, 41_000)

      assert LiveTranscript.exchange_since(transcript, nil) ==
               "user: hi there\nassistant: hello\nuser: open the link"
    end

    test "is only what ended after the previous hand-off, however long ago" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "book the room", 0, 2_000)
        |> LiveTranscript.append(:assistant, "booked", 5_000, 6_000)
        |> LiveTranscript.append(:user, "and email Ana", 90_000, 92_000)

      assert LiveTranscript.exchange_since(transcript, 2_000) ==
               "assistant: booked\nuser: and email Ana"
    end

    test "is empty when nothing was said since" do
      transcript = LiveTranscript.append(LiveTranscript.new(), :user, "done", 0, 500)

      assert LiveTranscript.exchange_since(transcript, 500) == ""
    end
  end

  describe "latest_end_ms/1" do
    test "is the newest end of anyone's speech, or nil before anyone spoke" do
      assert LiveTranscript.latest_end_ms(LiveTranscript.new()) == nil

      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "hi", 0, 500)
        |> LiveTranscript.append(:assistant, "hello", 600, 1_400)

      assert LiveTranscript.latest_end_ms(transcript) == 1_400
    end
  end

  describe "sufficient?/3" do
    test "is true when a user fragment ends within the window" do
      transcript = LiveTranscript.append(LiveTranscript.new(), :user, "yes", 3_000, 3_400)

      assert LiveTranscript.sufficient?(transcript, 4_000, 30_000)
    end

    # Live delegates a few seconds after the sentence that asked for it; the
    # window is the request window, so that sentence still counts.
    test "is true when the user finished speaking seconds before the delegation" do
      transcript = LiveTranscript.append(LiveTranscript.new(), :user, "book it", 2_000, 3_000)

      assert LiveTranscript.sufficient?(transcript, 9_000, 30_000)
    end

    test "is false when only assistant speech is in the window" do
      transcript = LiveTranscript.append(LiveTranscript.new(), :assistant, "on it", 3_000, 3_400)

      refute LiveTranscript.sufficient?(transcript, 4_000, 30_000)
    end

    test "is false when the newest user fragment is older than the window" do
      transcript = LiveTranscript.append(LiveTranscript.new(), :user, "hello", 0, 500)

      refute LiveTranscript.sufficient?(transcript, 40_000, 30_000)
    end
  end

  describe "latest_user_end_ms/1" do
    test "reports the newest user fragment end and nil when the user never spoke" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "a", 0, 500)
        |> LiveTranscript.append(:user, "b", 800, 1_200)

      assert LiveTranscript.latest_user_end_ms(transcript) == 1_200
      assert LiveTranscript.latest_user_end_ms(LiveTranscript.new()) == nil
    end
  end

  # What the operator said after a point in the call, and only that: the spoken
  # answer to a question Fermix asked (`Capabilities.AccessGate`).
  describe "user_text_since/2" do
    test "concatenates the user's fragments that ended after the point, verbatim and in order" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "unlock the car", 0, 2_000)
        |> LiveTranscript.append(:assistant, "Should I unlock it?", 2_500, 4_000)
        |> LiveTranscript.append(:user, "Yes,", 5_000, 5_300)
        |> LiveTranscript.append(:user, " go ahead.", 5_300, 5_900)

      assert LiveTranscript.user_text_since(transcript, 2_000) == "Yes, go ahead."
      assert LiveTranscript.user_text_since(transcript, 5_900) == ""
    end

    test "is empty when the user never spoke" do
      assert LiveTranscript.user_text_since(LiveTranscript.new(), 0) == ""
    end
  end

  # What the owner asked for in a window task (M119 §04): their latest turn
  # before the task was raised, never the voice's speech. A pause of theirs
  # longer than a second that the voice began to speak in ends a turn
  # (`CallGoodbye.continuation_gap_ms/0`); nothing else does.
  describe "owner_request/3" do
    test "is the owner's words after the voice last spoke, not the question it answered" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "what time is it", 5_000, 6_000)
        |> LiveTranscript.append(:assistant, "It is ten past nine.", 6_200, 7_500)
        |> LiveTranscript.append(:user, " turn off", 9_000, 9_400)
        |> LiveTranscript.append(:user, " Sidebar", 9_400, 10_000)

      assert LiveTranscript.owner_request(transcript, 0, 10_100) == " turn off Sidebar"
    end

    test "fragments that share a start keep the order they arrived in" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "turn off", 9_000, 9_400)
        |> LiveTranscript.append(:user, " Sidebar", 9_000, 10_000)

      assert LiveTranscript.owner_request(transcript, 0, 10_100) == "turn off Sidebar"
    end

    test "the voice's answer begun after the owner's words does not end them" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "turn off Sidebar", 9_000, 10_000)
        |> LiveTranscript.append(:assistant, "Sure.", 10_100, 10_500)

      assert LiveTranscript.owner_request(transcript, 0, 10_300) == "turn off Sidebar"
    end

    test "a reply begun before any of the owner's words, which they talked over, is no part of them" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:assistant, "It is ten past nine, and the", 6_000, 9_800)
        |> LiveTranscript.append(:user, "turn off", 9_000, 9_400)
        |> LiveTranscript.append(:user, " Sidebar", 9_400, 10_000)

      assert LiveTranscript.owner_request(transcript, 0, 10_100) == "turn off Sidebar"
    end

    # Live sends a reply as deltas, a fragment each, and may begin one in a
    # pause mid-sentence. Only when speech began counts, and only in a pause
    # longer than a second, so a delta in a word gap splits nothing.
    test "a reply delta the owner talked over on both sides splits nothing" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:assistant, "The ferry", 6_000, 7_000)
        |> LiveTranscript.append(:assistant, " leaves at", 7_000, 8_000)
        |> LiveTranscript.append(:assistant, " half", 8_000, 9_100)
        |> LiveTranscript.append(:user, "don't", 9_000, 9_300)
        |> LiveTranscript.append(:assistant, " past", 9_100, 9_500)
        |> LiveTranscript.append(:user, " turn off Sidebar", 9_350, 10_200)

      assert LiveTranscript.owner_request(transcript, 0, 10_300) == "don't turn off Sidebar"
    end

    test "a reply delta begun inside the owner's earlier words splits nothing" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "open Layout,", 9_000, 9_300)
        |> LiveTranscript.append(:assistant, " Sure", 9_200, 9_320)
        |> LiveTranscript.append(:user, " turn off Sidebar", 9_350, 10_200)

      assert LiveTranscript.owner_request(transcript, 0, 10_300) ==
               "open Layout, turn off Sidebar"
    end

    test "a reply delta begun in a word gap and ending inside the owner's words splits nothing" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "don't", 9_000, 9_300)
        |> LiveTranscript.append(:assistant, " Sure", 9_320, 9_600)
        |> LiveTranscript.append(:user, " turn off Sidebar", 9_350, 10_200)

      assert LiveTranscript.owner_request(transcript, 0, 10_300) == "don't turn off Sidebar"
    end

    test "an answer wholly between two requests splits them though its last delta was talked over" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "when does the ferry leave", 5_000, 6_000)
        |> LiveTranscript.append(:assistant, "It leaves", 6_200, 7_000)
        |> LiveTranscript.append(:assistant, " at half past.", 7_000, 8_000)
        |> LiveTranscript.append(:assistant, " The next one", 8_000, 9_200)
        |> LiveTranscript.append(:user, "turn off", 9_000, 9_400)
        |> LiveTranscript.append(:user, " Sidebar", 9_400, 10_000)
        |> LiveTranscript.append(:assistant, "Sure.", 10_100, 10_400)

      assert LiveTranscript.owner_request(transcript, 0, 10_300) == "turn off Sidebar"
    end

    test "a reply delta wholly inside a pause of under a second splits nothing" do
      transcript =
        talked_over_reply()
        |> LiveTranscript.append(:user, "don't", 9_000, 9_300)
        |> LiveTranscript.append(:assistant, " past", 9_320, 9_600)
        |> LiveTranscript.append(:user, " turn off Sidebar", 9_700, 10_500)

      assert LiveTranscript.owner_request(transcript, 0, 10_600) == "don't turn off Sidebar"
    end

    test "a reply delta inside a pause of under a second keeps a compound request whole" do
      transcript =
        talked_over_reply()
        |> LiveTranscript.append(:user, "open Layout,", 9_000, 9_300)
        |> LiveTranscript.append(:assistant, " past", 9_320, 9_600)
        |> LiveTranscript.append(:user, " turn off Sidebar", 9_700, 10_500)

      assert LiveTranscript.owner_request(transcript, 0, 10_600) ==
               "open Layout, turn off Sidebar"
    end

    test "a reply begun in a pause of under a second mid-sentence splits nothing" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "don't", 9_000, 9_300)
        |> LiveTranscript.append(:assistant, "Okay", 9_900, 10_100)
        |> LiveTranscript.append(:user, " turn off Sidebar", 10_200, 11_000)

      assert LiveTranscript.owner_request(transcript, 0, 11_100) == "don't turn off Sidebar"
    end

    test "words said just after an acknowledgement carry the request on" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "turn off Sidebar", 9_000, 10_000)
        |> LiveTranscript.append(:assistant, "Sure.", 10_050, 10_200)
        |> LiveTranscript.append(:user, " thanks", 10_250, 10_500)

      assert LiveTranscript.owner_request(transcript, 0, 10_300) == "turn off Sidebar thanks"
    end

    # Grok stamps a reply cut by a barge-in with the length it generated, not
    # what was heard, so it ends after the owner's next words began.
    test "a reply begun in a pause longer than a second splits, however late it ends" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "When does the ferry leave?", 5_000, 6_000)
        |> LiveTranscript.append(:assistant, "It leaves at half", 6_500, 9_800)
        |> LiveTranscript.append(:user, "Turn off Sidebar.", 9_000, 10_200)

      assert LiveTranscript.owner_request(transcript, 0, 10_300) == "Turn off Sidebar."
    end

    # The accepted cost: a question, its answer and a request all within a
    # second are one turn, which the matcher refuses rather than guess at.
    test "a question, its answer and a request within a second of each other are one turn" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "is it late", 9_000, 9_500)
        |> LiveTranscript.append(:assistant, "No.", 9_600, 9_900)
        |> LiveTranscript.append(:user, " turn off Sidebar", 10_300, 11_000)

      assert LiveTranscript.owner_request(transcript, 0, 11_100) == "is it late turn off Sidebar"
    end

    # Live reads a fragment that carries no end time as ending at 0.
    test "an owner fragment with no end time ends where it began" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:assistant, " past", 8_600, 8_900)
        |> LiveTranscript.append(:user, "don't", 9_000, 0)
        |> LiveTranscript.append(:user, " turn off Sidebar", 9_400, 10_200)

      assert LiveTranscript.owner_request(transcript, 0, 10_300) == "don't turn off Sidebar"
    end

    test "is only what ended after `since_ms` and began by the task's offset" do
      transcript =
        LiveTranscript.new()
        |> LiveTranscript.append(:user, "turn on Grid", 1_000, 2_000)
        |> LiveTranscript.append(:user, " and Rulers", 3_000, 4_000)
        |> LiveTranscript.append(:user, " thanks", 4_300, 4_600)

      assert LiveTranscript.owner_request(transcript, 2_000, 4_200) == " and Rulers"
      assert LiveTranscript.owner_request(transcript, 4_000, 4_200) == ""
    end

    test "is empty when only the voice has spoken" do
      transcript = LiveTranscript.append(LiveTranscript.new(), :assistant, "Hello.", 200, 900)

      assert LiveTranscript.owner_request(transcript, 0, 8_000) == ""
      assert LiveTranscript.owner_request(LiveTranscript.new(), 0, 8_000) == ""
    end
  end

  # A reply the owner begins to talk over at 9 s: its last delta runs on
  # past that.
  defp talked_over_reply do
    LiveTranscript.new()
    |> LiveTranscript.append(:assistant, "The ferry leaves at", 6_000, 8_000)
    |> LiveTranscript.append(:assistant, " half", 8_000, 9_100)
  end
end
