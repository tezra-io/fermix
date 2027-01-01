defmodule FermixCore.Computers.Offers.Coding do
  @moduledoc """
  An authorized executor on this computer. Each operation rechecks the live link.

  Its `usage_v` says that this engine takes an app's word, with a request, that it draws what is
  left of a harness's plan (`Coding.Executor.Link`). That is so of this engine on every computer:
  no switch and no setting decides it.
  """
  @behaviour FermixCore.Computers.Offer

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
  defp on(detail, []), do: {:on, detail, %{usage_v: 1}}
  defp on(detail, agents), do: {:on, detail, %{usage_v: 1, agents: agents}}
end
