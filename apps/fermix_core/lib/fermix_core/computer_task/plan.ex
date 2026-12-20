defmodule FermixCore.ComputerTask.Plan do
  @moduledoc """
  A plan for one window-control request (M119 section 05): one to four
  ordered goals, each an offered choice's id and the state to set it to, and
  the one validator every plan meets whole before the first write, whoever
  made it. The matcher's plans meet it, so a planner model's will later meet
  a check that is already proven. The executor calls it again at its own
  entry: a `%Plan{}` is not proof that it was checked.

  The validator refuses, in this order, the first fault it finds:

  - `:empty_plan`: no goal;
  - `:too_many_goals`: more than four;
  - `:unoffered_choice`: an id this request did not offer;
  - `:incompatible_state`: a state the control's operation does not have;
  - `:duplicate_goal`: the same goal twice;
  - `:contradictory_goals`: two states for one control;
  - `:unprovable_path`: goals that cannot be checked together, with one of
    four details. A control inside a section needs that section open to be
    seen, so a plan may not close the section while setting the control
    (`:closes_section`), may not set the control before the goal that opens
    its section (`:child_first`), and may not set a control only expected
    inside a closed section without opening it (`:section_closed`). A control
    only expected with no section to open it by is never provable
    (`:no_section`).

  A rejection is `{:error, rejection, detail, about}`, as the matcher's stop
  is: `detail` is `nil` but for `:unprovable_path`, and `about` names the
  control and its section for that one (`ComputerTask.Choice.subject/1`).
  """

  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Operation

  @max_goals 4

  @enforce_keys [:goals]
  defstruct [:goals]

  @type goal :: %{id: Choice.id(), state: Operation.state()}
  @type t :: %__MODULE__{goals: [goal()]}

  @type rejection ::
          :empty_plan
          | :too_many_goals
          | :unoffered_choice
          | :incompatible_state
          | :duplicate_goal
          | :contradictory_goals
          | :unprovable_path

  @type detail :: :closes_section | :child_first | :section_closed | :no_section

  @type error :: {:error, rejection(), detail() | nil, [Choice.subject()]}

  @details %{unprovable_path: [:closes_section, :child_first, :section_closed, :no_section]}

  @doc "The most goals one plan may hold."
  @spec max_goals() :: pos_integer()
  def max_goals, do: @max_goals

  @doc "Every rejection `validate/2` may answer, in the order it checks."
  @spec rejections() :: [rejection()]
  def rejections,
    do: ~w(empty_plan too_many_goals unoffered_choice incompatible_state duplicate_goal
           contradictory_goals unprovable_path)a

  @doc "The details the rejection that has them may carry; every other carries `nil`."
  @spec details() :: %{rejection() => [detail()]}
  def details, do: @details

  @doc """
  Checks the whole plan against the choices offered for its request. A goal
  that is not a map holding `:id` and `:state` raises: nothing builds one.
  """
  @spec validate(t(), [Choice.t()]) :: :ok | error()
  def validate(%__MODULE__{goals: goals}, choices) when is_list(goals) and is_list(choices) do
    offered = Choice.by_id(choices)

    cond do
      goals == [] -> reject(:empty_plan)
      length(goals) > @max_goals -> reject(:too_many_goals)
      not Enum.all?(goals, &Map.has_key?(offered, &1.id)) -> reject(:unoffered_choice)
      not Enum.all?(goals, &(&1.state in offered[&1.id].states)) -> reject(:incompatible_state)
      true -> repeats_then_paths(goals, offered)
    end
  end

  defp reject(rejection, detail \\ nil, about \\ []), do: {:error, rejection, detail, about}

  defp repeats_then_paths(goals, offered) do
    repeated = goals |> Enum.group_by(& &1.id) |> Map.values() |> Enum.filter(&(length(&1) > 1))

    cond do
      Enum.any?(repeated, &(length(Enum.uniq(&1)) < length(&1))) -> reject(:duplicate_goal)
      repeated != [] -> reject(:contradictory_goals)
      true -> goals |> Enum.with_index() |> Enum.find_value(:ok, &path_fault(&1, goals, offered))
    end
  end

  # A goal on a control inside a section holds only when the section stays
  # open through the final check, and is opened first when it is closed now.
  defp path_fault({goal, index}, goals, offered) do
    case offered[goal.id] do
      %Choice{parent: nil, evidence: :present} ->
        nil

      %Choice{parent: nil} = orphan ->
        reject(:unprovable_path, :no_section, [Choice.subject(orphan)])

      %Choice{parent: parent} = choice ->
        section_fault(choice, Map.fetch!(offered, parent), index, goals)
    end
  end

  defp section_fault(choice, section, index, goals) do
    about = [Choice.subject(choice), Choice.subject(section)]

    case Enum.find_index(goals, &(&1.id == section.id)) do
      nil -> unopened(choice.evidence, about)
      at -> opened_first(Enum.at(goals, at), at, index, about)
    end
  end

  defp unopened(:present, _about), do: nil
  defp unopened(:expected, about), do: reject(:unprovable_path, :section_closed, about)

  defp opened_first(%{state: :collapsed}, _at, _index, about),
    do: reject(:unprovable_path, :closes_section, about)

  defp opened_first(_goal, at, index, about) when at > index,
    do: reject(:unprovable_path, :child_first, about)

  defp opened_first(_goal, _at, _index, _about), do: nil
end
