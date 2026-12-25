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
  project. The names are by the letter, not by when each was worked in, so work
  in a project leaves the line and the prompt cache alone. Of more than `@most`
  projects those last worked in are named, and there work in one that was not
  among them does move the line, which costs one read of the conversation
  outside the cache. A read that fails is logged and the turn goes on without
  the line.

  The names count as the owner's own, since a project is there only once they
  approved its folder. Each is JSON-quoted and stays on one line, and one longer
  than a project's name may be is counted, not named.

  Context seam: `:memory_repo` (nil when the turn has none, which notes
  nothing).
  """
  require Logger

  alias FermixCore.Coding.Home.Status
  alias FermixCore.Harness.Config
  alias FermixCore.Kept.Access
  alias FermixCore.Memory.Repo

  @most 30
  # What `Coding.Protocol` holds a name the owner types to. A folder's can be longer.
  @longest 80

  @doc "The one line naming the owner's coding projects, or nil."
  @spec index(map()) :: String.t() | nil
  def index(context) when is_map(context) do
    if Access.private_owner_turn?(context) and Config.enabled?(),
      do: context |> Map.get(:memory_repo, Repo) |> names() |> line()
  end

  defp names(nil), do: {:ok, []}

  defp names(repo), do: Status.names(repo: repo)

  defp line({:ok, []}), do: nil

  defp line({:ok, names}) do
    told = names |> Enum.filter(&(String.length(&1) <= @longest)) |> Enum.take(@most)
    "The owner's coding projects, read with coding_brief: #{told(told, length(names))}."
  end

  defp line({:error, :disabled}), do: nil

  defp line({:error, reason}) do
    Logger.warning("coding: the owner's project names could not be read: #{inspect(reason)}")
    nil
  end

  defp told([], count), do: "#{count} with long names"

  defp told(names, count) do
    quoted = names |> Enum.sort_by(&{String.downcase(&1), &1}) |> Enum.map_join(", ", &quoted/1)
    quoted <> more(count - length(names))
  end

  # As JavaScript takes it: JSON leaves two of Unicode's line breaks as they are.
  defp quoted(name), do: Jason.encode!(name, escape: :javascript_safe)

  defp more(0), do: ""
  defp more(count), do: " and #{count} more"
end
