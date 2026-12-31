defmodule FermixCoding.Acp.Cards do
  @moduledoc """
  The words of the card that asks for a call of an ACP program. It shows all the program
  said of the call, those lines of a file too that Code never shows elsewhere, since a yes
  to the card is a yes to all of that.
  """
  alias FermixCoding.Acp.Items
  alias FermixCoding.Change
  alias FermixCoding.Driver

  @kinds %{"execute" => "command", "edit" => "edit", "delete" => "edit", "move" => "edit"}
  @verbs %{"edit" => "Edit", "delete" => "Delete", "move" => "Move"}

  @typedoc "The session's folder, and the owner's home, which a path is written from as `~`."
  @type place :: %{:cwd => String.t(), :home => String.t() | nil, optional(atom()) => term()}

  @doc "Which kind of card asks for a call: the protocol sorts calls by kind too."
  @spec kind(map()) :: String.t()
  def kind(%{"type" => "call"} = call), do: Map.get(@kinds, call["kind"], "tool")

  @doc "The card's title and detail. The detail is empty where the program said nothing."
  @spec call(map(), place()) :: %{title: String.t(), detail: String.t()}
  def call(%{"type" => "call"} = call, %{cwd: _, home: _} = place) do
    diffs = Items.diffs(call)
    others = Items.paths(call) -- Enum.map(diffs, & &1.path)
    files = Enum.map_join(others, "\n", &shown(&1, place))
    words = said(call["title"], Items.printed(call), given(call, diffs), diffs)
    blocks = Enum.map(diffs, &changed(&1, call["kind"], place))
    %{title: title(kind(call), call, diffs), detail: joined(blocks ++ [files | words], "\n\n")}
  end

  # The title of an edit whose lines are shown says little, so it stands with the rest.
  defp said(title, printed, given, []), do: [title, printed, given]
  defp said(title, printed, given, _diffs), do: [joined([title, printed, given], "\n")]

  defp title("command", _call, _diffs), do: "Run a command"
  defp title("edit", _call, [_, _ | _] = diffs), do: "Change #{length(diffs)} files"

  defp title("edit", call, _diffs) do
    case Items.paths(call) do
      [path] -> "#{@verbs[call["kind"]]} #{Path.basename(path)}"
      _none_or_several -> "Change files"
    end
  end

  defp title("tool", %{"name" => name}, _diffs), do: "Use #{name}"
  defp title("tool", _call, _diffs), do: "Use a tool"

  defp changed(%{path: path, old: old, new: new}, kind, place) do
    {verb, hunks} =
      cond do
        kind == "delete" -> {"Delete", Change.removed(old || "")}
        is_nil(old) -> {"Create", Change.added(new)}
        true -> {Map.get(@verbs, kind, "Edit"), Change.between(old, new)}
      end

    joined(["#{verb} #{shown(path, place)}", String.trim_trailing(Change.written(hunks))], "\n")
  end

  defp shown(path, place), do: Driver.shown_path(path, place.cwd, place.home)

  # What the call was given, without what the card already says in a place of its own.
  defp given(call, diffs) do
    said = [call["title"] | Items.paths(call)] ++ Enum.flat_map(diffs, &[&1.old, &1.new])
    left = for {key, value} <- inputs(call["input"]), value not in said, do: {key, value}
    Enum.map_join(left, "\n", fn {key, value} -> "#{key}: #{written(value)}" end)
  end

  defp inputs(input) when is_map(input), do: Enum.sort(input)
  defp inputs(nil), do: []
  defp inputs(input), do: [{"Input", input}]

  defp written(value) when is_binary(value), do: value
  defp written(value), do: Jason.encode!(value)

  defp joined(parts, between),
    do: parts |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(between)
end
