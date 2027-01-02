defmodule FermixCore.Coding.Executor.Permissions do
  @moduledoc """
  What a turn may be let do, for one checked installation. Which sets of permissions there
  are is the harness's answer (`c:FermixCore.Coding.Harness.permission_choices/1`), and so
  are the words for them. A field describes part of a choice. Only a complete, opaque choice
  ID can select it. The driver's reply is the only authority for what actually took effect.

  A harness with no such answer has no fields and no choices, and its turns are told nothing
  of permissions.
  """
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol

  @spec describe(map(), map(), String.t(), String.t(), map() | nil) :: map()
  def describe(t, host, key, source, selected)
      when is_map(t) and is_map(host) and is_binary(key) do
    %{own: own, choices: choices} = choices(t.agent, host)
    permissions = for %{sets: sets} <- choices, do: choice(t.agent, key, sets)
    picked = Enum.find(permissions, &(&1.values == selected))

    fields =
      for field <- fields(t.agent),
          here?(field, own, permissions),
          do: field(field, permissions, own, selected, t[:effective])

    %{
      permissions: permissions,
      permission_fields: fields,
      host: own,
      selected: selected,
      selected_permission_id: picked && picked.id,
      source: source,
      effective: t[:effective]
    }
  end

  # A part that only some versions have is none of this program's where neither its settings nor
  # any choice here know of it. Any other is there with no choice, which its owner then has to
  # make (`Options`).
  defp here?(%{id: id, without: _usual}, own, permissions),
    do: is_map_key(own, id) or Enum.any?(permissions, &is_map_key(&1.values, id))

  defp here?(_field, _own, _permissions), do: true

  @doc """
  The set `set`, which was kept from an earlier choice, as the choices here have it. One that
  was made before they had some part says nothing of that part, and is the first of them that
  has all it says. One made when they had a part they now lack is found without it, where it was
  set to what such a program does in every turn. Where none has, it is as it was kept, and its
  owner has to choose.
  """
  @spec kept(String.t(), map(), Harness.permissions() | nil) :: Harness.permissions() | nil
  def kept(agent, host, nil) when is_binary(agent) and is_map(host), do: nil

  def kept(agent, host, set) when is_binary(agent) and is_map(host) and is_map(set) do
    choices = choices(agent, host).choices
    here = here(agent, choices, set)
    found = Enum.find(choices, &has?(&1.sets, here))
    if found, do: found.sets, else: set
  end

  # `set` in the parts that the choices here have, as far as the rest says nothing else.
  defp here(agent, choices, set) do
    gone =
      for %{id: id, without: usual} <- fields(agent),
          set[id] == usual and not Enum.any?(choices, &is_map_key(&1.sets, id)),
          do: id

    Map.drop(set, gone)
  end

  defp has?(sets, set), do: sets != %{} and Map.take(sets, Map.keys(set)) == set

  @doc """
  The choice here that is what another app runs a session with
  (`ObservedPolicy`), nil where none is or it is not known. One that would bring
  what that app is not known to have it with, such as the network, is another
  choice.
  """
  @spec offered(String.t(), map(), map() | nil) :: map() | nil
  def offered(agent, host, nil) when is_binary(agent) and is_map(host), do: nil

  def offered(agent, host, ran) when is_binary(agent) and is_map(host) and is_map(ran) do
    choices = choices(agent, host).choices
    set = chosen(agent, here(agent, choices, ran))
    known? = &(&1 == Map.take(ran, Map.keys(&1)))
    found = set && Enum.find(choices, &(has?(&1.sets, set) and known?.(&1.brings)))
    found && found.sets
  end

  @doc """
  What another app runs a session with (`ObservedPolicy`), in the words the
  choices here have, and in the agent's own where they have none. Values that
  are not known, nil, have a label that says so and no fields.
  """
  @spec observed(String.t(), Harness.permissions() | nil) :: map()
  def observed(agent, nil) when is_binary(agent), do: %{label: "Not known", fields: []}

  def observed(agent, values) when is_binary(agent) and is_map(values) do
    fields =
      for field <- fields(agent), value = shown(values[field.id], field.words) do
        %{id: field.id, label: field.label, value: value}
      end

    %{label: label(agent, values), fields: fields}
  end

  defp shown(nil, _words), do: nil
  defp shown(true, _words), do: "On"
  defp shown(false, _words), do: "Off"
  defp shown(word, words), do: Map.get(words, word, word)

  @doc "Of what a session of `agent` ran with, the part a choice sets, nil for none."
  @spec chosen(String.t(), map() | nil) :: map() | nil
  def chosen(agent, ran) when is_binary(agent) and (is_map(ran) or is_nil(ran)) do
    set =
      Map.take(ran || %{}, for(%{set_by: by, id: id} <- fields(agent), by != :settings, do: id))

    if map_size(set) > 0, do: set
  end

  # What a harness that offers no choice has instead of each answer: nothing, which is
  # drawn, sent and kept as any other.
  defp fields(agent), do: asked(agent, [], & &1.permission_fields())

  defp choices(agent, host),
    do: asked(agent, %{own: %{}, choices: []}, & &1.permission_choices(host))

  defp asked(agent, none, ask) do
    if Harnesses.can?(agent, :permission_choices),
      do: agent |> Harnesses.fetch!() |> ask.(),
      else: none
  end

  defp field(%{id: id, words: words} = field, permissions, own, selected, effective) do
    choices =
      permissions
      |> Enum.filter(&Map.has_key?(&1.values, id))
      |> Enum.group_by(& &1.values[id], & &1.id)
      |> Enum.sort()
      |> Enum.map(fn {value, ids} ->
        %{value: value, label: Map.fetch!(words, value), permission_ids: ids}
      end)

    reason = reason(field.set_by, choices)

    %{
      id: id,
      label: field.label,
      choices: choices,
      applicability: "next_turn",
      editable: is_nil(reason),
      reason: reason,
      requested: selected[id],
      reported: own[id],
      effective: effective[id]
    }
  end

  defp reason(:settings, _), do: "reported_by_provider"
  defp reason(_, []), do: "not_available"
  defp reason(:policy, [_]), do: "managed_policy"
  defp reason(_, [_]), do: "single_choice"
  defp reason(_, _), do: nil

  defp choice(agent, key, values) do
    id = Protocol.digest(%{key: key, permission: values})

    %{
      id: id,
      values: values,
      label: label(agent, values),
      source: if(values == %{}, do: "host", else: "native")
    }
  end

  defp label(_agent, set) when set == %{}, do: "Use host settings"
  defp label(agent, set), do: Harnesses.fetch!(agent).permission_label(set)

  @doc "Whether a turn of `agent` on `model`, nil for its own, may run with `set`."
  @spec eligible?(String.t(), map(), map(), String.t() | nil) :: boolean()
  def eligible?(agent, host, set, model) when is_binary(agent) and is_map(host) and is_map(set),
    do: asked(agent, true, & &1.permits?(host, set, model))

  @doc """
  The sets with which a turn of `agent` on `model`, nil for its own, can work where nobody is
  there to answer, the best first (`c:FermixCore.Coding.Harness.unattended/2`). Such a turn may
  run with each of them: `eligible?/4` is for what the owner chooses, and is not asked. Nil is a
  harness that cannot be started so.
  """
  @spec unattended(String.t(), map(), String.t() | nil) :: [Harness.permissions()] | nil
  def unattended(agent, host, model)
      when is_binary(agent) and is_map(host) and (is_binary(model) or is_nil(model)) do
    if Harnesses.can?(agent, :unattended),
      do: Harnesses.fetch!(agent).unattended(host, model)
  end
end
