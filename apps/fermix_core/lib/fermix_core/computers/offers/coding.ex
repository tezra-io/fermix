defmodule FermixCore.Computers.Offers.Coding do
  @moduledoc "An authorized executor on this computer. Each operation rechecks the live link."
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
      if is_binary(detail),
        do: {:on, detail},
        else: {:unavailable, "Code is unavailable on this computer."}
    else
      false -> {:unavailable, Offers.no_system_sentence()}
      {:off, _} = off -> off
    end
  end
end
