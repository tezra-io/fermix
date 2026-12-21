defmodule FermixCore.ComputerTask do
  @moduledoc """
  Window control for a voice call (M119, `computer_task`): a spoken request
  changes named checkboxes and sections in the one window the owner picked,
  read by Fermix itself, with a planner model the owner chose behind it. This context is
  its pure core; every function in it takes data and returns data, and none
  reaches the helper, a session, a provider or the clock, but `Planner`'s one
  provider call.

  One request runs its pure half in this order:

  1. `SurfacePolicy.for_target/1`: the reviewed policy for the bound window,
     or none (`Outcome.refused(:no_surface, nil)`).
     `SurfacePolicy.admits_any?/0` says whether this build has any at all.
  2. `Choice.listing_request/0` is the one listing to ask the helper for;
     `Choice.offer/2` turns that policy and its reply into at most 24
     choices, each an id for an exact role, label, path, operation and its
     states.
  3. `plan/3`: the matcher reads the instruction against the choices and the
     reviewed controls not offered, and the validator checks the plan it
     made, whole, before any write. A stop goes to `Outcome.refused/4` as is.
     `Planning.read/4` puts the planner model behind it (decision 14 A): a
     command the matcher refused for a reason a model may read goes, once, to
     the entry the owner chose (`Planner.plan/5`: one call for an entry of
     `PlannerModels`, the same validator, then `Backing`'s check that the
     owner's words back each goal).
  4. The executor resolves each goal afresh, acts and verifies (not here).
  5. `Outcome.render/3`: the sentence the result is spoken as.

  `Operation` holds the two operations, their state words and verbs.
  """

  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Matcher
  alias FermixCore.ComputerTask.Plan
  alias FermixCore.ComputerTask.SurfacePolicy

  @type stop ::
          {:stop, Matcher.stop_reason() | Plan.rejection(),
           Matcher.detail() | Plan.detail() | nil, [Choice.subject()]}

  @doc """
  The checked plan an instruction asks for over a request's choices, offered
  from `policy`, or a stop: the matcher's when it reads none, or the
  validator's rejection when the plan it read cannot be carried out and
  checked as said. Either way a stop is `{:stop, reason, detail, about}`.
  """
  @spec plan(String.t(), [Choice.t()], SurfacePolicy.t()) :: {:ok, Plan.t()} | stop()
  def plan(instruction, choices, %SurfacePolicy{} = policy)
      when is_binary(instruction) and is_list(choices) do
    with {:ok, plan} <- Matcher.match(instruction, choices, Choice.unoffered(policy, choices)) do
      case Plan.validate(plan, choices) do
        :ok -> {:ok, plan}
        {:error, rejection, detail, about} -> {:stop, rejection, detail, about}
      end
    end
  end
end
