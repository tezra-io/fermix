defmodule FermixCore.Transcription.LiveTextTest do
  use ExUnit.Case, async: true

  alias FermixCore.Transcription.LiveTail
  alias FermixCore.Transcription.LiveText
  alias FermixCore.Transcription.Segment

  defp heard(segments) do
    segments
    |> Enum.reduce(LiveText.new(), fn {t0_ms, text, final?}, heard ->
      LiveText.put(heard, %Segment{text: text, t0_ms: t0_ms, t1_ms: t0_ms, final?: final?})
    end)
    |> LiveText.text()
  end

  describe "LiveText" do
    test "nothing heard is no text" do
      assert LiveText.text(LiveText.new()) == ""
    end

    test "a later guess replaces the one it revises, and the settled words replace it" do
      assert heard([{0, "I want", false}, {0, "I won two", false}]) == "I won two"
      assert heard([{0, "I won two", false}, {0, "I want to go", true}]) == "I want to go"
    end

    test "settled words are never replaced, by a guess or by later settled ones" do
      assert heard([{0, "Hello.", true}, {0, "Then", false}]) == "Hello. Then"
      assert heard([{900, "Hello.", true}, {100, "Then", true}]) == "Hello. Then"
    end

    test "a segment replaces every unsettled one that starts at or after it, and none before" do
      pieces = [{0, "one", false}, {1000, "two", false}, {2000, "thre", false}]
      assert heard(pieces) == "one two thre"
      assert heard(pieces ++ [{2000, "three", false}]) == "one two three"
      assert heard(pieces ++ [{1000, "2 3", true}]) == "one 2 3"
      assert heard(pieces ++ [{0, "One, two, three.", true}]) == "One, two, three."
    end

    test "a segment with no words takes back the unsettled ones and adds nothing" do
      assert heard([{0, "Hello.", true}, {900, "uh", false}, {900, "", false}]) == "Hello."
      assert heard([{0, "Hello.", true}, {0, "", false}]) == "Hello."
    end

    test "a segment that joins the text before it gets no space, guess or settled" do
      joined = fn heard, {t0_ms, text, final?} ->
        LiveText.put(heard, %Segment{
          text: text,
          t0_ms: t0_ms,
          t1_ms: t0_ms,
          final?: final?,
          join?: true
        })
      end

      heard = LiveText.put(LiveText.new(), %Segment{text: "你好", t0_ms: 0, t1_ms: 600})
      assert heard |> joined.({700, "世", false}) |> LiveText.text() == "你好世"
      heard = heard |> joined.({700, "世", false}) |> joined.({700, "世界", true})
      assert LiveText.text(heard) == "你好世界"

      heard = LiveText.put(heard, %Segment{text: "Then", t0_ms: 2000, t1_ms: 2400, final?: false})
      assert LiveText.text(heard) == "你好世界 Then"
    end

    test "the first words of all have no space before them, joined or not" do
      segment = %Segment{text: "世界", t0_ms: 0, t1_ms: 100, join?: true}
      assert LiveText.new() |> LiveText.put(segment) |> LiveText.text() == "世界"
    end
  end

  describe "LiveTail" do
    # Events as a vendor times them, through the tail and into one text.
    defp said(events) do
      {segments, _tail} =
        Enum.map_reduce(events, %LiveTail{}, fn {kind, t0_ms, text}, tail ->
          LiveTail.put(tail, kind, %Segment{text: text, t0_ms: t0_ms, t1_ms: t0_ms + 100})
        end)

      segments
      |> Enum.reject(&(&1 == :none))
      |> Enum.reduce(LiveText.new(), &LiveText.put(&2, &1))
      |> LiveText.text()
    end

    test "only a whole utterance is settled" do
      segment = %Segment{text: "hello", t0_ms: 40, t1_ms: 90}
      assert {%Segment{final?: false}, _tail} = LiveTail.put(%LiveTail{}, :guess, segment)
      assert {%Segment{final?: false}, _tail} = LiveTail.put(%LiveTail{}, :lock, segment)
      assert {%Segment{final?: true}, _tail} = LiveTail.put(%LiveTail{}, :settle, segment)
    end

    test "an utterance that repeats its locked chunks leaves each word once" do
      chunks = [{:guess, 0, "The balance"}, {:lock, 0, "The balance is"}, {:guess, 3000, "ten"}]
      assert said(chunks) == "The balance is ten"
      assert said(chunks ++ [{:settle, 0, "The balance is ten."}]) == "The balance is ten."
    end

    test "locking the first words of a guess leaves the rest of it standing" do
      guess = {:guess, 0, "The balance is ten dollars"}
      assert said([guess, {:lock, 0, "The balance was"}]) == "The balance was ten dollars"

      assert said([guess, {:lock, 0, "The balance is ten dollars."}]) ==
               "The balance is ten dollars."

      # The next guess starts after what is locked, and says the rest again.
      again = [guess, {:lock, 0, "The balance was"}, {:guess, 3000, "ten dollars more"}]
      assert said(again) == "The balance was ten dollars more"
    end

    # As SpaceXAI sent a list of words said slowly, on 2026-12-24.
    test "a comma a piece opens with belongs to the word before it, and is no word" do
      events = [
        {:lock, 0, "River, Apple"},
        {:guess, 1900, ", Coffee, Purple, Orange"},
        {:lock, 1900, ", Coffee, Purple"},
        {:guess, 3760, ", Orange, 7."},
        {:settle, 0, "River, Apple, Coffee, Purple, Orange, 7."}
      ]

      assert for(count <- 1..5, do: said(Enum.take(events, count))) == [
               "River, Apple",
               "River, Apple, Coffee, Purple, Orange",
               "River, Apple, Coffee, Purple Orange",
               "River, Apple, Coffee, Purple, Orange, 7.",
               "River, Apple, Coffee, Purple, Orange, 7."
             ]
    end

    test "an utterance opens with a word, and a name may open with a point" do
      assert said([{:settle, 0, "Yes"}, {:guess, 900, ". When the"}]) == "Yes When the"
      assert said([{:settle, 0, "Yes"}, {:guess, 900, "."}]) == "Yes"
      assert said([{:guess, 0, ".env is"}, {:guess, 0, ".env is new"}]) == ".env is new"
      assert said([{:lock, 0, "Read"}, {:guess, 900, ".env first"}]) == "Read .env first"
    end

    test "the repeat is known by its state, whatever start the vendor gives it" do
      chunks = [{:lock, 0, "The balance is"}, {:lock, 3000, "ten dollars"}]

      assert said(chunks ++ [{:settle, 3000, "The balance is ten dollars."}]) ==
               "The balance is ten dollars."
    end

    test "a guess whose start moved forward still replaces the last one" do
      assert said([{:guess, 0, "hello"}, {:guess, 240, "hello there"}]) == "hello there"
      assert said([{:guess, 0, "hello"}, {:lock, 240, "hello there"}]) == "hello there"
    end

    test "the next utterance leaves the last one alone" do
      assert said([{:settle, 0, "One."}, {:guess, 900, "Tw"}, {:settle, 900, "Two."}]) ==
               "One. Two."
    end

    test "an event with no words takes back the guess and nothing locked" do
      assert said([{:lock, 0, "Hello"}, {:guess, 3000, "uh"}, {:settle, 3000, ""}]) == "Hello"
      assert said([{:guess, 0, "uh"}, {:lock, 0, ""}]) == ""

      silence = %Segment{text: "", t0_ms: 500, t1_ms: 900}

      for kind <- [:guess, :lock, :settle],
          do: assert({:none, _} = LiveTail.put(%LiveTail{}, kind, silence))
    end

    test "words taken back keep the segment's own order of times" do
      {_segment, tail} =
        LiveTail.put(%LiveTail{}, :guess, %Segment{text: "uh", t0_ms: 800, t1_ms: 900})

      {taken, _tail} = LiveTail.put(tail, :lock, %Segment{text: "", t0_ms: 0, t1_ms: 100})
      assert %Segment{text: "", t0_ms: 800, t1_ms: 800} = taken
    end
  end
end
