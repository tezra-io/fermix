defmodule FermixCore.Transcription.UpsampleTest do
  use ExUnit.Case, async: true

  alias FermixCore.Transcription.Upsample

  defp pcm(samples), do: for(sample <- samples, into: <<>>, do: <<sample::little-signed-16>>)
  defp samples(pcm), do: for(<<sample::little-signed-16 <- pcm>>, do: sample)

  defp whole(chunks) do
    {out, waiting} =
      Enum.reduce(chunks, {<<>>, <<>>}, fn chunk, {out, waiting} ->
        {audio, waiting} = Upsample.push(waiting, chunk)
        {out <> audio, waiting}
      end)

    out <> Upsample.flush(waiting)
  end

  test "two samples in are three out, the ones between on a straight line" do
    assert samples(whole([pcm([0, 300, 600, 900])])) == [0, 200, 400, 600, 800, 900]
    assert samples(whole([pcm([-32_768, 32_767, 32_767])])) == [-32_768, 10_922, 32_767, 32_767]
  end

  test "a second of audio is a second of audio" do
    second = pcm(for n <- 1..16_000, do: rem(n * 37, 2_000) - 1_000)
    assert byte_size(whole([second])) == 48_000
  end

  test "how the audio was cut up changes nothing, split samples included" do
    audio = pcm(for n <- 1..400, do: rem(n * 911, 30_000) - 15_000)

    for size <- [1, 2, 3, 5, 7, 64, 641] do
      assert whole(cut(audio, size)) == whole([audio]), "cut every #{size} bytes"
    end
  end

  test "what is left at the end is given out, and half a sample is not" do
    assert Upsample.flush(<<>>) == <<>>
    assert Upsample.flush(<<7>>) == <<>>
    assert samples(Upsample.flush(pcm([5]) <> <<7>>)) == [5]
    assert samples(Upsample.flush(pcm([0, 300]) <> <<7>>)) == [0, 200, 300]
  end

  defp cut(audio, size) when byte_size(audio) <= size, do: [audio]

  defp cut(audio, size) do
    <<chunk::binary-size(size), rest::binary>> = audio
    [chunk | cut(rest, size)]
  end
end
