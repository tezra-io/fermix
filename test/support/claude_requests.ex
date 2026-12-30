defmodule FermixTestSupport.ClaudeRequests do
  @moduledoc """
  The rows Claude Code writes in a session's file for a request it sent, with
  its feature flags (`:on`) or without them (`:off`): the form of 2.1.358, with
  invented values.
  """

  @type flags :: :on | :off

  @doc "The request's shape and the request, sent from `from`, as `flags` had it."
  @spec rows(flags(), String.t()) :: [map()]
  def rows(flags, from \\ "repl_main_thread") when flags in [:on, :off] and is_binary(from) do
    hash = "shape-#{flags}-#{from}"
    [shape(hash, tools(flags)), request(hash, betas(flags), from)]
  end

  @spec shape(String.t(), [map()]) :: map()
  def shape(hash, tools) when is_binary(hash) and is_list(tools) do
    row("api-request-shape", %{
      shapeHash: hash,
      shape: %{system: [%{type: "text", text: "Tend the orchard."}], tools: tools}
    })
  end

  @spec request(String.t(), [String.t()], String.t()) :: map()
  def request(hash, betas, from) when is_binary(hash) and is_list(betas) and is_binary(from) do
    row("api-request", %{
      id: "request-1",
      querySource: from,
      shapeHash: hash,
      params: %{model: "small-model", betas: betas, max_tokens: 32_000}
    })
  end

  @spec tools(flags()) :: [map()]
  def tools(:on), do: [Map.put(tool("Read"), :eager_input_streaming, true), tool("mcp__crates")]

  def tools(:off) do
    owned = %{ownership_metadata: %{owner: "mcp", verified: false}}
    [tool("Read"), Map.merge(tool("mcp__crates"), owned)]
  end

  @spec betas(flags()) :: [String.t()]
  def betas(:on), do: ["oauth-2030-01-02"]
  def betas(:off), do: ["oauth-2030-01-02", "tool-provenance-2030-01-02"]

  @doc "Puts `rows` at the end of the session's file at `path`."
  @spec append!(Path.t(), [map()]) :: :ok
  def append!(path, rows) when is_binary(path) and is_list(rows),
    do: File.write!(path, Enum.map(rows, &[Jason.encode!(&1), "\n"]), [:append])

  defp tool(name), do: %{name: name, description: "Counts pears.", input_schema: %{}}

  defp row(type, fields) do
    Map.merge(%{type: type, version: "2.1.358", timestamp: "2031-05-14T09:00:00.000Z"}, fields)
  end
end
