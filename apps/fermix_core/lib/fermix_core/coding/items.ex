defmodule FermixCore.Coding.Items do
  @moduledoc """
  Positive projection of native items. This is used for history and live
  activity before assigning any device-visible cursor. Neither raw reasoning
  nor opaque vendor metadata can pass through as an unknown item.
  """
  alias FermixCoding.Codex
  alias FermixCore.Coding.Transcript

  @max_bytes 8_192
  @tool_items ~w(mcpToolCall dynamicToolCall collabAgentToolCall subAgentActivity webSearch imageView imageGeneration)

  @spec codex(map(), :phone | :desktop) :: [map()]
  def codex(%{"type" => "agentMessage", "text" => text}, _), do: text_item("reply", text)

  def codex(%{"type" => "userMessage", "content" => blocks}, audience) when is_list(blocks),
    do: Enum.flat_map(blocks, &block(&1, "user", audience))

  def codex(%{"type" => "reasoning", "summary" => summary}, :desktop) when is_list(summary),
    do: Enum.flat_map(summary, &text_item("summary", &1))

  def codex(%{"type" => "plan", "text" => text}, _), do: text_item("plan", text)

  def codex(%{"type" => "commandExecution"} = item, audience) do
    summary = %{kind: "command", status: status(item["status"])}

    if audience == :desktop and is_binary(item["command"]),
      do: [Map.put(summary, :command, limit(Codex.shown_command(item["command"]), 2048))],
      else: [summary]
  end

  def codex(%{"type" => "fileChange", "changes" => changes} = item, _) when is_list(changes),
    do: [%{kind: "files", count: length(changes), status: status(item["status"])}]

  def codex(%{"type" => name} = item, _) when name in @tool_items,
    do: [%{kind: "tool", name: name, status: status(item["status"])}]

  def codex(%{"type" => "contextCompaction"}, _), do: [%{kind: "compaction"}]
  def codex(_unknown, _audience), do: []

  @spec claude(map(), :phone | :desktop) :: [map()]
  def claude(%{"type" => "assistant", "isApiErrorMessage" => true}, _),
    do: [%{kind: "warning", status: "failed"}]

  def claude(%{"type" => role, "message" => %{"content" => body}} = row, audience)
      when role in ["user", "assistant"] do
    if row["isMeta"] == true or row["isSidechain"] == true or Transcript.synthetic?(row),
      do: [],
      else: content(body, role, audience)
  end

  def claude(%{"type" => "system", "subtype" => "compact_boundary"}, _),
    do: [%{kind: "compaction"}]

  def claude(_, _), do: []

  defp content(body, "assistant", audience), do: parts(body, "reply", audience)

  defp content(body, "user", audience) when is_list(body),
    do: parts(Enum.reject(body, &Transcript.interrupt?/1), "user", audience)

  defp content(body, "user", audience),
    do: if(Transcript.interrupt?(body), do: [], else: parts(body, "user", audience))

  defp parts(body, kind, audience) when is_list(body),
    do: Enum.flat_map(body, &block(&1, kind, audience))

  defp parts(body, kind, _), do: text_item(kind, body)

  defp block(%{"type" => "text", "text" => text}, kind, _), do: text_item(kind, text)

  defp block(%{"type" => "tool_use", "name" => name} = use, _, audience) when is_binary(name) do
    kind =
      case name do
        "Bash" -> "command"
        tool when tool in ["Write", "Edit", "MultiEdit", "NotebookEdit"] -> "files"
        _ -> "tool"
      end

    item = call(%{kind: kind, name: limit(name, 128), status: "observed"}, use["id"])
    if audience == :desktop, do: [Map.merge(item, facts(name, use["input"]))], else: [item]
  end

  defp block(%{"type" => "tool_result"} = block, _, _) do
    status = if block["is_error"] == true, do: "failed", else: "completed"
    [call(%{kind: "tool_result", status: status}, block["tool_use_id"])]
  end

  defp block(_, _, _), do: []

  # Calls made in one message answer in any order. A result names its call
  # as the live view's item_id does, so a client can pair the two.
  defp call(item, id) when is_binary(id) and byte_size(id) in 1..128,
    do: Map.put(item, :item_id, id)

  defp call(item, _), do: item

  # The desktop reads what a step ran or changed, as Codex's command carries.
  defp facts("Bash", %{"command" => command}) when is_binary(command),
    do: %{command: limit(command, 2048)}

  defp facts("NotebookEdit", input), do: file(input, "notebook_path")

  defp facts(name, input) when name in ["Write", "Edit", "MultiEdit"],
    do: file(input, "file_path")

  defp facts(_, _), do: %{}

  defp file(input, key) do
    case input do
      %{^key => path} when is_binary(path) -> %{files: [Path.basename(path)], count: 1}
      _ -> %{}
    end
  end

  defp status(value) when value in ~w(inProgress completed failed declined canceled), do: value
  defp status(_), do: "observed"

  defp text_item(kind, text) when is_binary(text) and byte_size(text) > 0 do
    item = %{kind: kind, text: limit(text, @max_bytes)}
    if byte_size(text) > @max_bytes, do: [Map.put(item, :truncated, true)], else: [item]
  end

  defp text_item(_, _), do: []

  defp limit(value, max) when byte_size(value) <= max, do: value

  defp limit(value, max) do
    prefix = binary_part(value, 0, max)

    case :unicode.characters_to_binary(prefix) do
      text when is_binary(text) -> :binary.copy(text)
      {:incomplete, valid, _} -> :binary.copy(valid)
      {:error, valid, _} -> :binary.copy(valid)
    end
  end
end
