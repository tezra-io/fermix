defmodule FermixCoding.Codex.Calls do
  @moduledoc "What a Codex thread item that is a call did (`FermixCoding.Calls`)."
  import FermixCoding.Calls, only: [first_line: 1, limit: 1, named: 2, words: 2]
  alias FermixCoding.Codex

  # What a Codex step on its helpers did, where it carries no prompt.
  @helper_steps %{
    "spawnAgent" => "Started a helper",
    "sendInput" => "Messaged a helper",
    "sendMessage" => "Messaged a helper",
    "followupTask" => "Messaged a helper",
    "resumeAgent" => "Resumed a helper",
    "interruptAgent" => "Interrupted a helper",
    "closeAgent" => "Closed a helper",
    "listAgents" => "Listed helpers",
    "wait" => "Waited for helpers"
  }

  @doc """
  A Codex thread item that is a call. Any other item has no words. A command
  that only reads files says how many (`count`).
  """
  @spec said(map(), String.t() | nil) :: %{String.t() => String.t() | pos_integer()}
  def said(%{"type" => "commandExecution"} = item, dir) do
    {category, subject} = command(item["commandActions"], item["command"], dir)
    category |> words(subject) |> counted(category, item["commandActions"])
  end

  def said(%{"type" => "fileChange", "changes" => changes}, dir) when is_list(changes) do
    names = for %{"path" => path} <- Enum.take(changes, 8), do: named(path, dir)
    words("edit", joined(names))
  end

  def said(%{"type" => "mcpToolCall"} = item, _),
    do: words({"mcp", item["server"]}, item["tool"])

  def said(%{"type" => "webSearch"} = item, _), do: words("web", item["query"])
  def said(%{"type" => "imageView"} = item, dir), do: words("read", named(item["path"], dir))

  def said(%{"type" => "collabAgentToolCall"} = item, _),
    do:
      words("subagent", limit(first_line(item["prompt"])) || Map.get(@helper_steps, item["tool"]))

  def said(%{"type" => "subAgentActivity"}, _), do: words("subagent", nil)
  def said(%{"type" => "dynamicToolCall"} = item, _), do: words("other", item["tool"])
  def said(%{"type" => _}, _), do: words("other", nil)

  # Codex parses each command it runs. A command that only reads files, or
  # only lists or searches them, counts as such; anything else ran.
  defp command([_ | _] = actions, text, dir) do
    cond do
      Enum.all?(actions, &match?(%{"type" => "read"}, &1)) ->
        {"read", actions |> Enum.map(&named(&1["path"], dir)) |> joined()}

      Enum.all?(actions, &match?(%{"type" => kind} when kind in ~w(search listFiles), &1)) ->
        [first | _] = actions
        {"search", first["query"] || named(first["path"], dir)}

      true ->
        command([], text, dir)
    end
  end

  defp command(_, text, _) when is_binary(text),
    do: {"run", first_line(Codex.shown_command(text))}

  defp command(_, _, _), do: {"run", nil}

  defp counted(step, "read", actions) do
    case for %{"path" => path} when is_binary(path) <- actions, uniq: true, do: path do
      [] -> step
      paths -> Map.put(step, "count", length(paths))
    end
  end

  defp counted(step, _category, _actions), do: step

  defp joined(names), do: names |> Enum.reject(&is_nil/1) |> Enum.join(", ")
end
