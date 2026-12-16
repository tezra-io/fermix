defmodule FermixCoding.Driver do
  @moduledoc """
  Typed duplex driver inside the execution VM. A driver can send a native
  JSON message to its own child or publish a normalized event. No executable,
  path or provider method comes from the control stream.
  """
  @type action :: {:write, map()} | {:event, map()}
  @type reply :: {:ok, map(), [action()]} | {:error, atom()}
  @callback new(map()) :: map()
  @callback native(map(), map()) :: reply()
  @callback control(map(), map()) :: reply()

  @spec token() :: String.t()
  def token, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  @spec uuid() :: String.t()
  def uuid do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)

    <<one::binary-size(8), two::binary-size(4), three::binary-size(4), four::binary-size(4),
      five::binary>> =
      Base.encode16(<<a::48, 4::4, b::12, 2::2, c::62>>, case: :lower)

    Enum.join([one, two, three, four, five], "-")
  end

  @spec item(String.t(), map()) :: action()
  def item(kind, fields) when is_binary(kind) and is_map(fields),
    do: {:event, Map.merge(fields, %{"type" => "item", "kind" => kind})}

  @spec text(term(), pos_integer()) :: String.t()
  def text(value, limit) when is_integer(limit) and limit > 0 do
    if is_binary(value), do: String.slice(value, 0, limit), else: ""
  end

  @spec question(String.t(), map(), map(), list()) :: {map(), map()}
  def question(kind, info, actions, fields)
      when is_binary(kind) and is_map(actions) and is_list(fields) do
    ref = token()

    {options, replies} =
      Enum.map_reduce(info.choices, %{}, fn {key, label, action}, map ->
        id = token()
        {%{"kind" => key, "label" => label, "id" => id}, Map.put(map, id, action)}
      end)

    card = %{
      "type" => "decision",
      "kind" => kind,
      "ref" => ref,
      "choices" => options,
      "detail" => info.detail,
      "title" => info.title,
      "fields" => fields
    }

    {card, Map.merge(actions, %{ref: ref, replies: replies, answered: false})}
  end
end
