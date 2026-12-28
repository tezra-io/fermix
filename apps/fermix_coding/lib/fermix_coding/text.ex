defmodule FermixCoding.Text do
  @moduledoc "Text cut to a bound."

  @doc "`text`, at most `max` bytes of it, cut at a whole character."
  @spec cut(String.t(), pos_integer()) :: String.t()
  def cut(text, max) when is_binary(text) and byte_size(text) <= max, do: text

  def cut(text, max) when is_binary(text) and is_integer(max) and max > 0 do
    case :unicode.characters_to_binary(binary_part(text, 0, max)) do
      whole when is_binary(whole) -> :binary.copy(whole)
      {_, whole, _} -> :binary.copy(whole)
    end
  end
end
