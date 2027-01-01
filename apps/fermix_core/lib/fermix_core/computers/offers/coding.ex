defmodule FermixCore.Computers.Offers.Coding do
  @moduledoc """
  An authorized executor on this computer. Each operation rechecks the live link.

  It says which words of an app's this engine takes with a request (`Coding.AppWords`), such as
  `usage_v`. They are the same on every computer: no switch and no setting decides them.
  """
  @behaviour FermixCore.Computers.Offer

  alias FermixCore.Coding.AppWords
  alias FermixCore.Computers.Offers

  @impl true
  def id, do: :coding
  @impl true
  def label, do: "coding harnesses"
  @impl true
  def systems, do: [:macos, :linux]

  @impl true
  def state(switches, %{os: os} = facts) when is_list(switches) do
    with true <- os in systems(),
         {:on, detail} <- Offers.switched(switches, id(), facts, Map.get(facts, :coding)) do
      on(detail, Map.get(facts, :coding_agents, []))
    else
      false -> {:unavailable, Offers.no_system_sentence()}
      {:off, _} = off -> off
    end
  end

  defp on(nil, _agents), do: {:unavailable, "Code is unavailable on this computer."}
  defp on(detail, []), do: {:on, detail, words()}
  defp on(detail, agents), do: {:on, detail, Map.put(words(), :agents, agents)}

  defp words, do: Map.new(AppWords.all(), &{&1, 1})
end
