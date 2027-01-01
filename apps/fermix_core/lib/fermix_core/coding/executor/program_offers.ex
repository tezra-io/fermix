defmodule FermixCore.Coding.Executor.ProgramOffers do
  @moduledoc """
  What can be chosen for a turn of a harness whose program says so only as it opens a session.
  Its driver passes the offer on each time it opens one (`FermixCoding.Wire.offer/1`), and the
  newest is kept for the account the program is signed in to (`Coding.Store.ProgramOffers`).
  That is the harness's answer to what can be chosen (`c:FermixCore.Coding.Harness.facts/3`),
  so no program is started and no session opened to ask for it.

  Until the first message on a computer, and after the account changed, nothing is kept. There
  is then nothing to choose, and a turn runs as the program's own settings have it.
  """
  alias FermixCoding.Wire
  alias FermixCore.Coding.Executor.AgentFacts
  alias FermixCore.Coding.Harness
  alias FermixCore.Harness.MachineStore

  @doc """
  Keep what the program of `agent` offers by this event, which binds a session of `account`'s.
  Where it is something else than before, the owner's connections hear so. A driver that says
  nothing of it leaves what is kept, and with no account known there is nobody it was made to.
  """
  @spec keep(map(), String.t(), String.t() | nil, map()) :: :ok | {:error, term()}
  def keep(s, agent, account, event) when is_map(s) and is_binary(agent) and is_map(event) do
    case Wire.offer(event) do
      {:ok, offer} when is_list(offer) and is_binary(account) ->
        keeping(s, agent, {:offered, agent, account, offer})

      {:ok, _nothing_to_keep} ->
        :ok

      :error ->
        {:error, :invalid_offer}
    end
  end

  @doc "Keep none of `agent`: its program refused what was chosen from the one that is kept."
  @spec drop(map(), String.t()) :: :ok | {:error, term()}
  def drop(s, agent) when is_map(s) and is_binary(agent),
    do: keeping(s, agent, {:drop_offer, agent})

  # The menus an app shows were made of what was kept before.
  defp keeping(s, agent, op) do
    case MachineStore.operation({:catalog, op}, server: s.store) do
      {:ok, :changed} -> AgentFacts.outdated({s.home, s.owner, agent}, s.opts)
      {:ok, :same} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The facts that an offer is, nil for none: a row for each model, which takes each level of
  thinking there is, and the model that stands where none is chosen. What the program's settings
  say (`config`) is the mode that stands so, and `modes` are those there are, by the program's own
  words, for a harness whose permissions are its mode.
  """
  @spec facts(Harness.offer() | nil) :: Harness.facts()
  def facts(nil), do: facts([])

  def facts(offer) when is_list(offer) do
    [levels, modes] =
      for kind <- ~w(thought_level mode),
          do: for(%{"value" => value} <- offered(offer, kind), do: value)

    now = standing(offer, "model")
    mode = standing(offer, "mode")

    models =
      for %{"value" => model, "name" => name} <- offered(offer, "model") do
        %{model: model, label: name, efforts: levels, default: model == now, overflow: false}
      end

    config = if mode, do: %{"mode" => mode}, else: %{}
    %{models: models, default_model: now, config: config, modes: modes}
  end

  defp standing(offer, kind),
    do: Enum.find_value(offer, &if(&1["kind"] == kind, do: &1["value"]))

  defp offered(offer, kind),
    do: Enum.find_value(offer, [], &if(&1["kind"] == kind, do: &1["choices"]))

  @doc """
  The model and the level of thinking that a plan made of these facts names. Where they have no
  model none could be chosen: what is `selected` is then what the session last ran on, and a
  program that no longer has it would refuse each turn.
  """
  @spec chosen(Harness.selected(), Harness.facts()) :: map()
  def chosen(_selected, %{models: []}), do: %{model: nil, effort: nil}
  def chosen(selected, %{models: [_ | _]}), do: Map.take(selected, [:model, :effort])
end
