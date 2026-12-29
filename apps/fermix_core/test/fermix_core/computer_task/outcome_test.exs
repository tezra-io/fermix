defmodule FermixCore.ComputerTask.OutcomeTest do
  @moduledoc """
  The typed result of one window-control request (M119 section 05, "How one
  request runs": status, per-goal results, the unresolved goal, the reason and
  its detail, the last dispatch and whether any input went out) and the short
  sentence it is spoken as, rendered locally from what was observed. The
  wording is provisional, the owner's to write; these tests hold its facts.
  """

  use ExUnit.Case, async: true

  alias FermixCore.ComputerTask.Choice
  alias FermixCore.ComputerTask.Operation
  alias FermixCore.ComputerTask.Outcome
  alias FermixCore.ComputerTask.Plan
  alias FermixCore.Providers.Descriptor

  defp window do
    [
      choice(1, "Layout", :disclosure),
      choice(2, "Grid", :toggle, parent: 1, evidence: :expected),
      choice(3, "Guides", :toggle, parent: 1, evidence: :expected),
      choice(4, "Sidebar", :toggle),
      choice(5, "Snapping", :toggle)
    ]
  end

  defp choice(id, label, operation, opts \\ []) do
    %Choice{
      id: id,
      role: hd(Operation.roles(operation)),
      label: label,
      path: ["Sketch Board"],
      operation: operation,
      states: Operation.states(operation),
      parent: Keyword.get(opts, :parent),
      evidence: Keyword.get(opts, :evidence, :present)
    }
  end

  defp plan(pairs),
    do: %Plan{goals: Enum.map(pairs, fn {id, state} -> %{id: id, state: state} end)}

  defp done(results),
    do:
      results |> Enum.with_index(1) |> Enum.map(fn {result, i} -> %{index: i, result: result} end)

  defp subject(label, section, operation \\ :toggle),
    do: %{label: label, section: section, operation: operation}

  defp refused(reason, detail \\ nil, about \\ []),
    do:
      Outcome.render(Outcome.refused(reason, detail, about, said(reason, detail)), nil, window())

  # A planner not set up always names the provider to set up.
  defp said(:planner_unavailable, :not_set_up), do: [provider: :mistral]
  defp said(_reason, _detail), do: []

  @worked [{1, :expanded}, {2, :on}, {3, :on}]
  @nothing "I didn't change anything."

  describe "a sentence for each status" do
    test "verified: the worked request" do
      outcome =
        Outcome.new!(
          status: :verified,
          goals: done([:changed, :already, :changed]),
          last_dispatch: :sent,
          any_input: true
        )

      assert Outcome.render(outcome, plan(@worked), window()) ==
               "Layout is open. Grid was already on. I turned on Guides."
    end

    test "verified with nothing to change: every goal already held, and no input went out" do
      outcome =
        Outcome.new!(
          status: :verified,
          goals: done([:already, :already]),
          last_dispatch: :not_sent,
          any_input: false
        )

      assert Outcome.render(outcome, plan([{1, :collapsed}, {4, :off}]), window()) ==
               "Layout was already closed. Sidebar was already off."
    end

    test "verified: each operation and state in its own words" do
      outcome =
        Outcome.new!(
          status: :verified,
          goals: done([:changed, :changed]),
          last_dispatch: :sent,
          any_input: true
        )

      assert Outcome.render(outcome, plan([{1, :collapsed}, {4, :off}]), window()) ==
               "Layout is closed. I turned off Sidebar."
    end

    test "needs_owner, from the matcher: a name two controls share, and where each is" do
      about = [subject("Previews", "Personal"), subject("Previews", "Shared")]

      assert refused(:ambiguous, :same_name, about) ==
               "I found Previews under Personal and under Shared. Which one? " <> @nothing
    end

    test "needs_owner, from the matcher: a list with one state, said back as what to say" do
      assert refused(:ambiguous, :no_state, [subject("Guides", "Layout")]) ==
               "Say on or off with each control, including Guides. " <> @nothing
    end

    test "needs_owner, from resolving: two controls answer to one goal's name" do
      outcome =
        Outcome.new!(
          status: :needs_owner,
          unresolved: 1,
          reason: :ambiguous,
          detail: :same_name,
          matches: 2,
          last_dispatch: :not_sent,
          any_input: false
        )

      assert Outcome.render(outcome, plan([{3, :on}]), window()) ==
               "I found 2 controls called Guides. Which one do you mean? " <> @nothing
    end

    test "partial: the design's example, two goals done and the third unresolved" do
      outcome =
        Outcome.new!(
          status: :partial,
          goals: done([:changed, :already]),
          unresolved: 3,
          reason: :ambiguous,
          detail: :same_name,
          matches: 2,
          last_dispatch: :not_sent,
          any_input: true
        )

      assert Outcome.render(outcome, plan(@worked), window()) ==
               "Layout is open. Grid was already on. I found 2 controls called Guides. Which one do you mean?"
    end

    test "partial: the final check found an earlier goal undone" do
      outcome =
        Outcome.new!(
          status: :partial,
          goals: done([:changed, :changed, :changed]),
          unresolved: 2,
          reason: :not_held,
          last_dispatch: :sent,
          any_input: true
        )

      assert Outcome.render(outcome, plan(@worked), window()) ==
               "Layout is open. I turned on Grid. I turned on Guides. " <>
                 "When I checked again at the end, Grid was no longer on."
    end

    test "blocked, from the matcher: the limit, and nothing changed" do
      assert refused(:unsupported, :leftover_word) ==
               "I can only turn named checkboxes on or off and open or close named sections in this window. " <>
                 @nothing
    end

    # Finder's Get Info offers sections alone: a window is never said to have
    # checkboxes it does not offer, or sections.
    test "blocked, from the matcher: the limit names only the kinds this window offers" do
      leftover = Outcome.refused(:unsupported, :leftover_word, [], [])
      sections = [choice(1, "General", :disclosure), choice(2, "More Info", :disclosure)]
      boxes = [choice(4, "Sidebar", :toggle), choice(5, "Snapping", :toggle)]

      assert Outcome.render(leftover, nil, sections) ==
               "I can only open or close named sections in this window. " <> @nothing

      assert Outcome.render(leftover, nil, boxes) ==
               "I can only turn named checkboxes on or off in this window. " <> @nothing

      assert Outcome.render(leftover, nil, []) ==
               "I can't see a control I can change in this window right now. " <> @nothing
    end

    test "blocked, from the matcher: a change that depends on something else" do
      assert refused(:unsupported, :condition) ==
               "I can only make changes you say outright, not ones that depend on something else. " <>
                 "Say each change on its own. " <> @nothing
    end

    test "blocked, before anything: no reviewed policy for this app" do
      assert refused(:no_surface) == "I can't control this app's window yet. " <> @nothing
    end

    test "blocked, before anything is read: what this request may not do here" do
      assert refused(:not_allowed, :look_only) ==
               "Computer use is set to look only, so I can't change this window. " <> @nothing

      assert refused(:not_allowed, :approval_pending) ==
               "Something is waiting for your approval, so I can't change this window yet. " <>
                 @nothing

      assert refused(:not_allowed, :computer_use_off) ==
               "Computer use is off, so I can't change this window. " <> @nothing

      assert refused(:not_allowed, :other_computer) ==
               "I can only control a window on this computer. " <> @nothing
    end

    test "blocked, from resolving: a disabled control" do
      outcome =
        Outcome.new!(
          status: :blocked,
          unresolved: 1,
          reason: :disabled,
          last_dispatch: :not_sent,
          any_input: false
        )

      assert Outcome.render(outcome, plan([{5, :on}]), window()) ==
               "Snapping can't be changed right now. " <> @nothing
    end

    test "stopped: what was done, then the stop" do
      outcome =
        Outcome.new!(
          status: :partial,
          goals: done([:changed]),
          unresolved: 2,
          reason: :stopped,
          last_dispatch: :not_sent,
          any_input: true
        )

      assert Outcome.render(outcome, plan([{1, :expanded}, {2, :on}]), window()) ==
               "Layout is open. I stopped there."
    end

    test "stopped with the unresolved goal's input sent and never confirmed: that is said" do
      outcome =
        Outcome.new!(
          status: :stopped,
          unresolved: 1,
          reason: :stopped,
          last_dispatch: :sent,
          any_input: true
        )

      assert Outcome.render(outcome, plan([{4, :off}]), window()) ==
               "I stopped there. I sent the change to Sidebar, but I never saw it take effect."
    end

    test "failed, with the last input's fate unknown: the uncertainty is said" do
      outcome =
        Outcome.new!(
          status: :failed,
          unresolved: 1,
          reason: :helper_failed,
          last_dispatch: :unknown,
          any_input: true
        )

      assert Outcome.render(outcome, plan([{4, :off}]), window()) ==
               "Something went wrong controlling the window, so I stopped. " <>
                 "I'm not sure whether my change to Sidebar went through."
    end

    # compux protocol 13: a semantic binding's controls stopped answering (its
    # `ax_binding_unavailable`), said in Fermix's words: nothing of the helper's.
    test "failed, the window's controls not answering: a sentence of its own" do
      outcome =
        Outcome.new!(
          status: :failed,
          unresolved: 1,
          reason: :controls_unreachable,
          last_dispatch: :not_sent,
          any_input: false
        )

      assert Outcome.render(outcome, plan([{4, :off}]), window()) ==
               "The window's controls stopped answering, so I stopped. I didn't change anything."
    end

    test "failed, part of an input dispatched: said once" do
      outcome =
        Outcome.new!(
          status: :failed,
          unresolved: 1,
          reason: :partial_dispatch,
          last_dispatch: :partial,
          any_input: true
        )

      assert Outcome.render(outcome, plan([{4, :off}]), window()) ==
               "Only part of my change to Sidebar went through, so I stopped."
    end
  end

  describe "every reason, and every detail, has a sentence of its own" do
    test "each reason an outcome may give" do
      for reason <- Outcome.reasons() do
        sentence =
          Outcome.render(sample(reason, first_detail(reason)), plan([{4, :on}]), window())

        assert sentence =~ ~r/^[A-Z].*[.?]$/, "#{reason}: #{sentence}"
        refute sentence =~ "nil", "#{reason}: #{sentence}"
      end
    end

    test "each detail, with and without the controls it is about, differs from its siblings" do
      about = [subject("Grid", "Layout"), subject("Layout", "View", :disclosure)]

      for {reason, details} <- Outcome.details(), about <- [[], about] do
        sentences = for detail <- details, do: refused(reason, detail, about)

        assert length(Enum.uniq(sentences)) == length(details),
               inspect({reason, about, sentences})

        for sentence <- sentences, do: refute(sentence =~ "nil", sentence)
      end
    end

    test "the sentences that name what they are about" do
      grid = subject("Grid", "Layout")
      layout = subject("Layout", "View", :disclosure)

      assert refused(:ambiguous, :two_states, [grid]) =~ "two different changes for Grid"
      assert refused(:ambiguous, :repeated_control, [grid]) =~ "You asked for Grid more than once"
      assert refused(:unsupported, :not_shown, [grid]) =~ "I can't see Grid under Layout"

      assert refused(:unsupported, :wrong_operation, [grid]) =~
               "Grid can only be turned on or off"

      assert refused(:unsupported, :wrong_operation, [layout]) =~
               "Layout can only be opened or closed"

      assert refused(:unprovable_path, :section_closed, [grid, layout]) ==
               "Grid is inside Layout, which is closed. Ask me to open Layout too. " <> @nothing

      assert refused(:ambiguous, :no_state, [layout]) =~
               "Say open or close with each section, including Layout"
    end

    defp first_detail(reason), do: reason |> then(&Map.get(Outcome.details(), &1, [nil])) |> hd()

    defp sample(reason, detail) do
      cond do
        reason in Outcome.goal_reasons() ->
          failed_on_goal(
            reason,
            detail,
            if(reason == :partial_dispatch, do: :partial, else: :not_sent)
          )

        reason == :not_held ->
          Outcome.new!(
            status: :partial,
            goals: done([:changed]),
            unresolved: 1,
            reason: reason,
            last_dispatch: :sent,
            any_input: true
          )

        true ->
          Outcome.new!(
            status: Outcome.status_of(reason),
            reason: reason,
            detail: detail,
            last_dispatch: :not_sent,
            any_input: false
          )
      end
    end

    defp failed_on_goal(reason, detail, dispatch) do
      Outcome.new!(
        status: Outcome.status_of(reason),
        unresolved: 1,
        reason: reason,
        detail: detail,
        last_dispatch: dispatch,
        any_input: dispatch != :not_sent
      )
    end
  end

  describe "refused/3: a stop before any input" do
    test "each reason found before input takes the status the design gives it" do
      expected = %{
        needs_owner: [:ambiguous, :nothing_to_do, :unprovable_path, :model_stop, :unbacked_goal],
        blocked: [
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
          :planner_unavailable,
          :too_much_control_data
        ],
        failed: [:incomplete_view, :planner_failed]
      }

      for {status, reasons} <- expected, reason <- reasons do
        detail = first_detail(reason)

        assert %Outcome{
                 status: ^status,
                 reason: ^reason,
                 detail: ^detail,
                 goals: [],
                 unresolved: nil,
                 last_dispatch: :not_sent,
                 any_input: false
               } = Outcome.refused(reason, detail)
      end
    end

    # M119 S6b: a planner model's refusal or its provider's error reaches the
    # owner in the vendor's own words, and nothing else carries any.
    test "a vendor's own words reach the sentence, and only a vendor's refusal or error has any" do
      declined =
        Outcome.refused(:planner_failed, :refused, [], words: "I can't help with that window.")

      assert declined.words == "I can't help with that window."
      assert Outcome.render(declined, nil, window()) =~ "I can't help with that window."

      errored =
        Outcome.refused(:planner_failed, :provider_error, [], words: "Quota exceeded for key.")

      assert Outcome.render(errored, nil, window()) =~ "Quota exceeded for key."

      assert_raise ArgumentError, fn ->
        Outcome.refused(:planner_failed, :timeout, [], words: "late")
      end

      assert_raise ArgumentError, fn ->
        Outcome.refused(:unsupported, :condition, [], words: "words")
      end

      assert Outcome.refused(:planner_failed, :refused).words == nil
    end

    test "a planner model that cannot run says why, in a sentence of its own" do
      dropped = refused(:planner_unavailable, :dropped)

      not_set_up =
        :planner_unavailable
        |> Outcome.refused(:not_set_up, [], provider: :openrouter)
        |> Outcome.render(nil, window())

      assert dropped =~ "planner model"
      assert not_set_up =~ "planner model"
      assert dropped != not_set_up
      assert String.ends_with?(dropped, @nothing)
    end

    # The row's hint names the provider to set up; so does the task's sentence.
    test "a provider not set up is named, and only that reason names one" do
      for provider <- [:anthropic, :openai, :openrouter, :vercel, :mistral] do
        label = Descriptor.fetch!(provider).label
        outcome = Outcome.refused(:planner_unavailable, :not_set_up, [], provider: provider)

        assert outcome.provider == provider
        assert Outcome.render(outcome, nil, window()) =~ "because #{label} isn't set up"
      end

      assert_raise ArgumentError, fn -> Outcome.refused(:planner_unavailable, :not_set_up) end

      assert_raise ArgumentError, fn ->
        Outcome.refused(:planner_unavailable, :dropped, [], provider: :openrouter)
      end

      assert_raise ArgumentError, fn ->
        Outcome.refused(:planner_unavailable, :not_set_up, [], provider: :ollama)
      end

      assert_raise ArgumentError, fn ->
        Outcome.refused(:planner_failed, :refused, [], tone: 1)
      end
    end

    test "a reason that only acting can find is not a refusal" do
      assert_raise FunctionClauseError, fn -> Outcome.refused(:timeout, nil) end
      assert_raise FunctionClauseError, fn -> Outcome.refused(:disabled, nil) end
    end

    test "a detail that is not its reason's" do
      assert_raise ArgumentError, fn -> Outcome.refused(:ambiguous, nil) end
      assert_raise ArgumentError, fn -> Outcome.refused(:ambiguous, :leftover_word) end
      assert_raise ArgumentError, fn -> Outcome.refused(:too_long, :question) end
    end
  end

  describe "new!/1 refuses an outcome that contradicts itself" do
    test "a status, reason or dispatch outside its set" do
      assert_raise ArgumentError, fn ->
        Outcome.new!(status: :done, last_dispatch: :sent, any_input: true)
      end

      assert_raise ArgumentError, fn ->
        Outcome.new!(status: :failed, reason: :oops, last_dispatch: :not_sent, any_input: false)
      end

      assert_raise ArgumentError, fn ->
        Outcome.new!(status: :failed, reason: :timeout, last_dispatch: :maybe, any_input: true)
      end
    end

    test "verified with a reason, with no goal, or with its last input uncertain" do
      assert_raise ArgumentError, ~r/a reason exactly when not verified/, fn ->
        Outcome.new!(
          status: :verified,
          goals: done([:changed]),
          reason: :timeout,
          last_dispatch: :sent,
          any_input: true
        )
      end

      assert_raise ArgumentError, ~r/verified with no goal/, fn ->
        Outcome.new!(status: :verified, last_dispatch: :not_sent, any_input: false)
      end

      for dispatch <- [:partial, :unknown] do
        assert_raise ArgumentError, ~r/verified with its last input uncertain/, fn ->
          Outcome.new!(
            status: :verified,
            goals: done([:changed]),
            last_dispatch: dispatch,
            any_input: true
          )
        end
      end
    end

    test "anything but verified without a reason" do
      assert_raise ArgumentError, fn ->
        Outcome.new!(status: :failed, last_dispatch: :not_sent, any_input: false)
      end
    end

    test "a reason under a status it is never reported under" do
      for {status, reason} <- [
            needs_owner: :helper_failed,
            stopped: :unsupported,
            blocked: :timeout,
            failed: :ambiguous,
            partial: :too_long
          ] do
        assert_raise ArgumentError, ~r/a status its reason is never reported under/, fn ->
          Outcome.new!(
            status: status,
            goals: if(status == :partial, do: done([:changed]), else: []),
            reason: reason,
            detail: first_detail(reason),
            last_dispatch: :not_sent,
            any_input: status == :partial
          )
        end
      end
    end

    test "goals out of order, or an unresolved goal that is not the next one" do
      assert_raise ArgumentError, fn ->
        Outcome.new!(
          status: :verified,
          goals: [%{index: 2, result: :changed}],
          last_dispatch: :sent,
          any_input: true
        )
      end

      assert_raise ArgumentError, fn ->
        Outcome.new!(
          status: :partial,
          goals: done([:changed]),
          unresolved: 3,
          reason: :not_found,
          last_dispatch: :not_sent,
          any_input: true
        )
      end
    end

    test "the final check names a goal it checked, never the next one" do
      held = [
        status: :partial,
        goals: done([:changed, :changed]),
        reason: :not_held,
        any_input: true
      ]

      assert %Outcome{unresolved: 1} = Outcome.new!([unresolved: 1, last_dispatch: :sent] ++ held)

      for unresolved <- [nil, 3] do
        assert_raise ArgumentError, fn ->
          Outcome.new!([unresolved: unresolved, last_dispatch: :sent] ++ held)
        end
      end

      assert_raise ArgumentError, fn ->
        Outcome.new!([unresolved: 1, last_dispatch: :unknown] ++ held)
      end
    end

    test "a change, or a dispatch, with no input" do
      assert_raise ArgumentError, fn ->
        Outcome.new!(
          status: :verified,
          goals: done([:changed]),
          last_dispatch: :sent,
          any_input: false
        )
      end

      assert_raise ArgumentError, fn ->
        Outcome.new!(status: :failed, reason: :timeout, last_dispatch: :unknown, any_input: false)
      end
    end

    test "a question or a refusal after input, and partial with nothing done" do
      assert_raise ArgumentError, fn ->
        Outcome.new!(
          status: :needs_owner,
          reason: :ambiguous,
          detail: :pronoun,
          last_dispatch: :sent,
          any_input: true
        )
      end

      assert_raise ArgumentError, fn ->
        Outcome.new!(
          status: :partial,
          unresolved: 1,
          reason: :not_found,
          last_dispatch: :not_sent,
          any_input: false
        )
      end
    end

    test "a match count without an ambiguous goal, and a goal's fault with no goal" do
      assert_raise ArgumentError, fn ->
        Outcome.new!(
          status: :blocked,
          unresolved: 1,
          reason: :disabled,
          matches: 2,
          last_dispatch: :not_sent,
          any_input: false
        )
      end

      assert_raise ArgumentError, fn ->
        Outcome.new!(
          status: :blocked,
          reason: :disabled,
          last_dispatch: :not_sent,
          any_input: false
        )
      end
    end

    test "a partial dispatch the dispatch field does not say" do
      assert_raise ArgumentError, fn ->
        Outcome.new!(
          status: :failed,
          unresolved: 1,
          reason: :partial_dispatch,
          last_dispatch: :sent,
          any_input: true
        )
      end
    end

    test "controls a stop is about, on an outcome found by acting, or not shaped as subjects" do
      assert_raise ArgumentError, fn ->
        Outcome.new!(
          status: :failed,
          unresolved: 1,
          reason: :not_found,
          about: [subject("Grid", "Layout")],
          last_dispatch: :not_sent,
          any_input: false
        )
      end

      assert_raise ArgumentError, fn -> Outcome.refused(:ambiguous, :no_state, ["Grid"]) end
    end
  end

  describe "render/3 refuses what its plan cannot back" do
    test "an outcome that names goals its plan does not have" do
      outcome =
        Outcome.new!(
          status: :partial,
          goals: done([:changed, :changed]),
          unresolved: 3,
          reason: :timeout,
          last_dispatch: :not_sent,
          any_input: true
        )

      assert_raise ArgumentError, fn -> Outcome.render(outcome, plan([{4, :on}]), window()) end
      assert_raise ArgumentError, fn -> Outcome.render(outcome, nil, window()) end
    end

    test "verified with fewer goals than its plan" do
      outcome =
        Outcome.new!(
          status: :verified,
          goals: done([:changed]),
          last_dispatch: :sent,
          any_input: true
        )

      assert_raise ArgumentError, ~r/every goal of its plan/, fn ->
        Outcome.render(outcome, plan(@worked), window())
      end
    end
  end
end
