defmodule FermixCoding.Claude.Calls do
  @moduledoc """
  What a call of a Claude Code tool did (`FermixCoding.Calls`), by the tool's name and
  its input.
  """
  import FermixCoding.Calls, only: [first_line: 1, limit: 1, named: 2, words: 2]

  @doc "A Claude Code tool call, by its tool name and input."
  @spec said(String.t(), term(), String.t() | nil) :: %{String.t() => String.t()}
  def said(name, input, dir) when is_binary(name) do
    input = if is_map(input), do: input, else: %{}
    {category, subject} = call(name, input, dir)
    words(category, subject)
  end

  defp call("Bash", input, _),
    do: {"run", limit(input["description"]) || first_line(input["command"])}

  defp call(name, input, dir) when name in ~w(Read NotebookRead),
    do: {"read", named(input["file_path"] || input["notebook_path"], dir)}

  defp call(name, input, dir) when name in ~w(Write Edit MultiEdit NotebookEdit),
    do: {"edit", named(input["file_path"] || input["notebook_path"], dir)}

  defp call(name, input, _) when name in ~w(Grep Glob), do: {"search", input["pattern"]}
  defp call("LS", input, dir), do: {"search", named(input["path"], dir)}
  defp call("ToolSearch", input, _), do: {"search", input["query"]}
  defp call("WebFetch", input, _), do: {"web", host(input["url"])}
  defp call("WebSearch", input, _), do: {"web", input["query"]}
  defp call("TodoWrite", _, _), do: {"plan", nil}
  # The plan itself is the card the owner reviews; the step only says so.
  defp call("ExitPlanMode", _, _), do: {"plan", "Proposed a plan"}

  # The question itself is the card the owner answers.
  defp call("AskUserQuestion", _, _), do: {"other", "Asked a question"}

  # A skill step names the skill, never the arguments it was given.
  defp call("Skill", %{"skill" => name}, _)
       when is_binary(name) and byte_size(name) in 1..120,
       do: {"other", "Used the #{name} skill"}

  defp call(name, input, _) when name in ~w(Task Agent),
    do: {"subagent", limit(input["description"]) || input["subagent_type"]}

  defp call("mcp__" <> rest, _, _) do
    case String.split(rest, "__", parts: 2) do
      [server, tool] when server != "" and tool != "" -> {{"mcp", server}, tool}
      _ -> {"other", nil}
    end
  end

  defp call(_, _, _), do: {"other", nil}

  defp host(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" -> host
      _ -> nil
    end
  end

  defp host(_), do: nil
end
