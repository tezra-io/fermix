defmodule FermixChannels.Mobile.CborTest do
  # The CBOR an iPhone's App Attest writes reaches this reader before the
  # owner is asked, so it reads only what App Attest writes and every read is
  # bounded: by the input, by depth and by the number of items.
  use ExUnit.Case, async: true

  alias FermixChannels.Mobile.Cbor
  alias FermixChannels.Test.AppAttest, as: Attest

  describe "what App Attest writes" do
    test "integers, byte strings, text, arrays and maps decode" do
      term =
        {:map,
         [
           {"fmt", "apple-appattest"},
           {"list", [0, 23, 24, 255, 256, 65_536, -1, -7, -25]},
           {1, {:bytes, <<0, 1, 2>>}},
           {-2, {:map, [{"inner", [{:bytes, <<>>}, ""]}]}}
         ]}

      assert Cbor.decode(Attest.cbor(term)) ==
               {:ok,
                %{
                  "fmt" => "apple-appattest",
                  "list" => [0, 23, 24, 255, 256, 65_536, -1, -7, -25],
                  1 => {:bytes, <<0, 1, 2>>},
                  -2 => %{"inner" => [{:bytes, <<>>}, ""]}
                }}
    end

    test "a byte string and a text string are never taken for each other" do
      assert Cbor.decode(Attest.cbor("text")) == {:ok, "text"}
      assert Cbor.decode(Attest.cbor({:bytes, "text"})) == {:ok, {:bytes, "text"}}
    end

    test "an eight-byte argument is read" do
      assert Cbor.decode(<<0::3, 27::5, 4_294_967_296::64>>) == {:ok, 4_294_967_296}
    end

    test "decode_one returns what follows the item" do
      bytes = Attest.cbor({:map, [{1, 2}]}) <> "the rest"
      assert Cbor.decode_one(bytes) == {:ok, %{1 => 2}, "the rest"}
    end
  end

  describe "what is refused" do
    test "bytes after the one item" do
      assert Cbor.decode(Attest.cbor(1) <> <<0>>) == {:error, :trailing_bytes}
    end

    test "an input that ends early" do
      assert Cbor.decode(<<>>) == {:error, :truncated}

      for bytes <- [
            Attest.cbor({:bytes, "four"}),
            Attest.cbor("text"),
            Attest.cbor([1, 2]),
            Attest.cbor({:map, [{1, 2}]}),
            <<0::3, 25::5, 1>>
          ] do
        cut = binary_part(bytes, 0, byte_size(bytes) - 1)
        assert Cbor.decode(cut) == {:error, :truncated}, inspect(cut)
      end
    end

    test "a length past the input, however large it claims to be" do
      assert Cbor.decode(<<2::3, 27::5, 0xFFFFFFFFFFFFFFFF::64, 1, 2, 3>>) == {:error, :truncated}
      assert Cbor.decode(<<4::3, 27::5, 0xFFFFFFFFFFFFFFFF::64>>) == {:error, :truncated}
      assert Cbor.decode(<<5::3, 26::5, 0xFFFFFFFF::32>>) == {:error, :truncated}
    end

    test "an indefinite length and a reserved length" do
      for major <- 2..5 do
        assert Cbor.decode(<<major::3, 31::5, 0xFF>>) == {:error, :indefinite_length}
      end

      for info <- 28..30 do
        assert Cbor.decode(<<0::3, info::5, 0>>) == {:error, :malformed_length}
      end
    end

    test "a tag, a float and a simple value" do
      # tag 1 on an integer, false, null, a half float
      for bytes <- [<<0xC1, 0x00>>, <<0xF4>>, <<0xF6>>, <<0xF9, 0x00, 0x00>>] do
        assert Cbor.decode(bytes) == {:error, :unsupported_item}, inspect(bytes)
      end
    end

    test "text that is not UTF-8" do
      assert Cbor.decode(<<3::3, 2::5, 0xFF, 0xFE>>) == {:error, :invalid_utf8}
    end

    test "a map key given twice, and a key that is not an integer or text" do
      assert Cbor.decode(Attest.cbor({:map, [{"a", 1}, {"a", 2}]})) == {:error, :duplicate_key}
      assert Cbor.decode(Attest.cbor({:map, [{{:bytes, "a"}, 1}]})) == {:error, :unsupported_key}
      assert Cbor.decode(Attest.cbor({:map, [{[1], 1}]})) == {:error, :unsupported_key}
    end

    test "items nested deeper than the bound" do
      nest = fn depth -> Enum.reduce(1..depth, 0, fn _level, inner -> [inner] end) end

      assert {:ok, _nested} = Cbor.decode(Attest.cbor(nest.(Cbor.max_depth() - 1)))
      assert Cbor.decode(Attest.cbor(nest.(Cbor.max_depth()))) == {:error, :too_deep}
    end

    test "more items than the bound" do
      # The array is one item, and each element one more.
      fits = List.duplicate(0, Cbor.max_items() - 1)
      assert {:ok, ^fits} = Cbor.decode(Attest.cbor(fits))
      assert Cbor.decode(Attest.cbor([0 | fits])) == {:error, :too_many_items}
    end

    test "random bytes never raise" do
      :rand.seed(:exsss, {27, 12, 31})

      for size <- 0..512 do
        bytes = :rand.bytes(size)

        assert match?({:ok, _value}, Cbor.decode(bytes)) or
                 match?({:error, _}, Cbor.decode(bytes))
      end
    end
  end
end
