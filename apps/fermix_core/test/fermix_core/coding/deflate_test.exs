defmodule FermixCore.Coding.DeflateTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Deflate

  @bound 1_048_576
  @header %{"t" => "companion_line", "channel" => 2}
  # What one step of zlib hands over: what a refused line held past its bound.
  @step 65_536

  defp line(bytes),
    do: binary_part(:binary.copy(~s({"title":"Lantern notes"},), 60_000), 0, bytes)

  defp packed(bytes), do: :zlib.zip(bytes)
  defp unpack(bytes, bound \\ @bound), do: Deflate.unpack(%{"z" => "deflate"}, bytes, bound)

  test "a line of 1,400 bytes is packed and one of 1,399 is not" do
    short = line(1_399)
    assert Deflate.pack(@header, short) == {@header, short}

    long = line(1_400)
    assert {header, bytes} = Deflate.pack(@header, long)
    assert header == Map.put(@header, "z", "deflate")
    assert byte_size(bytes) < 1_400
    assert Deflate.unpack(header, bytes, @bound) == {:ok, long}
  end

  test "a line that packing does not make smaller goes as it is" do
    noise = :crypto.strong_rand_bytes(4_096)
    assert Deflate.pack(@header, noise) == {@header, noise}
  end

  test "a packed line is one raw Deflate stream, whose last block ends it" do
    {_header, bytes} = Deflate.pack(@header, line(20_000))
    assert :zlib.unzip(bytes) == line(20_000)
  end

  # Nothing of one line is left to help pack the next, so no line's size
  # tells of another's words.
  test "each line is packed alone" do
    first = line(6_000)
    {_header, alone} = Deflate.pack(@header, first)
    for _n <- 1..3, do: assert({_same, ^alone} = Deflate.pack(@header, first))
  end

  test "a payload with no mark is what was sent, whatever its bytes" do
    assert Deflate.unpack(@header, packed("hello"), @bound) == {:ok, packed("hello")}
  end

  test "a mark this version does not know is refused, never read as a plain line" do
    for mark <- ["gzip", "DEFLATE", "", true, nil],
        do:
          assert(
            Deflate.unpack(%{"z" => mark}, packed("hello"), @bound) == {:error, :not_deflate}
          )
  end

  test "a line of exactly the bound is read, and one byte more is refused" do
    assert {:ok, whole} = unpack(packed(line(@bound)))
    assert byte_size(whole) == @bound
    assert {:error, {:unpacks_past, @bound, held}} = unpack(packed(line(@bound + 1)))
    assert held == @bound + 1
  end

  # 256 MiB in a quarter of a mebibyte: unpacking stops within a step of the
  # bound, so nothing near the whole is ever held.
  test "unpacking stops at the bound, not after" do
    bomb = packed(:binary.copy(:binary.copy(<<0>>, 65_536), 4_096))
    assert byte_size(bomb) < @bound
    assert {:error, {:unpacks_past, @bound, held}} = unpack(bomb)
    assert held <= @bound + @step
    assert {:error, {:unpacks_past, 100, held}} = unpack(bomb, 100)
    assert held <= 100 + @step
  end

  test "bytes that are not one whole Deflate stream and nothing else are refused" do
    good = packed(line(40_000))

    for bytes <- [
          ~s({"type":"coding_list"}),
          <<>>,
          binary_part(good, 0, byte_size(good) - 1),
          good <> <<0>>,
          good <> :crypto.strong_rand_bytes(20_000),
          good <> good,
          :zlib.compress(line(40_000)),
          :zlib.gzip(line(40_000))
        ] do
      assert unpack(bytes) == {:error, :not_deflate}
    end
  end

  test "the stream is closed whether the line was read, refused or too long" do
    session = :trace.session_create(__MODULE__, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)
    # A session's own tracer cannot be traced, so the reader is a process apart.
    reader = start_supervised!({Agent, fn -> nil end})
    Code.ensure_loaded!(:zlib)
    1 = :trace.function(session, {:zlib, :open, 0}, true, [:global])
    1 = :trace.function(session, {:zlib, :close, 1}, true, [:global])
    1 = :trace.process(session, reader, true, [:call, :arity])

    for bytes <- [packed("hello"), "not deflate", packed(line(200))] do
      Agent.get(reader, fn _ -> unpack(bytes, 100) end)
      assert_receive {:trace, ^reader, :call, {:zlib, :open, 0}}, 10_000
      assert_receive {:trace, ^reader, :call, {:zlib, :close, 1}}, 10_000
    end
  end
end
