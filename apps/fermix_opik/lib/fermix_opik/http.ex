defmodule FermixOpik.Http do
  @moduledoc """
  The one HTTP path every trace destination's client posts through.

  `post/3` sends a Req POST that leaves the way Fermix does, and `sanitize/1`
  makes a payload safe to encode as JSON. Each client keeps only what is its
  destination's own: the endpoint, the body, the headers and how it reads the
  reply.
  """

  @doc """
  POST to `url` with the Req `options` and return Req's result.

  With `req_module:` in `opts`, calls `req_module.post(url, options)` instead,
  so a test replaces the transport and keeps everything else.
  """
  @spec post(String.t(), keyword(), keyword()) :: {:ok, map()} | {:error, term()}
  def post(url, options, opts \\ [])
      when is_binary(url) and is_list(options) and is_list(opts) do
    case Keyword.fetch(opts, :req_module) do
      {:ok, req_module} ->
        req_module.post(url, options)

      :error ->
        [method: :post, url: url]
        |> Keyword.merge(options)
        |> Req.new()
        |> route_through_fermix_egress()
        |> Req.request()
    end
  end

  @doc """
  Replace every binary that is not UTF-8, in map keys, values and lists, with
  `"[non-utf8: N bytes]"`. Structs are left as they are.

  Tool outputs (fetched pages, say) may hold such bytes, which would make the
  JSON encoding raise; replacing them keeps the Sender alive on a bad trace.
  """
  @spec sanitize(term()) :: term()
  def sanitize(map) when is_map(map) and not is_struct(map) do
    Map.new(map, fn {key, value} -> {sanitize(key), sanitize(value)} end)
  end

  def sanitize(list) when is_list(list), do: Enum.map(list, &sanitize/1)

  def sanitize(binary) when is_binary(binary) do
    if String.valid?(binary), do: binary, else: "[non-utf8: #{byte_size(binary)} bytes]"
  end

  def sanitize(other), do: other

  # Inside Fermix the exporter leaves the way Fermix does: direct, or through
  # the proxy `[fermix_core.network]` names. This app does not depend on
  # fermix_core, so the policy is reached by name, the way fermix_core reaches
  # this app. Built on its own there is no Fermix policy to ask.
  defp route_through_fermix_egress(request) do
    if Code.ensure_loaded?(FermixCore.Net.Egress),
      do: apply(FermixCore.Net.Egress, :attach, [request, :direct]),
      else: request
  end
end
