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

  @doc "Project a terminal provider error without losing earlier events decoded in the same packet."
  @spec failed(map(), atom()) :: reply()
  def failed(state, code)
      when is_map(state) and
             code in [
               :signed_out,
               :external_writer,
               :forbidden,
               :rate_limited,
               :quota,
               :context_full,
               :sandbox_unavailable,
               :model_unavailable,
               :provider_busy,
               :native_error
             ] do
    event = %{"type" => "error", "code" => Atom.to_string(code)}
    {:ok, %{state | stage: :done}, [{:event, event}]}
  end

  @spec http_error(term()) :: atom()
  def http_error(401), do: :signed_out
  def http_error(403), do: :forbidden
  def http_error(429), do: :rate_limited
  def http_error(status) when status in [502, 503, 529], do: :provider_busy
  def http_error(_status), do: :native_error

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
      Enum.map_reduce(info.choices, %{}, &choice/2)

    card = %{
      "type" => "decision",
      "kind" => kind,
      "ref" => ref,
      "choices" => options,
      "detail" => info.detail,
      "title" => info.title,
      "fields" => fields
    }

    {card, replies} = bounded(card, replies)
    {card, Map.merge(actions, %{ref: ref, replies: replies, answered: false})}
  end

  # Keep native data out of the primary if the complete request
  # cannot fit an app frame. A negative answer still selects the
  # provider's exact response, or the unsupported request ends the turn.
  defp bounded(card, replies) do
    if byte_size(Jason.encode!(card)) > 32_768 do
      choices = Enum.filter(card["choices"], &(&1["kind"] in ~w(deny cancel)))
      proof = Base.url_encode64(:crypto.hash(:sha256, Jason.encode!(card)), padding: false)

      view =
        Map.merge(card, %{
          "blocked_reason" => "action_too_large",
          "native_digest" => proof,
          "choices" => choices,
          "title" => "Action too large to display",
          "detail" => "",
          "fields" => []
        })

      {view, Map.take(replies, Enum.map(choices, & &1["id"]))}
    else
      {card, replies}
    end
  end

  defp choice({"save_rule", label, action, rule}, map) do
    {entry, replies} = choice({"save_rule", label, action}, map)
    {Map.put(entry, "rule", rule), replies}
  end

  defp choice({key, label, action}, map) do
    id = token()
    {%{"kind" => key, "label" => label, "id" => id}, Map.put(map, id, action)}
  end
end
