defmodule FermixCore.Realtime.JpegSidesTest do
  # What the voice is told a still measures comes from the still itself, and
  # only a still the WebRTC helper decodes is readable at all.
  use ExUnit.Case, async: true

  alias FermixCore.Realtime.JpegSides

  @picture Path.expand("../../../priv/webrtc_helper/fixtures/picture.json", __DIR__)

  @soi <<0xFF, 0xD8>>
  @eoi <<0xFF, 0xD9>>
  @app0 <<0xFF, 0xE0, 0, 16, "JFIF", 0, 1, 1, 0, 0, 1, 0, 1, 0, 0>>
  @quant <<0xFF, 0xDB, 0, 4, 0, 1>>

  defp sof(marker, precision, height, width),
    do: <<0xFF, marker, 0, 11, precision, height::16, width::16, 1, 1, 0x11, 0>>

  defp jpeg(segments), do: IO.iodata_to_binary([@soi, segments, @eoi])

  test "the helper protocol's picture fixture reads as the sides its op names" do
    %{"jpeg" => jpeg, "width" => width, "height" => height} =
      @picture |> File.read!() |> Jason.decode!()

    assert JpegSides.read(Base.decode64!(jpeg)) == {:ok, {width, height}}
  end

  test "a baseline, extended or progressive still reads as its width and height" do
    for marker <- [0xC0, 0xC1, 0xC2] do
      assert JpegSides.read(jpeg([@app0, @quant, sof(marker, 8, 48, 64)])) == {:ok, {64, 48}}
    end

    assert JpegSides.read(jpeg([sof(0xC0, 8, 4_096, 1)])) == {:ok, {1, 4_096}}
  end

  test "fill bytes and stand-alone markers before a segment are stepped over" do
    assert JpegSides.read(jpeg([<<0xFF, 0xFF>>, @app0, <<0xFF, 0xD0>>, sof(0xC0, 8, 9, 7)])) ==
             {:ok, {7, 9}}
  end

  test "a still the helper would not decode is unreadable" do
    for {why, bytes} <- [
          {"12-bit samples", jpeg([sof(0xC1, 12, 48, 64)])},
          {"lossless", jpeg([sof(0xC3, 8, 48, 64)])},
          {"arithmetic-coded", jpeg([sof(0xC9, 8, 48, 64)])},
          {"height left to a later segment", jpeg([sof(0xC0, 8, 0, 64)])},
          {"a side past 4,096", jpeg([sof(0xC0, 8, 48, 4_097)])},
          {"a scan before any frame", jpeg([@quant, <<0xFF, 0xDA, 0, 2>>, sof(0xC0, 8, 4, 4)])},
          {"no end-of-image", IO.iodata_to_binary([@soi, sof(0xC0, 8, 48, 64)])},
          {"a segment past the bytes", jpeg([<<0xFF, 0xE1, 0x7F, 0xFF, 0>>])},
          {"a frame segment cut short", jpeg([<<0xFF, 0xC0, 0, 11, 8, 0, 48>>])},
          {"not a JPEG", <<0x89, "PNG", 13, 10, 26, 10>>},
          {"empty", ""},
          {"only the markers", @soi <> @eoi}
        ] do
      assert JpegSides.read(bytes) == :error, why
    end
  end

  test "the walk to the frame is bounded" do
    many = List.duplicate(@quant, 64)
    assert JpegSides.read(jpeg([many, sof(0xC0, 8, 48, 64)])) == :error
    assert JpegSides.read(jpeg([tl(many), sof(0xC0, 8, 48, 64)])) == {:ok, {64, 48}}
  end
end
