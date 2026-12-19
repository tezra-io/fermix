defmodule FermixCore.Coding.Home.Clip do
  @moduledoc "Verify completed mono PCM or Android Ogg Opus recordings before transcription."

  @max_ms 600_000
  @max_bytes 20_000_000
  @spec limits() :: map()
  def limits,
    do: %{
      formats: ["audio/ogg", "audio/wav"],
      max_duration_ms: @max_ms,
      max_bytes: @max_bytes,
      chunk_bytes: 18_432
    }

  @spec validate(binary(), String.t(), String.t()) :: :ok | {:error, atom()}
  def validate(data, type, sha)
      when is_binary(data) and byte_size(data) in 1..@max_bytes and is_binary(sha) do
    hash = Base.encode16(:crypto.hash(:sha256, data), case: :lower)

    if :crypto.hash_equals(hash, sha) and valid?(data, type),
      do: :ok,
      else: {:error, :invalid_audio}
  end

  def validate(_, _, _), do: {:error, :invalid_audio}

  defp valid?(
         <<"RIFF", riff::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
           rate::little-32, bytes::little-32, 2::little-16, 16::little-16, "data", n::little-32,
           pcm::binary>>,
         "audio/wav"
       ) do
    rate in [16_000, 24_000, 48_000] and bytes == rate * 2 and n > 0 and rem(n, 2) == 0 and
      n == byte_size(pcm) and riff == n + 36 and n * 1000 <= bytes * @max_ms
  end

  defp valid?(data, "audio/ogg"), do: ogg(data, nil, 0, 0, 0)
  defp valid?(_, _), do: false

  # Ogg Opus granule positions count 48 kHz samples regardless of the
  # capture rate. Require a consecutive single stream and the final page.
  defp ogg(
         <<"OggS", 0, flags, pos::little-64, serial::little-32, seq::little-32, _crc::32, n,
           table::binary-size(n), data::binary>>,
         stream,
         seq,
         previous,
         skip
       )
       when seq < 65_536 and n > 0 and (is_nil(stream) or serial == stream) do
    size = table |> :binary.bin_to_list() |> Enum.sum()

    with <<packet::binary-size(size), rest::binary>> <- data,
         {:ok, offset} <- preamble(seq, flags, packet, skip),
         true <- pos >= previous and pos <= @max_ms * 48 + offset do
      if Bitwise.band(flags, 4) == 4,
        do: seq > 1 and pos > offset and rest == "",
        else: ogg(rest, serial, seq + 1, pos, offset)
    else
      _ -> false
    end
  end

  defp ogg(_, _, _, _, _), do: false

  defp preamble(0, 2, <<"OpusHead", 1, 1, skip::little-16, _::binary-size(7)>>, _),
    do: {:ok, skip}

  defp preamble(1, 0, <<"OpusTags", _::binary>>, skip), do: {:ok, skip}
  defp preamble(n, flag, _, skip) when n >= 2 and flag in [0, 1, 4, 5], do: {:ok, skip}
  defp preamble(_, _, _, _), do: :error
end
