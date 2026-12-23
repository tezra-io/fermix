defmodule FermixCore.Coding.Deflate do
  @moduledoc """
  A Code line made smaller for the network: raw Deflate (RFC 1951) of one
  line, or of one invocation's JSON. The header of what is packed says
  `"z": "deflate"`.

  Each line is packed alone, before it is encrypted. `unpack/3` stops at the
  bound it is given, having held at most one step of zlib past it (16 KiB),
  and takes one whole stream and nothing after it.

  Packed lines cross only to a phone that asked for them and between two
  linked computers that both have this Code version. Pure.
  """

  # Below one packet there is nothing to save.
  @least_bytes 1_400
  # Raw: no zlib header and no checksum, as `:zlib.zip/1` writes.
  @window_bits -15

  @type refusal ::
          :not_deflate | {:unpacks_past, bound :: pos_integer(), held :: pos_integer()}

  @doc "`line` packed, and `header` marked so, when that makes it smaller; both as they came if not."
  @spec pack(map(), binary()) :: {map(), binary()}
  def pack(header, line) when is_map(header) and is_binary(line) do
    packed = if byte_size(line) >= @least_bytes, do: :zlib.zip(line), else: line

    if byte_size(packed) < byte_size(line),
      do: {Map.put(header, "z", "deflate"), packed},
      else: {header, line}
  end

  @doc "The line under `header`, of at most `bound` bytes when it was packed."
  @spec unpack(map(), binary(), pos_integer()) :: {:ok, binary()} | {:error, refusal()}
  def unpack(%{"z" => "deflate"}, bytes, bound)
      when is_binary(bytes) and is_integer(bound) and bound > 0 do
    stream = :zlib.open()

    try do
      :ok = :zlib.inflateInit(stream, @window_bits, :error)
      inflate(stream, :zlib.safeInflate(stream, bytes), [], 0, bound)
    catch
      :error, :data_error -> {:error, :not_deflate}
    after
      :zlib.close(stream)
    end
  end

  def unpack(%{"z" => _unknown}, bytes, _bound) when is_binary(bytes), do: {:error, :not_deflate}
  def unpack(header, line, _bound) when is_map(header) and is_binary(line), do: {:ok, line}

  # Each step reads up to 8 KiB or gives up to 16, so the steps are as
  # bounded as the bytes on either side.
  defp inflate(stream, {step, output}, held, size, bound) do
    size = size + IO.iodata_length(output)
    held = [held | output]

    cond do
      size > bound -> {:error, {:unpacks_past, bound, size}}
      step == :continue -> inflate(stream, :zlib.safeInflate(stream, []), held, size, bound)
      step == :finished -> whole(stream, held)
    end
  end

  # Ending a stream whose last block never came is a data error.
  defp whole(stream, held) do
    :ok = :zlib.inflateEnd(stream)
    {:ok, IO.iodata_to_binary(held)}
  end
end
