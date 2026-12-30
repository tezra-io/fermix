defmodule FermixCore.Transcription.Upsample do
  @moduledoc """
  The 16 kHz audio every stream session is pushed, at the 24 kHz OpenAI takes.

  Two samples in are three out, the ones between read off a straight line. That
  needs the sample after each pair, so the end of one chunk waits for the start
  of the next, a split sample included: `push/2` hands back what is waiting and
  `flush/1` gives out what is left at the end. The result is the same however
  the audio was cut up.

  Pure: no process, no sends.
  """

  @doc "The audio `pcm` completes, and what waits for the next chunk. Starts from `\"\"`."
  @spec push(binary(), binary()) :: {binary(), binary()}
  def push(waiting, pcm) when is_binary(waiting) and is_binary(pcm),
    do: stretch(waiting <> pcm, <<>>)

  @doc "The last of the audio. Half a sample is no sound and is left out."
  @spec flush(binary()) :: binary()
  def flush(<<_a::binary-size(2), b::binary-size(2), _half::binary>> = waiting) do
    {audio, _last} = stretch(binary_part(waiting, 0, 4) <> b, <<>>)
    audio
  end

  def flush(<<a::binary-size(2), _half::binary>>), do: a
  def flush(waiting) when is_binary(waiting), do: <<>>

  defp stretch(
         <<a::little-signed-16, b::little-signed-16, c::little-signed-16, tail::binary>>,
         out
       ) do
    out =
      <<out::binary, a::little-signed-16, div(a + 2 * b, 3)::little-signed-16,
        div(2 * b + c, 3)::little-signed-16>>

    stretch(<<c::little-signed-16, tail::binary>>, out)
  end

  defp stretch(waiting, out), do: {out, waiting}
end
