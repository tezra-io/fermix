defmodule FermixCore.Realtime.JpegSides do
  @moduledoc """
  A still's own width and height, read from its JPEG start-of-frame segment:
  what the WebRTC helper is told a picture measures (M117 Stage 3), never what
  the client that sent the still claimed. Pure.

  A still is readable only as the helper takes one: a baseline, extended or
  progressive JPEG (`SOF0`, `SOF1`, `SOF2`) of 8-bit samples, each side 1 to
  4,096, opening with its start-of-image marker and closing with its
  end-of-image marker. Anything else (a lossless or arithmetic-coded JPEG, a
  height the frame leaves to a later segment, a segment that runs past the
  bytes, no start-of-frame before the scan) is `:error`: the voice is not
  shown it.
  """

  @max_side 4_096
  # Segments walked before the start-of-frame: a real still has a handful (its
  # APP, quantisation and Huffman tables); past this the bytes are not one.
  @max_segments 64
  @sof_markers [0xC0, 0xC1, 0xC2]
  # The other start-of-frame markers: lossless, hierarchical and
  # arithmetic-coded JPEGs, which the helper does not decode.
  @other_sof_markers [0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF]
  # Markers that stand alone, with no length after them: TEM and RST0-7.
  @standalone [0x01, 0xD0, 0xD1, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7]
  # Markers no segment before the start-of-frame may be: another start of
  # image, the end of it, or the scan.
  @not_before_frame [0xD8, 0xD9, 0xDA] ++ @sof_markers ++ @other_sof_markers

  @doc "The JPEG's `{width, height}`, or `:error` when the helper could not take it."
  @spec read(binary()) :: {:ok, {pos_integer(), pos_integer()}} | :error
  def read(<<0xFF, 0xD8, rest::binary>> = jpeg) do
    if ends_with_eoi?(jpeg), do: segments(rest, @max_segments), else: :error
  end

  def read(jpeg) when is_binary(jpeg), do: :error

  defp ends_with_eoi?(jpeg), do: binary_part(jpeg, byte_size(jpeg), -2) == <<0xFF, 0xD9>>

  defp segments(_rest, 0), do: :error

  # Fill bytes: any number of 0xFF may stand before a marker.
  defp segments(<<0xFF, 0xFF, rest::binary>>, left), do: segments(<<0xFF, rest::binary>>, left)

  defp segments(<<0xFF, marker, rest::binary>>, left) when marker in @standalone,
    do: segments(rest, left - 1)

  defp segments(<<0xFF, marker, length::16, rest::binary>>, _left)
       when marker in @sof_markers and length >= 8 and byte_size(rest) >= length - 2,
       do: sides(rest)

  defp segments(<<0xFF, marker, length::16, rest::binary>>, left)
       when marker not in @not_before_frame and length >= 2 and byte_size(rest) >= length - 2 do
    skip = length - 2
    <<_segment::binary-size(skip), next::binary>> = rest
    segments(next, left - 1)
  end

  defp segments(_bytes, _left), do: :error

  defp sides(<<8, height::16, width::16, _rest::binary>>)
       when height in 1..@max_side and width in 1..@max_side,
       do: {:ok, {width, height}}

  defp sides(_frame), do: :error
end
