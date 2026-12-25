defmodule FermixCore.Coding.Home.Note do
  @moduledoc """
  What the model is told of the owner's coding projects on every turn that may
  ask how one stands (M125): their names, and the tool that reads them.
  `Agents.TurnRunner` appends it beside the lists' and trips' lines
  (`Checklists.Note`, `Trips.Note`), and `Realtime.SessionServer` a call's
  instructions. A project is called what its folder is, so without its name
  here the owner's question about one reads like a question about anything.

  Nil on any turn but the owner's private turn or voice call
  (`Kept.Access.private_owner_turn?/1`), with Code off and while there is no
  project. The names are JSON-quoted and by the letter, not by when each was
  worked in, so work in a project never moves the line and the prompt cache is
  left alone. Of many projects the `@most` last worked in are named. A read
  that fails is logged and the turn goes on without the line.

  Context seam: `:memory_repo` (nil when the turn has none, which notes
  nothing).
  """
  require Logger

  alias FermixCore.Checklists.Render
  alias FermixCore.Coding.Home.Status
  alias FermixCore.Harness.Config
  alias FermixCore.Kept.Access
  alias FermixCore.Memory.Repo

  @most 30

  @doc "The one line naming the owner's coding projects, or nil."
  @spec index(map()) :: String.t() | nil
  def index(context) when is_map(context) do
    if Access.private_owner_turn?(context) and Config.enabled?(),
      do: context |> Map.get(:memory_repo, Repo) |> names() |> line()
  end

  defp names(nil), do: {:ok, []}

  defp names(repo) do
    with {:ok, who} <- Status.who(repo: repo), do: Status.names(who, repo: repo)
  end

  defp line({:ok, []}), do: nil

  defp line({:ok, names}) do
    {told, rest} = Enum.split(names, @most)

    quoted =
      told |> Enum.sort_by(&{String.downcase(&1), &1}) |> Enum.map_join(", ", &Render.quoted/1)

    "The owner's coding projects, read with coding_brief: #{quoted}#{more(length(rest))}."
  end

  defp line({:error, :disabled}), do: nil

  defp line({:error, reason}) do
    Logger.warning("coding: the owner's project names could not be read: #{inspect(reason)}")
    nil
  end

  defp more(0), do: ""
  defp more(count), do: " and #{count} more"
end
