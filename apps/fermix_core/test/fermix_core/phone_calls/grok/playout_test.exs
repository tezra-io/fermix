defmodule FermixCore.PhoneCalls.Grok.PlayoutTest do
  @moduledoc """
  A Grok call's play queue (`PhoneCalls.Grok.Playout`): what the voice said
  comes out in 20 ms frames, in order, every byte of it; a marker is
  reported only once what came before it has been played; a barge-in says
  where the listener stopped hearing each reply cut short, and which markers
  it dropped; and the queue is bounded. Pure; every id is invented.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias FermixCore.PhoneCalls.Grok.Playout
  alias FermixCore.PhoneCalls.Limits

  @frame 160

  defp part(item_id, response_id \\ "resp_1", index \\ 0),
    do: %{response_id: response_id, item_id: item_id, content_index: index}

  defp push!(playout, part, bytes) do
    {:ok, playout} = Playout.audio(playout, part, Base.encode64(bytes))
    playout
  end

  defp mark!(playout, marker) do
    {:ok, playout} = Playout.marker(playout, marker)
    playout
  end

  # Ticks until nothing is left, at most `max` times: each tick's markers and
  # frame, in order.
  defp play_out(playout, max \\ 10_000) do
    Enum.reduce_while(1..max, {[], playout}, fn _tick, {ticks, playout} ->
      if Playout.drained?(playout) do
        {:halt, {Enum.reverse(ticks), playout}}
      else
        {markers, frame, playout} = Playout.tick(playout)
        {:cont, {[{markers, frame} | ticks], playout}}
      end
    end)
  end

  defp frames_of(ticks), do: for({_markers, frame} <- ticks, frame, do: Base.decode64!(frame))

  defp padded(bytes) do
    case rem(byte_size(bytes), @frame) do
      0 -> bytes
      rest -> bytes <> :binary.copy(<<0xFF>>, @frame - rest)
    end
  end

  describe "frames" do
    test "audio is cut into 160-byte frames, played one a tick, the last padded with silence" do
      audio = :binary.copy(<<1>>, 400)
      playout = Playout.new() |> push!(part("item_1"), audio) |> Playout.response_done("resp_1")

      {ticks, playout} = play_out(playout)

      assert frames_of(ticks) == [
               :binary.copy(<<1>>, 160),
               :binary.copy(<<1>>, 160),
               :binary.copy(<<1>>, 80) <> :binary.copy(<<0xFF>>, 80)
             ]

      assert Playout.drained?(playout)
      assert {Playout.frame_bytes(), Playout.frame_ms()} == {160, 20}
    end

    test "a remainder waits for more of its part, and is never padded mid-reply" do
      playout = Playout.new() |> push!(part("item_1"), :binary.copy(<<2>>, 100))

      assert {[], nil, ^playout} = Playout.tick(playout)
      refute Playout.drained?(playout)

      playout = push!(playout, part("item_1"), :binary.copy(<<3>>, 60))
      {[], frame, playout} = Playout.tick(playout)
      assert Base.decode64!(frame) == :binary.copy(<<2>>, 100) <> :binary.copy(<<3>>, 60)
      assert Playout.drained?(playout)
    end

    test "audio of another part completes the one before it: its remainder is padded then" do
      playout =
        Playout.new()
        |> push!(part("item_1"), :binary.copy(<<4>>, 10))
        |> push!(part("item_2"), :binary.copy(<<5>>, 160))

      {ticks, _playout} = play_out(playout)

      assert frames_of(ticks) == [
               :binary.copy(<<4>>, 10) <> :binary.copy(<<0xFF>>, 150),
               :binary.copy(<<5>>, 160)
             ]
    end

    test "a response that is done pads only its own part's remainder" do
      playout = Playout.new() |> push!(part("item_1", "resp_1"), :binary.copy(<<6>>, 10))

      assert Playout.response_done(playout, "resp_other") == playout
      refute Playout.drained?(Playout.response_done(playout, "resp_other"))

      {ticks, playout} = playout |> Playout.response_done("resp_1") |> play_out()
      assert [frame] = frames_of(ticks)
      assert byte_size(frame) == 160
      assert Playout.drained?(playout)
    end

    test "text that is no base64 is refused, and nothing changes" do
      playout = push!(Playout.new(), part("item_1"), :binary.copy(<<7>>, 160))
      assert Playout.audio(playout, part("item_1"), "not base64!") == {:error, :invalid_audio}
    end

    property "frames out are the bytes in, in order, however they were chunked" do
      check all(
              chunks <- list_of(binary(max_length: 500), min_length: 1, max_length: 12),
              max_runs: 50
            ) do
        playout =
          chunks
          |> Enum.reduce(Playout.new(), &push!(&2, part("item_1"), &1))
          |> Playout.response_done("resp_1")

        {ticks, _playout} = play_out(playout)
        assert IO.iodata_to_binary(frames_of(ticks)) == padded(IO.iodata_to_binary(chunks))
        assert Enum.all?(frames_of(ticks), &(byte_size(&1) == @frame))
      end
    end
  end

  describe "markers" do
    test "a marker on an empty queue is reported at the next tick, with no frame" do
      playout = mark!(Playout.new(), :said)
      refute Playout.drained?(playout)

      assert {[:said], nil, playout} = Playout.tick(playout)
      assert Playout.drained?(playout)
    end

    test "a finish after the goodbye is reported once its last frame has been played" do
      playout =
        Playout.new()
        |> push!(part("item_1"), :binary.copy(<<8>>, 320))
        |> mark!({:finish, :done})
        |> Playout.response_done("resp_1")

      assert {[], first, playout} = Playout.tick(playout)
      assert {[], second, playout} = Playout.tick(playout)
      assert is_binary(first) and is_binary(second)
      assert {[{:finish, :done}], nil, playout} = Playout.tick(playout)
      assert Playout.drained?(playout)
    end

    test "a marker that arrives behind a remainder waits for the frame it becomes" do
      playout =
        Playout.new()
        |> push!(part("item_1"), :binary.copy(<<9>>, 200))
        |> mark!(:after_200)

      # 160 bytes are a frame; the 40 left wait, and the marker behind them.
      assert {[], frame, playout} = Playout.tick(playout)
      assert byte_size(Base.decode64!(frame)) == 160
      assert {[], nil, playout} = Playout.tick(playout)

      playout = Playout.response_done(playout, "resp_1")
      assert {[], padded, playout} = Playout.tick(playout)
      assert binary_part(Base.decode64!(padded), 0, 40) == :binary.copy(<<9>>, 40)
      assert {[:after_200], nil, _playout} = Playout.tick(playout)
    end

    property "a marker is never reported before every byte that came before it was played" do
      step = one_of([tuple({constant(:audio), binary(max_length: 400)}), constant(:marker)])

      check all(steps <- list_of(step, min_length: 1, max_length: 20), max_runs: 50) do
        {playout, before, _bytes} =
          Enum.reduce(steps, {Playout.new(), %{}, 0}, fn
            {:audio, bytes}, {playout, before, total} ->
              {push!(playout, part("item_1"), bytes), before, total + byte_size(bytes)}

            :marker, {playout, before, total} ->
              id = map_size(before)
              {mark!(playout, id), Map.put(before, id, total), total}
          end)

        {ticks, _playout} = playout |> Playout.response_done("resp_1") |> play_out()

        # Bytes played before each tick's markers are reported.
        Enum.reduce(ticks, 0, fn {markers, frame}, played ->
          for id <- markers, do: assert(played >= Map.fetch!(before, id))
          if frame, do: played + @frame, else: played
        end)

        reported = for {markers, _frame} <- ticks, id <- markers, do: id
        assert reported == Enum.sort(Map.keys(before))
      end
    end
  end

  describe "clear/1, a barge-in" do
    test "drops what was not played and says how much of each reply cut short was released" do
      playout =
        Playout.new()
        |> push!(part("item_1"), :binary.copy(<<1>>, 160 * 5))
        |> mark!({:transcript, "words not yet heard"})
        |> mark!({:finish, :done})

      {_markers, _frame, playout} = Playout.tick(playout)
      {_markers, _frame, playout} = Playout.tick(playout)

      assert {[%{item_id: "item_1", content_index: 0, audio_end_ms: 40}], dropped, cleared} =
               Playout.clear(playout)

      # What was dropped, in order: the finish among it, so the caller knows
      # the called party spoke over the goodbye.
      assert dropped == [{:transcript, "words not yet heard"}, {:finish, :done}]
      assert Playout.drained?(cleared)
      assert {[], nil, _cleared} = Playout.tick(cleared)
    end

    test "markers waiting behind a remainder are dropped too, after the queued ones" do
      playout =
        Playout.new()
        |> mark!(:queued)
        |> push!(part("item_1"), :binary.copy(<<1>>, 50))
        |> mark!(:held_1)
        |> mark!(:held_2)

      assert {[%{item_id: "item_1", audio_end_ms: 0}], [:queued, :held_1, :held_2], cleared} =
               Playout.clear(playout)

      assert cleared == Playout.new()
    end

    test "a marker already reported is never among the dropped" do
      playout = Playout.new() |> mark!(:heard) |> push!(part("item_1"), :binary.copy(<<1>>, 320))
      assert {[:heard], _frame, playout} = Playout.tick(playout)
      assert {[_target], [], _cleared} = Playout.clear(playout)
    end

    test "a reply played to its end is no target; the part still receiving audio is one" do
      playout =
        Playout.new()
        |> push!(part("item_1", "resp_1"), :binary.copy(<<1>>, 160))
        |> Playout.response_done("resp_1")

      {_markers, _frame, played} = Playout.tick(playout)
      assert Playout.clear(played) == {[], [], Playout.new()}

      # Every frame received was played, and more of it may still come.
      open = push!(Playout.new(), part("item_2", "resp_2"), :binary.copy(<<1>>, 320))
      {_m, _f, open} = Playout.tick(open)
      {_m, _f, open} = Playout.tick(open)

      assert {[%{item_id: "item_2", content_index: 0, audio_end_ms: 40}], [], _cleared} =
               Playout.clear(open)
    end

    test "a reply cut before any of it played is a target at 0 ms" do
      playout = push!(Playout.new(), part("item_3", "resp_3", 1), :binary.copy(<<1>>, 50))

      assert {[%{item_id: "item_3", content_index: 1, audio_end_ms: 0}], [], _cleared} =
               Playout.clear(playout)
    end

    property "each target's milliseconds are the frames of it released, 20 a frame" do
      check all(
              frames <- integer(1..40),
              played <- integer(0..60),
              max_runs: 50
            ) do
        playout = push!(Playout.new(), part("item_1"), :binary.copy(<<1>>, frames * @frame))

        playout =
          Enum.reduce(1..played//1, playout, fn _tick, acc ->
            {_markers, _frame, acc} = Playout.tick(acc)
            acc
          end)

        # The part never closed, so it is a target however much of it played.
        assert {[%{audio_end_ms: ms}], [], _cleared} = Playout.clear(playout)
        assert ms == min(played, frames) * Playout.frame_ms()
      end
    end
  end

  describe "bounds" do
    test "audio past the queue's bound is an overrun, and nothing changes" do
      max = Limits.max_play_queue_frames()
      full = push!(Playout.new(), part("item_1"), :binary.copy(<<1>>, max * @frame))

      assert Playout.audio(full, part("item_1"), Base.encode64(<<1>>)) == {:error, :overrun}
      assert Playout.audio(full, part("item_2"), Base.encode64(<<1>>)) == {:error, :overrun}

      # A remainder waiting counts as a frame, so its padding always fits.
      almost = push!(Playout.new(), part("item_1"), :binary.copy(<<1>>, (max - 1) * @frame + 1))

      assert Playout.audio(almost, part("item_1"), Base.encode64(:binary.copy(<<1>>, 160))) ==
               {:error, :overrun}

      {ticks, _playout} = almost |> Playout.response_done("resp_1") |> play_out()
      assert length(frames_of(ticks)) == max
    end

    test "markers past the bound are an overrun too" do
      max = Limits.max_play_queue_frames()
      full = Enum.reduce(1..max, Playout.new(), &mark!(&2, &1))

      assert Playout.marker(full, :one_more) == {:error, :overrun}
      {[_first | _rest] = reported, nil, played} = Playout.tick(full)
      assert length(reported) == max
      assert {:ok, _playout} = Playout.marker(played, :one_more)
    end

    test "an item played to its end is forgotten, so accounting holds only what can be cut" do
      playout =
        Enum.reduce(1..50, Playout.new(), fn n, acc ->
          acc
          |> push!(part("item_#{n}", "resp_#{n}"), :binary.copy(<<1>>, 160))
          |> Playout.response_done("resp_#{n}")
        end)

      {_ticks, played} = play_out(playout)
      assert played.items == %{}
      assert Playout.clear(played) == {[], [], Playout.new()}
    end
  end
end
