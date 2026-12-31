defmodule FermixCoding.Checklist do
  @moduledoc """
  The checklist a harness keeps for a turn: one `checklist` item whose steps
  each say `pending`, `running` or `completed`. Each list it writes replaces the
  one before, so the item's id is fixed and its turn scopes it. Its driver reads
  its own form of the list, and history and the live view both build the item here.
  """
  alias FermixCoding.Calls

  @most 40

  @doc """
  The checklist of `entries`, a harness's list: `key` is what each keeps its words under,
  and `states` its own word for each state. An entry with no words, or in a state its list
  does not define, is left out rather than shown in a state it was never in.
  """
  @spec of([term()], String.t(), %{String.t() => String.t()}) :: map()
  def of(entries, key, states) when is_list(entries) and is_binary(key) and is_map(states) do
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
