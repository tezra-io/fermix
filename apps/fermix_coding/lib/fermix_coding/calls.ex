defmodule FermixCoding.Calls do
  @moduledoc """
  What a call did, as the apps fold a run of calls: the `category` they
  count it under, a `summary` in the agent's own words where it gave some
  and otherwise the call's subject, and an MCP call's `server`. A path is
  named relative to the session folder, or by its name alone when it lies
  outside, so no path above the folder leaves the computer. History and
  the live view both describe a call through this module.
  """

  @max_bytes 160
  @categories ~w(run edit read search web mcp plan subagent other)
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

  @doc "Every `category` a call is counted under."
  @spec categories() :: [String.t(), ...]
  def categories, do: @categories

  @doc "A Claude Code tool call, by its tool name and input."
  @spec claude(String.t(), term(), String.t() | nil) :: %{String.t() => String.t()}
  def claude(name, input, dir) when is_binary(name) do
    input = if is_map(input), do: input, else: %{}
    {category, subject} = claude_call(name, input, dir)
    words(category, subject)
  end

  defp claude_call("Bash", input, _),
    do: {"run", limit(input["description"]) || first_line(input["command"])}

  defp claude_call(name, input, dir) when name in ~w(Read NotebookRead),
    do: {"read", named(input["file_path"] || input["notebook_path"], dir)}

  defp claude_call(name, input, dir) when name in ~w(Write Edit MultiEdit NotebookEdit),
    do: {"edit", named(input["file_path"] || input["notebook_path"], dir)}

  defp claude_call(name, input, _) when name in ~w(Grep Glob), do: {"search", input["pattern"]}
  defp claude_call("LS", input, dir), do: {"search", named(input["path"], dir)}
  defp claude_call("ToolSearch", input, _), do: {"search", input["query"]}
  defp claude_call("WebFetch", input, _), do: {"web", host(input["url"])}
  defp claude_call("WebSearch", input, _), do: {"web", input["query"]}
  defp claude_call("TodoWrite", _, _), do: {"plan", nil}
  # The plan itself is the card the owner reviews; the step only says so.
  defp claude_call("ExitPlanMode", _, _), do: {"plan", "Proposed a plan"}

  # The question itself is the card the owner answers.
  defp claude_call("AskUserQuestion", _, _), do: {"other", "Asked a question"}

  # A skill step names the skill, never the arguments it was given.
  defp claude_call("Skill", %{"skill" => name}, _)
       when is_binary(name) and byte_size(name) in 1..120,
       do: {"other", "Used the #{name} skill"}

  defp claude_call(name, input, _) when name in ~w(Task Agent),
    do: {"subagent", limit(input["description"]) || input["subagent_type"]}

  defp claude_call("mcp__" <> rest, _, _) do
    case String.split(rest, "__", parts: 2) do
      [server, tool] when server != "" and tool != "" -> {{"mcp", server}, tool}
      _ -> {"other", nil}
    end
  end

  defp claude_call(_, _, _), do: {"other", nil}

  @doc "A Codex thread item that is a call. Any other item has no words."
  @spec codex(map(), String.t() | nil) :: %{String.t() => String.t()}
  def codex(%{"type" => "commandExecution"} = item, dir) do
    {category, subject} = command(item["commandActions"], item["command"], dir)
    words(category, subject)
  end

  def codex(%{"type" => "fileChange", "changes" => changes}, dir) when is_list(changes) do
    names = for %{"path" => path} <- Enum.take(changes, 8), do: named(path, dir)
    words("edit", joined(names))
  end

  def codex(%{"type" => "mcpToolCall"} = item, _),
    do: words({"mcp", item["server"]}, item["tool"])

  def codex(%{"type" => "webSearch"} = item, _), do: words("web", item["query"])
  def codex(%{"type" => "imageView"} = item, dir), do: words("read", named(item["path"], dir))

  def codex(%{"type" => "collabAgentToolCall"} = item, _),
    do:
      words("subagent", limit(first_line(item["prompt"])) || Map.get(@helper_steps, item["tool"]))

  def codex(%{"type" => "subAgentActivity"}, _), do: words("subagent", nil)
  def codex(%{"type" => "dynamicToolCall"} = item, _), do: words("other", item["tool"])
  def codex(%{"type" => _}, _), do: words("other", nil)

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
    do: {"run", first_line(FermixCoding.Codex.shown_command(text))}

  defp command(_, _, _), do: {"run", nil}

  defp words({"mcp", server}, subject) do
    case limit(server) do
      nil -> words("mcp", subject)
      name -> Map.put(words("mcp", subject), "server", name)
    end
  end

  defp words(category, subject) when category in @categories do
    case limit(subject) do
      nil -> %{"category" => category}
      text -> %{"category" => category, "summary" => text}
    end
  end

  # A path inside the session folder is named from it; any other path by
  # its last name only. A relative path is taken as already inside unless
  # it climbs out or starts at a home (`~`). An absolute path is read with
  # its `..` resolved, as text: the file system is never asked.
  defp named(path, dir) when is_binary(path) and path != "" do
    cond do
      Path.type(path) != :absolute -> inside(path)
      is_binary(dir) -> under(Path.expand(path), Path.expand(dir))
      true -> Path.basename(path)
    end
  end

  defp named(_, _), do: nil

  defp joined(names), do: names |> Enum.reject(&is_nil/1) |> Enum.join(", ")

  defp under(path, dir) do
    if String.starts_with?(path, String.trim_trailing(dir, "/") <> "/"),
      do: Path.relative_to(path, dir),
      else: Path.basename(path)
  end

  defp inside("~" <> _ = path), do: Path.basename(path)

  defp inside(path) do
    if ".." in Path.split(path), do: Path.basename(path), else: path
  end

  defp host(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" -> host
      _ -> nil
    end
  end

  defp host(_), do: nil

  defp first_line(text) when is_binary(text),
    do: text |> String.trim() |> String.split("\n", parts: 2) |> hd()

  defp first_line(_), do: nil

  @doc "Text trimmed and cut to 160 bytes at a whole character; nil when blank or not text."
  @spec limit(term()) :: String.t() | nil
  def limit(text) when is_binary(text) do
    text = String.trim(text)

    cond do
      text == "" -> nil
      byte_size(text) <= @max_bytes -> text
      true -> cut(text)
    end
  end

  def limit(_), do: nil

  defp cut(text) do
    case :unicode.characters_to_binary(binary_part(text, 0, @max_bytes)) do
      valid when is_binary(valid) -> :binary.copy(valid)
      {_, valid, _} -> :binary.copy(valid)
    end
  end
end
