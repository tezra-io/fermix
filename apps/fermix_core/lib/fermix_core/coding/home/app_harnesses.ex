defmodule FermixCore.Coding.Home.AppHarnesses do
  @moduledoc """
  The harnesses an app is told of. One that says it can start a session of any (`agents_v` in
  its hello, `every_harness` among its scope's options) is told of each one a computer has,
  by the name to show. Any other knows the first two by name (`Harnesses.first/0`) and can
  send no other's, so it is told of those alone. It is told so wherever a list of harnesses
  is, and nowhere else: a session, an alert or a recap of another one is shown to every app.

  What a harness takes none of goes with it, asked of its module here as its name to show is,
  whichever computer it is on. A linked computer sends no word of it, so an older home is sent
  none that it does not know. So does how it is asked to shorten a session, for an app that
  draws that (`AppWords`). Whether one session can be asked now is its row's to say, and no row of
  a computer from before it does. No row says anything of the commands it lists, of whether a
  session can work in more folders than its own or of whether it can go back to an earlier
  message, so those are told only of a computer that takes the question too. So is whether a
  session can be given a goal, which a new one is asked for with no row at all.
  """
  alias FermixCore.Coding.AppWords
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.Config

  # The words for what only some harnesses take, each with the callback of one that does.
  @takes [attachments: :image_limits, rename: :rename]

  @doc "A computer the hello names, with the harnesses the app of `scope` is told of there."
  @spec target(map(), map()) :: map()
  def target(%{agents: agents} = target, scope) when is_map(scope) do
    agents =
      for %{vendor: name} = agent <- agents,
          told?(scope, name),
          do: agent |> Map.put(:label, Harnesses.label(name)) |> Map.merge(takes(scope, name))

    %{target | agents: agents}
  end

  @doc """
  An answer in its wire shape, which says the list again once the computer has looked, or the
  one harness it was asked to look at.
  """
  @spec answer(map(), map()) :: map()
  def answer(%{"agents" => agents} = view, scope) when is_list(agents) and is_map(scope) do
    told = Enum.filter(agents, &told?(scope, &1["vendor"]))
    %{view | "agents" => Enum.map(told, &looked_at(&1, scope))}
  end

  def answer(%{"vendor" => _} = agent, scope) when is_map(scope), do: looked_at(agent, scope)

  def answer(view, scope) when is_map(view) and is_map(scope), do: view

  @doc """
  The harness the owner chose for every new session, nil where none is chosen or the app of
  `scope` is not told of it: it could not start one, and chooses as if none were set.
  """
  @spec default(map()) :: String.t() | nil
  def default(%{opts: opts} = scope) do
    name = Keyword.get_lazy(opts, :default_agent, &Config.default_vendor/0)
    if is_binary(name) and told?(scope, name), do: name
  end

  # A linked computer's answer can name a harness that this home does not know.
  defp looked_at(agent, scope) do
    name = agent["vendor"]

    if Harnesses.member?(name),
      do: Map.merge(agent, Protocol.wire(takes(scope, name))),
      else: agent
  end

  defp takes(scope, name) do
    compact = AppWords.draws?(scope, :compact) and Harnesses.compact(name)
    commands = AppWords.takes?(scope, :commands) and Harnesses.can?(name, :command)
    folders = AppWords.takes?(scope, :folders) and Harnesses.extra_folders(name)
    rewind = AppWords.takes?(scope, :rewind) and Harnesses.rewind(name)
    goal = AppWords.takes?(scope, :goal) and Harnesses.can?(name, :goal)
    some = [compact: compact, commands: commands, folders: folders, rewind: rewind, goal: goal]
    for {word, said} <- some, said, into: takes_none(name), do: {word, said}
  end

  # Each word is only ever false: what a harness takes is left out, as before there were any.
  defp takes_none(name) do
    for {word, callback} <- @takes,
        not Harnesses.can?(name, callback),
        into: %{},
        do: {word, false}
  end

  defp told?(%{opts: opts}, name),
    do: Keyword.get(opts, :every_harness, false) or name in Harnesses.first()
end
