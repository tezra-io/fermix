defmodule FermixCore.ComputerTask.Outcome do
  @moduledoc """
  The typed result of one window-control request (M119 section 05, "How one
  request runs") and the short sentence it is spoken as, rendered locally from
  what was observed. No model call of any kind.

  - `status`: `:verified` only after the final check; `:needs_owner` for
    ambiguity or a question before any change; `:partial` for recorded
    progress without a complete result; `:blocked` for a policy or
    unsupported request; `:stopped` for revocation or the scope's end;
    `:failed` for an infrastructure failure.
  - `goals`: the goals carried out, in plan order from the first, each
    `:changed` or `:already` (it held before, so nothing was sent).
  - `unresolved`: the plan index of the goal the request stopped at; for
    `:not_held`, the index of the goal the final check found no longer held.
  - `reason`, `detail`: why it is not verified, from closed sets (`reasons/0`,
    `details/0`). Both are codes, so results can be counted without words.
  - `matches`: how many controls answered an unresolved goal's name.
  - `about`: for a stop before any input, the controls it concerns, as the
    policy names them (`ComputerTask.Choice.subject/1`).
  - `last_dispatch`: what the helper said of the last input (`:not_sent`,
    `:sent`, `:partial`, `:unknown`). While a goal is unresolved it is that
    goal's: `:not_sent` when the goal got no input, as in the design's
    example, whatever earlier goals were sent.
  - `any_input`: whether any input may have gone out during the request.

  **Reasons, and the status each is reported under** (`status_of/1`). Found
  before any input, by the matcher, the validator, the offer or the policy
  (`refused/3`): those of `Matcher.stop_reasons/0`, `Plan.rejections/0` and
  `Choice.offer/2`, `:no_surface` (no reviewed policy for the window's
  app), and `:not_allowed`, its detail saying which: found by the
  executor's admission before anything is read (access set to look only, a
  call waiting for the owner's approval, Computer Use off, a window on
  another computer, a turn that is not the owner's, a delegated worker's, one
  nobody attends, or one whose call ended and handed its tasks over), or by
  the session before a write (the input seat another conversation holds, a
  seat whose holder cannot be established, input control this Mac has not
  granted, or a session that looks only), which is reported `:partial` once a
  goal is done. Found acting on one goal, which `unresolved` names: `:not_found`,
  `:disabled`, `:state_unknown`, `:not_verified`, `:secure_field`,
  `:unsupported_verb`, `:partial_dispatch`, and `:ambiguous` with `matches`.
  Found acting on the request: `:dialog_opened` (a dialog or menu appeared),
  `:target_lost`, `:stopped`, `:timeout`, `:helper_failed`,
  `:budget_exhausted`, `:incomplete_view`. Found by the final check:
  `:not_held`. A reason found while acting is reported `:partial` once a goal
  is done.

  **Wording.** Every sentence a person hears is in the last section of this
  module, and nowhere else. It is provisional, for the owner to rewrite. A
  label in a sentence is a choice's or the policy's, never the owner's words
  or the application's.
  """

  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Matcher
  alias FermixCore.ComputerTask.Operation
  alias FermixCore.ComputerTask.Plan

  @statuses [:verified, :needs_owner, :partial, :blocked, :stopped, :failed]
  @results [:changed, :already]
  @dispatches [:not_sent, :sent, :partial, :unknown]

  # Every reason, and the status it is reported under before any goal is done.
  @status_of %{
    ambiguous: :needs_owner,
    nothing_to_do: :needs_owner,
    unprovable_path: :needs_owner,
    unsupported: :blocked,
    too_long: :blocked,
    too_many_choices: :blocked,
    too_many_goals: :blocked,
    empty_plan: :blocked,
    unoffered_choice: :blocked,
    duplicate_goal: :blocked,
    contradictory_goals: :blocked,
    incompatible_state: :blocked,
    no_surface: :blocked,
    not_allowed: :blocked,
    incomplete_view: :failed,
    not_found: :failed,
    disabled: :blocked,
    state_unknown: :failed,
    not_verified: :failed,
    secure_field: :blocked,
    unsupported_verb: :blocked,
    partial_dispatch: :failed,
    dialog_opened: :stopped,
    target_lost: :stopped,
    stopped: :stopped,
    timeout: :failed,
    helper_failed: :failed,
    budget_exhausted: :failed,
    not_held: :partial
  }

  @before_input [
    :ambiguous,
    :nothing_to_do,
    :unprovable_path,
    :unsupported,
    :too_long,
    :too_many_choices,
    :too_many_goals,
    :empty_plan,
    :unoffered_choice,
    :duplicate_goal,
    :contradictory_goals,
    :incompatible_state,
    :no_surface,
    :not_allowed,
    :incomplete_view
  ]
  @goal_reasons [
    :not_found,
    :disabled,
    :state_unknown,
    :not_verified,
    :secure_field,
    :unsupported_verb,
    :partial_dispatch
  ]
  @request_reasons [
    :dialog_opened,
    :target_lost,
    :stopped,
    :timeout,
    :helper_failed,
    :budget_exhausted,
    :not_held
  ]
  @while_acting [:ambiguous, :incomplete_view, :not_allowed] ++ @goal_reasons ++ @request_reasons
  @not_allowed [
    :look_only,
    :approval_pending,
    :computer_use_off,
    :other_computer,
    :not_owner,
    :worker,
    :unattended,
    :handed_over,
    :input_busy,
    :input_unavailable,
    :input_control_denied
  ]
  @reasons Map.keys(@status_of)

  @enforce_keys [:status, :last_dispatch, :any_input]
  defstruct [
    :status,
    :last_dispatch,
    :any_input,
    goals: [],
    unresolved: nil,
    reason: nil,
    detail: nil,
    matches: nil,
    about: []
  ]

  @type status :: :verified | :needs_owner | :partial | :blocked | :stopped | :failed
  @type dispatch :: :not_sent | :sent | :partial | :unknown
  @type goal_result :: %{index: pos_integer(), result: :changed | :already}
  @type reason ::
          Matcher.stop_reason()
          | Choice.offer_error()
          | Plan.rejection()
          | :no_surface
          | :not_allowed
          | :not_found
          | :disabled
          | :state_unknown
          | :not_verified
          | :secure_field
          | :unsupported_verb
          | :partial_dispatch
          | :dialog_opened
          | :target_lost
          | :stopped
          | :timeout
          | :helper_failed
          | :budget_exhausted
          | :not_held
  @type not_allowed ::
          :look_only
          | :approval_pending
          | :computer_use_off
          | :other_computer
          | :not_owner
          | :worker
          | :unattended
          | :handed_over
          | :input_busy
          | :input_unavailable
          | :input_control_denied
  @type detail :: Matcher.detail() | Plan.detail() | not_allowed()

  @type t :: %__MODULE__{
          status: status(),
          goals: [goal_result()],
          unresolved: pos_integer() | nil,
          reason: reason() | nil,
          detail: detail() | nil,
          matches: pos_integer() | nil,
          about: [Choice.subject()],
          last_dispatch: dispatch(),
          any_input: boolean()
        }

  @doc "Every status, in the design's order."
  @spec statuses() :: [status()]
  def statuses, do: @statuses

  @doc "Every reason an outcome may give."
  @spec reasons() :: [reason()]
  def reasons, do: @reasons

  @doc "The reasons that belong to one goal, and so name the unresolved one."
  @spec goal_reasons() :: [reason()]
  def goal_reasons, do: @goal_reasons

  @doc "The details each reason that has them may carry; every other carries `nil`."
  @spec details() :: %{reason() => [detail()]}
  def details,
    do: Matcher.details() |> Map.merge(Plan.details()) |> Map.put(:not_allowed, @not_allowed)

  @doc """
  The status `reason` is reported under before any goal is done. Once a goal
  is done, a reason found while acting is reported `:partial`.
  """
  @spec status_of(reason()) :: status()
  def status_of(reason) when is_map_key(@status_of, reason), do: Map.fetch!(@status_of, reason)

  @doc """
  An outcome from its fields, checked whole. Raises `ArgumentError` when the
  fields contradict each other (a change with no input, a question after
  input, a reason under a status it is never reported under, a hollow
  `:verified`, goals out of order, …): such an outcome is a defect where it
  was built, never something to speak.
  """
  @spec new!(keyword() | map()) :: t()
  def new!(fields) when is_list(fields) or is_map(fields) do
    outcome = struct!(__MODULE__, fields)

    case Enum.find(checks(outcome), fn {holds?, _broken} -> not holds? end) do
      nil ->
        outcome

      {false, broken} ->
        raise ArgumentError, "inconsistent outcome, #{broken}: #{inspect(outcome)}"
    end
  end

  @doc """
  The outcome of a request stopped before any input, for a reason found then,
  with its detail and the controls it is about (a stop's last two elements).
  """
  @spec refused(reason(), detail() | nil, [Choice.subject()]) :: t()
  def refused(reason, detail, about \\ []) when reason in @before_input do
    new!(
      status: status_of(reason),
      reason: reason,
      detail: detail,
      about: about,
      last_dispatch: :not_sent,
      any_input: false
    )
  end

  @doc """
  The sentence `outcome` is spoken as. `plan` and `choices` are the request's:
  they give each goal its label, its operation and the state it was set to.
  `plan` is `nil` for a request stopped before it had one. Raises
  `ArgumentError` when the outcome names a goal the plan does not have, or is
  `:verified` without every goal of its plan.
  """
  @spec render(t(), Plan.t() | nil, [Choice.t()]) :: String.t()
  def render(%__MODULE__{} = outcome, plan, choices) when is_list(choices) do
    described = described(plan, choices)
    named!(outcome, described)
    complete!(outcome, plan)
    goal = described[outcome.unresolved]

    [
      Enum.map(outcome.goals, &done(described[&1.index], &1.result)),
      why(outcome, goal),
      unconfirmed(outcome, goal),
      uncertain(outcome, goal),
      unchanged(outcome)
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp checks(outcome),
    do: field_checks(outcome) ++ verified_checks(outcome) ++ progress_checks(outcome)

  # Each field on its own.
  defp field_checks(outcome) do
    [
      {outcome.status in @statuses, "an unknown status"},
      {outcome.reason == nil or outcome.reason in @reasons, "an unknown reason"},
      {detail_fits?(outcome), "a detail that is not its reason's"},
      {outcome.last_dispatch in @dispatches, "an unknown dispatch"},
      {is_boolean(outcome.any_input), "any_input is not a boolean"},
      {in_order?(outcome.goals), "goals are not 1..n in order, each changed or already"},
      {about_fits?(outcome), "controls named for a stop that is not one before input"},
      {matches_fit?(outcome), "a match count without an ambiguous unresolved goal"}
    ]
  end

  # What verified means, and what each reason is reported under.
  defp verified_checks(outcome) do
    verified? = outcome.status == :verified

    [
      {verified? == (outcome.reason == nil), "a reason exactly when not verified"},
      {outcome.reason == nil or reported_under?(outcome.reason, outcome.status),
       "a status its reason is never reported under"},
      {not verified? or outcome.goals != [], "verified with no goal"},
      {not verified? or outcome.last_dispatch in [:not_sent, :sent],
       "verified with its last input uncertain"},
      {not verified? or outcome.unresolved == nil, "verified with a goal unresolved"}
    ]
  end

  # Goals, input and the goal a reason names, against each other.
  defp progress_checks(outcome) do
    goals = if is_list(outcome.goals), do: outcome.goals, else: []
    changed? = Enum.any?(goals, &match?(%{result: :changed}, &1))

    [
      {unresolved_fits?(outcome, length(goals)),
       "an unresolved goal that is not the one it names"},
      {outcome.any_input == true or not changed?, "a change with no input"},
      {outcome.any_input == true or outcome.last_dispatch == :not_sent,
       "a dispatch with no input"},
      {outcome.status not in [:needs_owner, :blocked] or outcome.any_input == false,
       "a question after input"},
      {outcome.status != :partial or goals != [], "partial with nothing done"},
      {outcome.reason not in [:not_held | @goal_reasons] or outcome.unresolved != nil,
       "a goal's fault naming no goal"},
      {dispatch_fits?(outcome), "a dispatch its reason contradicts"}
    ]
  end

  defp reported_under?(reason, status),
    do: status == Map.get(@status_of, reason) or (status == :partial and reason in @while_acting)

  defp detail_fits?(%{reason: reason, detail: detail}) do
    case Map.fetch(details(), reason) do
      {:ok, allowed} -> detail in allowed
      :error -> detail == nil
    end
  end

  defp about_fits?(%{about: about, reason: reason}) when is_list(about),
    do: about == [] or (reason in @before_input and Enum.all?(about, &subject?/1))

  defp about_fits?(_outcome), do: false

  defp subject?(%{label: label, section: section, operation: operation}),
    do:
      is_binary(label) and (is_nil(section) or is_binary(section)) and
        operation in Operation.kinds()

  defp subject?(_other), do: false

  defp in_order?(goals) when is_list(goals) do
    goals
    |> Enum.with_index(1)
    |> Enum.all?(fn {goal, index} ->
      match?(%{index: ^index, result: result} when result in @results, goal)
    end)
  end

  defp in_order?(_goals), do: false

  defp matches_fit?(%{matches: nil}), do: true

  defp matches_fit?(%{matches: matches} = outcome),
    do:
      is_integer(matches) and matches > 1 and outcome.reason == :ambiguous and
        outcome.detail == :same_name and outcome.unresolved != nil

  # The final check names a goal it checked; any other reason the one after
  # the last done, or none.
  defp unresolved_fits?(%{reason: :not_held, unresolved: index}, done),
    do: is_integer(index) and index in 1..done//1

  defp unresolved_fits?(%{unresolved: index}, done), do: index in [nil, done + 1]

  defp dispatch_fits?(%{reason: :partial_dispatch, last_dispatch: dispatch}),
    do: dispatch == :partial

  defp dispatch_fits?(%{reason: :not_held, last_dispatch: dispatch}),
    do: dispatch in [:not_sent, :sent]

  defp dispatch_fits?(_outcome), do: true

  defp described(nil, _choices), do: %{}

  defp described(%Plan{goals: goals}, choices) do
    offered = Choice.by_id(choices)

    goals
    |> Enum.with_index(1)
    |> Map.new(fn {goal, index} -> {index, described_goal(goal, offered)} end)
  end

  defp described_goal(%{id: id, state: state}, offered) do
    case offered do
      %{^id => choice} ->
        %{label: choice.label, operation: choice.operation, state: state}

      _not_offered ->
        raise ArgumentError, "the plan names choice #{inspect(id)}, which was not offered"
    end
  end

  defp named!(outcome, described) do
    indices = Enum.map(outcome.goals, & &1.index) ++ List.wrap(outcome.unresolved)

    case Enum.reject(indices, &Map.has_key?(described, &1)) do
      [] ->
        :ok

      missing ->
        raise ArgumentError,
              "the outcome names goals #{inspect(missing)}, which its plan does not have"
    end
  end

  defp complete!(%{status: :verified, goals: goals}, %Plan{goals: planned})
       when length(goals) == length(planned),
       do: :ok

  defp complete!(%{status: :verified}, _plan),
    do: raise(ArgumentError, "a verified outcome must carry every goal of its plan")

  defp complete!(_outcome, _plan), do: :ok

  # --- provisional wording: every sentence a person hears -----------------------

  defp done(%{operation: :toggle, state: state, label: label}, :changed),
    do: "I turned #{word(state)} #{label}."

  defp done(%{operation: :disclosure, state: state, label: label}, :changed),
    do: "#{label} is #{word(state)}."

  defp done(%{state: state, label: label}, :already), do: "#{label} was already #{word(state)}."

  defp word(:on), do: "on"
  defp word(:off), do: "off"
  defp word(:expanded), do: "open"
  defp word(:collapsed), do: "closed"

  defp why(%{reason: nil}, _goal), do: nil

  defp why(%{reason: :ambiguous, matches: matches}, %{label: label}) when is_integer(matches),
    do: "I found #{matches} controls called #{label}. Which one do you mean?"

  defp why(%{reason: :ambiguous, detail: detail, about: about}, _goal),
    do: ambiguous(detail, about)

  defp why(%{reason: :unsupported, detail: detail, about: about}, _goal),
    do: unsupported(detail, about)

  defp why(%{reason: :unprovable_path, detail: detail, about: about}, _goal),
    do: unprovable(detail, about)

  defp why(%{reason: :not_allowed, detail: detail}, _goal), do: not_allowed(detail)

  defp why(%{reason: reason}, goal) when reason in @goal_reasons,
    do: goal_fault(reason, goal.label)

  defp why(%{reason: :not_held}, goal),
    do: "When I checked again at the end, #{goal.label} was no longer #{word(goal.state)}."

  defp why(%{reason: reason}, _goal), do: request_fault(reason)

  defp ambiguous(:question, _about), do: "That sounded like a question. Tell me what to change."

  defp ambiguous(:truncated, _about),
    do: "It sounded like you were cut off. Say the whole request again."

  defp ambiguous(:negation, _about),
    do: "That sounded like something not to do. Tell me what to change instead."

  defp ambiguous(:pronoun, _about),
    do: "I can't tell which control you mean. Say its name as the window shows it."

  defp ambiguous(:same_name, [%{label: label} | _rest] = about) do
    sections = about |> Enum.map(& &1.section) |> Enum.uniq()

    if length(sections) == length(about) and length(about) > 1 and nil not in sections,
      do: "I found #{label} #{join_and(Enum.map(sections, &"under #{&1}"))}. Which one?",
      else: "I found more than one control called #{label}. Which one do you mean?"
  end

  defp ambiguous(:same_name, []),
    do: "I found more than one control with that name. Which one do you mean?"

  defp ambiguous(:overlapping_names, _about),
    do: "Two control names ran together there. Say them separately."

  defp ambiguous(:no_control, _about),
    do: "I heard a change but not which control it's for. Say the control's name with it."

  defp ambiguous(:tie, _about),
    do: "I couldn't tell which control each change was for. Say each change next to its control."

  defp ambiguous(:two_states, [%{label: label} | _rest]),
    do: "I heard two different changes for #{label}. Say just one."

  defp ambiguous(:two_states, []),
    do: "I heard two different changes for one control. Say just one."

  defp ambiguous(:no_state, []), do: "Say what to change with each control."
  defp ambiguous(:no_state, about), do: no_state(about)

  defp ambiguous(:repeated_control, [%{label: label} | _rest]),
    do: "You asked for #{label} more than once. Say it once."

  defp ambiguous(:repeated_control, []),
    do: "You asked for the same control more than once. Say it once."

  defp no_state(about) do
    case about |> Enum.map(& &1.operation) |> Enum.uniq() do
      [:toggle] -> "Say on or off with each control, including #{labels(about)}."
      [:disclosure] -> "Say open or close with each section, including #{labels(about)}."
      _mixed -> "Say what to change with each control, including #{labels(about)}."
    end
  end

  defp unsupported(:leftover_word, _about),
    do:
      "I can only turn named checkboxes on or off and open or close named sections in this window."

  defp unsupported(:condition, _about),
    do:
      "I can only make changes you say outright, not ones that depend on something else. " <>
        "Say each change on its own."

  defp unsupported(:invalid_text, _about), do: "I couldn't read that request."
  defp unsupported(:not_shown, []), do: "I can't see that control in the window right now."

  defp unsupported(:not_shown, about),
    do: "I can't see #{about |> Enum.map(&placed/1) |> join_and()} in the window right now."

  defp unsupported(:wrong_operation, [%{label: label, operation: :toggle} | _rest]),
    do: "#{label} can only be turned on or off."

  defp unsupported(:wrong_operation, [%{label: label, operation: :disclosure} | _rest]),
    do: "#{label} can only be opened or closed."

  defp unsupported(:wrong_operation, []), do: "That control can't be changed that way."

  defp unprovable(:section_closed, [%{label: child}, %{label: section}]),
    do: "#{child} is inside #{section}, which is closed. Ask me to open #{section} too."

  defp unprovable(:closes_section, [%{label: child}, %{label: section}]),
    do: "#{child} is inside #{section}, so I can't close #{section} and change #{child} together."

  defp unprovable(:child_first, [%{label: child}, %{label: section}]),
    do: "I have to open #{section} before I can change #{child}."

  defp unprovable(:no_section, [%{label: child} | _rest]),
    do: "#{child} is inside a section I can't see."

  defp unprovable(:section_closed, _about),
    do: "Part of that is inside a closed section. Ask me to open it too."

  defp unprovable(:closes_section, _about),
    do: "I can't close a section and change something inside it together."

  defp unprovable(:child_first, _about),
    do: "A section has to be opened before I change what's inside it."

  defp unprovable(:no_section, _about), do: "Part of that is inside a section I can't see."

  defp not_allowed(:look_only),
    do: "Computer use is set to look only, so I can't change this window."

  defp not_allowed(:approval_pending),
    do: "Something is waiting for your approval, so I can't change this window yet."

  defp not_allowed(:computer_use_off), do: "Computer use is off, so I can't change this window."
  defp not_allowed(:other_computer), do: "I can only control a window on this computer."
  defp not_allowed(:not_owner), do: "Only the owner can ask me to change this window."
  defp not_allowed(:worker), do: "Only a request made on the call can change this window."
  defp not_allowed(:unattended), do: "I can only change this window while you're on the call."

  defp not_allowed(:handed_over),
    do: "The call this came from has ended, so I can't change this window anymore."

  defp not_allowed(:input_busy),
    do: "Another conversation is using the mouse and keyboard, so I can't change this window now."

  defp not_allowed(:input_unavailable),
    do: "I couldn't tell who is using the mouse and keyboard, so I can't change this window now."

  defp not_allowed(:input_control_denied),
    do: "Fermix doesn't have permission to control this computer, so I can't change this window."

  defp goal_fault(:not_found, label), do: "I couldn't find #{label}."
  defp goal_fault(:disabled, label), do: "#{label} can't be changed right now."
  defp goal_fault(:state_unknown, label), do: "I couldn't tell how #{label} is set."
  defp goal_fault(:not_verified, label), do: "I couldn't confirm that #{label} changed."
  defp goal_fault(:secure_field, label), do: "#{label} is a password field, so I left it alone."

  defp goal_fault(:unsupported_verb, label),
    do: "#{label} can't be changed that way, so I left it alone."

  defp goal_fault(:partial_dispatch, label),
    do: "Only part of my change to #{label} went through, so I stopped."

  defp request_fault(:nothing_to_do), do: "I didn't hear a change to make in this window."

  defp request_fault(:too_long),
    do: "That was too long for me to read at once. Try a shorter request."

  defp request_fault(:too_many_choices),
    do: "This window offers more controls than I can choose from."

  defp request_fault(:too_many_goals),
    do: "I can make at most four changes at once. Ask for fewer."

  defp request_fault(:incomplete_view), do: "I couldn't read the whole window."
  defp request_fault(:no_surface), do: "I can't control this app's window yet."
  defp request_fault(:dialog_opened), do: "A dialog or menu opened in the window, so I stopped."
  defp request_fault(:target_lost), do: "The window went away, so I stopped."
  defp request_fault(:timeout), do: "That took too long, so I stopped."
  defp request_fault(:stopped), do: "I stopped there."

  defp request_fault(:helper_failed),
    do: "Something went wrong controlling the window, so I stopped."

  defp request_fault(:budget_exhausted), do: "I ran out of steps for this request, so I stopped."

  defp request_fault(reason)
       when reason in [
              :empty_plan,
              :unoffered_choice,
              :duplicate_goal,
              :contradictory_goals,
              :incompatible_state
            ],
       do: "I couldn't work out a safe plan for that."

  # The unresolved goal's input went out and nothing confirmed it.
  defp unconfirmed(%{last_dispatch: :sent, reason: reason}, %{label: label})
       when reason not in [:not_verified, :not_held],
       do: "I sent the change to #{label}, but I never saw it take effect."

  defp unconfirmed(_outcome, _goal), do: nil

  defp uncertain(%{reason: :partial_dispatch}, _goal), do: nil

  defp uncertain(%{last_dispatch: dispatch}, %{label: label})
       when dispatch in [:partial, :unknown],
       do: "I'm not sure whether my change to #{label} went through."

  defp uncertain(%{last_dispatch: dispatch}, nil) when dispatch in [:partial, :unknown],
    do: "I'm not sure whether my last change went through."

  defp uncertain(_outcome, _goal), do: nil

  defp unchanged(%{status: status, any_input: false}) when status != :verified,
    do: "I didn't change anything."

  defp unchanged(_outcome), do: nil

  defp placed(%{label: label, section: nil}), do: label
  defp placed(%{label: label, section: section}), do: "#{label} under #{section}"

  defp labels(about), do: about |> Enum.map(& &1.label) |> Enum.uniq() |> join_and()

  defp join_and([one]), do: one
  defp join_and(items), do: Enum.join(Enum.drop(items, -1), ", ") <> " and " <> List.last(items)
end
