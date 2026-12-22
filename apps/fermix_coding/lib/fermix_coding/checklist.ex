defmodule FermixCoding.Checklist do
  @moduledoc """
  The agent's own checklist for a turn, from Claude Code's TodoWrite list or
  Codex's turn plan: one `checklist` item whose steps each say `pending`,
  `running` or `completed`. Each list the agent writes replaces the one before,
  so the item's id is fixed and its turn scopes it. History and the live
  view both build the item here.
  """
  alias FermixCoding.Calls

  @most 40
  @claude %{"pending" => "pending", "in_progress" => "running", "completed" => "completed"}
  @codex %{"pending" => "pending", "inProgress" => "running", "completed" => "completed"}

  @doc "A TodoWrite call's input."
  @spec claude(term()) :: {:ok, map()} | :none
  def claude(%{"todos" => todos}) when is_list(todos),
    do: {:ok, checklist(todos, "content", @claude)}

  def claude(_), do: :none

  @doc "The `plan` of a Codex `turn/plan/updated` notification."
  @spec codex(term()) :: {:ok, map()} | :none
  def codex(plan) when is_list(plan), do: {:ok, checklist(plan, "step", @codex)}
  def codex(_), do: :none

  # A step with no words, or in a state the agent's list does not define,
  # is left out rather than shown in a state it was never in.
  defp checklist(entries, key, states) do
    steps = Enum.flat_map(entries, &step(&1, key, states))
    %{"item_id" => "checklist", "steps" => Enum.take(steps, @most), "count" => length(steps)}
  end

  defp step(%{"status" => status} = entry, key, states) when is_map_key(states, status) do
    case Calls.limit(entry[key]) do
      nil -> []
      text -> [%{"text" => text, "state" => Map.fetch!(states, status)}]
    end
  end

  defp step(_, _, _), do: []
end
