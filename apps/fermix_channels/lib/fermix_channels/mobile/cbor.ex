defmodule FermixChannels.Mobile.Cbor do
  @moduledoc """
  Reads the CBOR an iPhone's App Attest writes (RFC 8949): the attestation
  object of a `pair_request`, the assertion of a `hello`, and the key and the
  extensions inside authenticator data.

  The bytes come from a phone no owner has approved yet, so every read is
  bounded: by its input, by how deep items nest and by how many items there
  are. Only what App Attest writes is read: integers, byte strings, text
  strings of valid UTF-8, arrays, and maps keyed by integers or text, each of
  a definite length. A tag, a float, a simple value, an indefinite length, a
  map key given twice, any other key and a length past the input are refused.

  A byte string decodes to `{:bytes, binary}` and a text string to a binary,
  so the two are never taken for each other.
  """

  @max_depth 4
  @max_items 64
  @unsigned 0
  @negative 1
  @byte_string 2
  @text_string 3
  @array 4
  @map 5

  @type value ::
          integer()
          | {:bytes, binary()}
          | String.t()
          | [value()]
          | %{optional(integer() | String.t()) => value()}
  @type reason ::
          :truncated
          | :trailing_bytes
          | :too_deep
          | :too_many_items
          | :indefinite_length
          | :malformed_length
          | :unsupported_item
          | :unsupported_key
          | :duplicate_key
          | :invalid_utf8

  @doc "The deepest items may nest, the outermost counted as one."
  @spec max_depth() :: pos_integer()
  def max_depth, do: @max_depth

  @doc "The most items one read takes, every key and value counted."
  @spec max_items() :: pos_integer()
  def max_items, do: @max_items

  @doc "Reads `bytes` as exactly one item; anything after it is refused."
  @spec decode(binary()) :: {:ok, value()} | {:error, reason()}
  def decode(bytes) when is_binary(bytes) do
    case decode_one(bytes) do
      {:ok, value, <<>>} -> {:ok, value}
      {:ok, _value, _rest} -> {:error, :trailing_bytes}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Reads the one item `bytes` starts with, and returns what follows it."
  @spec decode_one(binary()) :: {:ok, value(), binary()} | {:error, reason()}
  def decode_one(bytes) when is_binary(bytes) do
    with {:ok, value, rest, _budget} <- item(bytes, @max_depth, @max_items) do
      {:ok, value, rest}
    end
  end

  # `depth` is how many more levels may open here, `budget` how many more
  # items may be read at all; each item returns the budget it left.
  defp item(_bytes, 0, _budget), do: {:error, :too_deep}
  defp item(_bytes, _depth, 0), do: {:error, :too_many_items}
  defp item(<<>>, _depth, _budget), do: {:error, :truncated}

  defp item(<<major::3, info::5, rest::binary>>, depth, budget) do
    with {:ok, argument, rest} <- argument(info, rest) do
      value(major, argument, rest, depth, budget - 1)
    end
  end

  defp argument(info, rest) when info < 24, do: {:ok, info, rest}
  defp argument(24, <<value::8, rest::binary>>), do: {:ok, value, rest}
  defp argument(25, <<value::16, rest::binary>>), do: {:ok, value, rest}
  defp argument(26, <<value::32, rest::binary>>), do: {:ok, value, rest}
  defp argument(27, <<value::64, rest::binary>>), do: {:ok, value, rest}
  defp argument(31, _rest), do: {:error, :indefinite_length}
  defp argument(info, _rest) when info in 28..30, do: {:error, :malformed_length}
  defp argument(_info, _rest), do: {:error, :truncated}

  defp value(@unsigned, number, rest, _depth, budget), do: {:ok, number, rest, budget}
  defp value(@negative, number, rest, _depth, budget), do: {:ok, -1 - number, rest, budget}

  defp value(@byte_string, size, rest, _depth, budget) do
    with {:ok, bytes, rest} <- take(rest, size), do: {:ok, {:bytes, bytes}, rest, budget}
  end

  defp value(@text_string, size, rest, _depth, budget) do
    with {:ok, text, rest} <- take(rest, size) do
      if String.valid?(text), do: {:ok, text, rest, budget}, else: {:error, :invalid_utf8}
    end
  end

  defp value(@array, count, rest, depth, budget), do: elements(rest, count, depth - 1, budget, [])
  defp value(@map, count, rest, depth, budget), do: pairs(rest, count, depth - 1, budget, %{})
  defp value(_tag_or_simple, _argument, _rest, _depth, _budget), do: {:error, :unsupported_item}

  defp elements(rest, 0, _depth, budget, items), do: {:ok, Enum.reverse(items), rest, budget}

  defp elements(rest, count, depth, budget, items) do
    with {:ok, item, rest, budget} <- item(rest, depth, budget) do
      elements(rest, count - 1, depth, budget, [item | items])
    end
  end

  defp pairs(rest, 0, _depth, budget, map), do: {:ok, map, rest, budget}

  defp pairs(rest, count, depth, budget, map) do
    with {:ok, key, rest, budget} <- item(rest, depth, budget),
         :ok <- new_key(key, map),
         {:ok, value, rest, budget} <- item(rest, depth, budget) do
      pairs(rest, count - 1, depth, budget, Map.put(map, key, value))
    end
  end

  defp new_key(key, map) when is_integer(key) or is_binary(key) do
    if is_map_key(map, key), do: {:error, :duplicate_key}, else: :ok
  end

  defp new_key(_key, _map), do: {:error, :unsupported_key}

  defp take(bytes, size) when byte_size(bytes) >= size do
    <<taken::binary-size(size), rest::binary>> = bytes
    {:ok, taken, rest}
  end

  defp take(_bytes, _size), do: {:error, :truncated}
end
