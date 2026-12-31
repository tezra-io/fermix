defmodule FermixCore.Transcription.Eval.LiveTest do
  use ExUnit.Case, async: true

  alias FermixCore.Transcription.Eval
  alias FermixCore.Transcription.Eval.Live
  alias FermixCore.Transcription.Segment

  # A live backend that hears each clip's phrase: a guess at the first sound,
  # the phrase settled at `finish/1` (the clip known by how much sound came),
  # then the close. Built on the stream contract's messages
  # (`FermixCore.Transcription.StreamSession`).
  defmodule HearsThePhrase do
    def name, do: :hears
    def capabilities, do: %{streaming?: true, local?: false, live?: true, waits?: false}
    def configured?(_opts), do: :ok

    def open_live(consumer, _opts), do: {:ok, spawn_link(fn -> listen(consumer, 0) end)}

    defp listen(consumer, bytes) do
      receive do
        {:"$gen_cast", {:push_pcm, pcm}} ->
          if bytes == 0, do: segment(consumer, "the", false)
          listen(consumer, bytes + byte_size(pcm))

        {:"$gen_cast", :finish} ->
          segment(consumer, phrase(bytes), true)
          send(consumer, {:transcript_stream_closed, self(), %{dropped: 0, segments: 2}})
      end
    end

    defp phrase(bytes) do
      Enum.find_value(Eval.fixtures(), fn fixture ->
        if File.stat!(Live.pcm_path(fixture)).size == bytes, do: fixture.phrase
      end)
    end

    defp segment(consumer, text, final?) do
      segment = %Segment{text: text, t0_ms: 0, t1_ms: 0, final?: final?}
      send(consumer, {:transcript_segment, self(), segment})
    end
  end

  defmodule FailsToOpen do
    def name, do: :refuses
    def capabilities, do: %{streaming?: true, local?: false, live?: true, waits?: false}
    def configured?(_opts), do: :ok
    def open_live(_consumer, _opts), do: {:error, :unreachable}
  end

  # A session that ends at the first sound with nothing said, as a crash would.
  defmodule DiesSilently do
    def name, do: :dies
    def capabilities, do: %{streaming?: true, local?: false, live?: true, waits?: false}
    def configured?(_opts), do: :ok

    def open_live(_consumer, _opts) do
      {:ok,
       spawn(fn ->
         receive do
           {:"$gen_cast", {:push_pcm, _pcm}} -> exit(:boom)
         end
       end)}
    end
  end

  test "every fixture has its sound as whole 16 kHz samples, a second or more of it" do
    for fixture <- Eval.fixtures() do
      pcm = File.read!(Live.pcm_path(fixture))
      assert rem(byte_size(pcm), 2) == 0
      assert byte_size(pcm) >= 32_000, "#{fixture.file}: under a second of sound"
    end
  end

  test "streams each clip and grades the settled text, with how long each step took" do
    %{results: rows, summary: summary} =
      Live.run(backends: [{:hears, HearsThePhrase}], realtime?: false)

    assert length(rows) == length(Eval.fixtures())

    for row <- rows do
      assert %{backend: :hears, recall: 1.0, pass?: true, error: nil} = row
      assert is_integer(row.open_ms) and row.open_ms >= 0
      assert is_integer(row.first_ms) and row.first_ms >= 0
      assert is_integer(row.final_ms) and row.final_ms >= 0
    end

    assert summary.per_backend == %{hears: %{passed: 3, total: 3}}
  end

  test "a stream that cannot open is a failing row in its own words, never a raised run" do
    %{results: [row | _rest]} = Live.run(backends: [{:refuses, FailsToOpen}], realtime?: false)
    assert %{backend: :refuses, pass?: false, error: :unreachable, transcript: nil} = row
  end

  test "a session that dies with nothing said is a failing row, not a wait and a raise" do
    %{results: rows} = Live.run(backends: [{:dies, DiesSilently}], realtime?: false)

    for row <- rows do
      assert %{backend: :dies, pass?: false, error: {:session_down, :boom}} = row
    end
  end

  test "--backend keeps one backend" do
    backends = [{:hears, HearsThePhrase}, {:refuses, FailsToOpen}]

    %{results: rows} = Live.run(backends: backends, backend: :hears, realtime?: false)

    assert Enum.all?(rows, &(&1.backend == :hears))
  end

  # M129 Stage 0's bar: on-device text is final within half a second of the end
  # of the sound. A hosted backend's time is the network's, reported only.
  describe "verdict/4" do
    test "on-device speech passes on recall and on settling within 500 ms" do
      assert Live.verdict(:local, 1.0, 500, 0.8)
      refute Live.verdict(:local, 1.0, 501, 0.8)
      refute Live.verdict(:local, 0.6, 100, 0.8)
    end

    test "a hosted backend passes on recall alone" do
      assert Live.verdict(:openai, 1.0, 2_000, 0.8)
      refute Live.verdict(:openai, 0.6, 100, 0.8)
    end
  end
end
