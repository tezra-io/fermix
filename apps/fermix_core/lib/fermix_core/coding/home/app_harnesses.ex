defmodule FermixCore.Coding.Home.AppHarnesses do
  @moduledoc """
  The harnesses an app is told of. One that says it can start a session of any (`agents_v` in
  its hello, `every_harness` among its scope's options) is told of each one a computer has,
  by the name to show. Any other knows the first two by name (`Harnesses.first/0`) and can
  send no other's, so it is told of those alone. It is told so wherever a list of harnesses
  is, and nowhere else: a session, an alert or a recap of another one is shown to every app.
  """
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Harness.Config

  @doc "A computer the hello names, with the harnesses the app of `scope` is told of there."
  @spec target(map(), map()) :: map()
  def target(%{agents: agents} = target, scope) when is_map(scope) do
    agents =
      for %{vendor: name} = agent <- agents,
          told?(scope, name),
          do: Map.put(agent, :label, Harnesses.label(name))

    %{target | agents: agents}
  end

  @doc "An answer in its wire shape, which says the list again once the computer has looked."
  @spec answer(map(), map()) :: map()
  def answer(%{"agents" => agents} = view, scope) when is_list(agents) and is_map(scope),
    do: %{view | "agents" => Enum.filter(agents, &told?(scope, &1["vendor"]))}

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

  defp told?(%{opts: opts}, name),
    do: Keyword.get(opts, :every_harness, false) or name in Harnesses.first()
end
