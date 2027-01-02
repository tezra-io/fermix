defmodule FermixCore.Coding.HarnessUsageTest do
  @moduledoc """
  What each harness says is left of the plan, read into the one form (`FermixCore.Coding.Usage`).
  The fixtures have the form that the real programs answered on 31 December 2026, and every
  value in them is invented. The Claude Code and Codex of that day had no limit used up, so
  those answers are the same form with other values in the fields they have for it. The note
  that Codex sends unasked was never recorded: its fixture is made from Codex's own schema.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.AntigravityAccount
  alias FermixCore.Coding.Executor.AntigravityUsage
  alias FermixCore.Coding.Executor.ClaudeUsage
  alias FermixCore.Coding.Executor.CodexUsage
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Usage
  alias FermixTestSupport.SafeRm

  @week 10_080
  @thursday 1_804_150_800
  @saturday 1_804_325_728

  @claude "claude_2_1_358_get_usage.json"
  @codex "codex_0_180_0_rate_limits.json"
  @antigravity "antigravity_1_6_7_usage.json"
  @claude_note "claude_2_1_358_rate_limit_event.json"
  @codex_note "codex_0_180_0_rate_limits_updated.json"
  @readers [
    {@claude, &ClaudeUsage.limits/1},
    {@codex, &CodexUsage.limits/1},
    {@antigravity, &AntigravityUsage.limits/1}
  ]

  defp recorded(name) do
    "../../fixtures/harness/#{name}"
    |> Path.expand(__DIR__)
    |> File.read!()
    |> Jason.decode!()
  end

  defp marks({:ok, limits}), do: marks(limits)
  defp marks(limits) when is_list(limits), do: Enum.map(limits, &{&1.used, &1.mark})

  describe "Claude Code's answer" do
    defp claude(rows), do: put_in(recorded(@claude), ["rate_limits", "limits"], rows)

    defp row(more) do
      [_session, week, _scoped] = recorded(@claude)["rate_limits"]["limits"]
      Map.merge(week, more)
    end

    defp scoped(scope) do
      [_session, _week, scoped] = recorded(@claude)["rate_limits"]["limits"]
      %{scoped | "scope" => scope}
    end

    defp paid(answer, more),
      do: update_in(answer, ["rate_limits", "extra_usage"], &Map.merge(&1, more))

    test "is each limit of it, with the model of one that is for a model alone" do
      assert ClaudeUsage.limits(recorded(@claude)) ==
               {:ok,
                [
                  %{minutes: 300, model: nil, used: 12, opens_at: 1_803_913_200, mark: :ok},
                  %{minutes: @week, model: nil, used: 41, opens_at: @thursday, mark: :ok},
                  %{
                    minutes: @week,
                    model: %{label: "Meadow", names: []},
                    used: 78,
                    opens_at: @thursday,
                    mark: :close
                  }
                ]}
    end

    # Its own word for a meter's colour, which moves at another share than Fermix's.
    test "is close where it marks the limit, and from three quarters where it does not" do
      read = fn severity, share ->
        [row(%{"severity" => severity, "percent" => share, "percent_precise" => share})]
        |> claude()
        |> ClaudeUsage.limits()
        |> marks()
      end

      assert read.("warning", 60) == [{60, :close}]
      assert read.("critical", 91) == [{91, :close}]
      assert read.("normal", 80) == [{80, :ok}]

      for none <- [nil, "a word of its own"] do
        assert read.(none, 74) == [{74, :ok}]
        assert read.(none, 75) == [{75, :close}]
      end
    end

    test "is used up at a full limit, unless extra usage carries on past it" do
      full =
        claude([row(%{"percent" => 100, "percent_precise" => 100, "severity" => "critical"})])

      used_up = [{100, :used_up}]
      assert full |> ClaudeUsage.limits() |> marks() == used_up

      on = paid(full, %{"is_enabled" => true})
      assert on |> ClaudeUsage.limits() |> marks() == [{100, :close}]
      spent = paid(on, %{"spend_limit_reached" => true})
      assert spent |> ClaudeUsage.limits() |> marks() == used_up

      none = put_in(full, ["rate_limits", "extra_usage"], nil)
      assert none |> ClaudeUsage.limits() |> marks() == used_up
    end

    # It rounds a share up, so the last of a limit reads 100 while it is still let through.
    test "is not used up before the last of it is" do
      nearly = %{"percent" => 100, "percent_precise" => 99.2, "severity" => "critical"}
      assert claude([row(nearly)]) |> ClaudeUsage.limits() |> marks() == [{100, :close}]
      unsaid = Map.delete(row(%{"percent" => 100}), "percent_precise")
      assert claude([unsaid]) |> ClaudeUsage.limits() |> marks() == [{100, :used_up}]
    end

    # A name that looks alike proves nothing: an ID does.
    test "says which model a limit counts for only by an ID of it" do
      said = %{"model" => %{"id" => "meadow-5-2", "display_name" => "Meadow"}, "surface" => nil}
      assert {:ok, [limit]} = [scoped(said)] |> claude() |> ClaudeUsage.limits()
      assert limit.model == %{label: "Meadow", names: ["meadow-5-2"]}
    end

    # It is a limit for another thing than a model, and the form has no place for it.
    test "leaves out a limit that is for no model" do
      surface = scoped(%{"model" => nil, "surface" => %{"display_name" => "Potting Bench"}})
      assert [row(%{}), surface] |> claude() |> ClaudeUsage.limits() |> marks() == [{41, :ok}]
    end

    test "is not read where a limit has a form that is not known" do
      wrong = [
        row(%{"kind" => "moonly_all"}),
        row(%{"group" => "moonly"}),
        row(%{"percent" => "41"}),
        row(%{"percent" => nil}),
        row(%{"resets_at" => "on Thursday"}),
        row(%{"scope" => %{"model" => nil, "surface" => nil}}),
        scoped(nil),
        scoped(%{"model" => %{"id" => nil, "display_name" => nil}, "surface" => nil}),
        scoped(%{"model" => %{"id" => 7, "display_name" => "Meadow"}, "surface" => nil}),
        Map.delete(row(%{}), "group"),
        "a limit"
      ]

      for one <- wrong,
          do:
            assert(
              ClaudeUsage.limits(claude([row(%{}), one])) == {:error, :unknown_form},
              inspect(one)
            )
    end

    test "is not read where it gives none" do
      whole = recorded(@claude)

      for none <- [
            %{whole | "rate_limits" => nil},
            put_in(whole, ["rate_limits", "limits"], nil),
            Map.delete(whole, "rate_limits"),
            %{},
            nil
          ],
          do: assert(ClaudeUsage.limits(none) == {:error, :unknown_form})

      assert ClaudeUsage.limits(claude([])) == {:ok, []}
    end
  end

  # What it says unasked in a turn: a part, so what the reader does not know of it is left out
  # and the rest is used.
  describe "Claude Code's note" do
    defp claude_note(more \\ %{}), do: Map.merge(recorded(@claude_note)["rate_limit_info"], more)

    # The note with its one window so.
    defp week(window, more \\ %{}) do
      said = claude_note(more)
      update_in(said, ["unifiedWindows", "seven_day"], &Map.merge(&1, window))
    end

    defp claude_marks(note), do: note |> ClaudeUsage.note() |> marks()

    test "is each window it names, for every model" do
      assert ClaudeUsage.note(claude_note()) ==
               [%{minutes: @week, model: nil, used: 62, opens_at: @thursday, mark: :ok}]

      session = %{"utilization" => 0.07, "status" => "allowed", "resetsAt" => @saturday}
      both = put_in(claude_note(), ["unifiedWindows", "five_hour"], session)

      assert ClaudeUsage.note(both) ==
               [
                 %{minutes: 300, model: nil, used: 7, opens_at: @saturday, mark: :ok},
                 %{minutes: @week, model: nil, used: 62, opens_at: @thursday, mark: :ok}
               ]
    end

    # As in what it answers: 40.6 is shown as 41.
    test "has each share of one as a share of 100, rounded up" do
      for {share, used} <- [{0, 0}, {0.406, 41}, {0.29, 29}, {0.57, 57}, {0.0001, 1}],
          do: assert([{^used, _mark}] = claude_marks(week(%{"utilization" => share})))
    end

    test "is close where it warns of the window, and from three quarters" do
      warned = week(%{"utilization" => 0.6, "status" => "allowed_warning"})
      assert claude_marks(warned) == [{60, :close}]

      for status <- ["allowed", "a word of its own", nil] do
        read = &claude_marks(week(%{"utilization" => &1, "status" => status}))
        assert read.(0.74) == [{74, :ok}]
        assert read.(0.75) == [{75, :close}]
        # The last of it is still let through.
        assert read.(0.992) == [{100, :close}]
      end
    end

    test "is used up at a full window that it does not go on past" do
      stopped = %{"status" => "rejected", "overageStatus" => "rejected"}

      for status <- ["rejected", "allowed", nil], share <- [1, 1.0, 1.08] do
        full = week(%{"utilization" => share, "status" => status}, stopped)
        assert claude_marks(full) == [{100, :used_up}]
      end

      # It says so of the window before the share is whole.
      early = week(%{"utilization" => 0.98, "status" => "rejected"}, stopped)
      assert claude_marks(early) == [{98, :used_up}]
      # Only the window that is full: the other one's time would be the wrong one.
      session = %{"utilization" => 0.2, "status" => "allowed", "resetsAt" => @saturday}
      both = put_in(early, ["unifiedWindows", "five_hour"], session)
      assert claude_marks(both) == [{20, :ok}, {98, :used_up}]
    end

    test "is close at a full window that it goes on past" do
      full = %{"utilization" => 1, "status" => "rejected"}
      stopped = %{"status" => "rejected"}

      for paid <- [
            %{"isUsingOverage" => true},
            %{"overageStatus" => "allowed"},
            %{"overageStatus" => "allowed_warning"}
          ],
          do: assert(claude_marks(week(full, Map.merge(stopped, paid))) == [{100, :close}])

      # It lets the turn through, whatever it says of the window.
      for status <- ~w(allowed allowed_warning),
          do: assert(claude_marks(week(full, %{"status" => status})) == [{100, :close}])
    end

    test "has no mark of a full window where it does not say whether it goes on" do
      full = %{"utilization" => 1, "status" => "rejected"}

      for status <- ["a word of its own", nil],
          do: assert(ClaudeUsage.note(week(full, %{"status" => status})) == [])
    end

    # A name for a model is no proof of which, and its scopes go by an ID nothing else names.
    test "is used without the parts that it does not know" do
      odd = [
        %{"utilization" => "0.4"},
        %{"utilization" => nil},
        %{"utilization" => -0.1},
        %{"resetsAt" => "Thursday"},
        "allowed",
        nil,
        []
      ]

      for window <- odd do
        whole = put_in(claude_note(), ["unifiedWindows", "five_hour"], window)
        assert [%{minutes: @week, used: 62}] = ClaudeUsage.note(whole), inspect(window)
      end

      named = %{"utilization" => 0.9, "status" => "allowed", "resetsAt" => @thursday}

      for name <- ["seven_day_meadow", "moonly"] do
        whole = put_in(claude_note(), ["unifiedWindows", name], named)
        assert [%{minutes: @week, model: nil, used: 62}] = ClaudeUsage.note(whole)
      end
    end

    # A session that no plan pays for has no windows.
    test "proves nothing where it has no window" do
      for none <- [
            %{},
            Map.delete(claude_note(), "unifiedWindows"),
            claude_note(%{"unifiedWindows" => nil}),
            claude_note(%{"unifiedWindows" => %{}}),
            claude_note(%{"unifiedWindows" => ["seven_day"]})
          ],
          do: assert(ClaudeUsage.note(none) == [])
    end
  end

  describe "Codex's answer" do
    defp codex(more, meter) do
      recorded(@codex)
      |> Map.merge(more)
      |> update_in(["rateLimitsByLimitId", "codex"], &Map.merge(&1, meter))
    end

    defp window(more),
      do: Map.merge(%{"usedPercent" => 18, "windowDurationMins" => 10_080}, more)

    @full %{"primary" => %{"usedPercent" => 100, "windowDurationMins" => 10_080}}
    @credits %{"credits" => %{"hasCredits" => true, "unlimited" => false, "balance" => "7.50"}}

    test "is each window of its plan, by the length it gives" do
      assert CodexUsage.limits(recorded(@codex)) ==
               {:ok, [%{minutes: @week, model: nil, used: 18, opens_at: @thursday, mark: :ok}]}

      two = %{
        "primary" => window(%{"windowDurationMins" => 300, "usedPercent" => 76}),
        "secondary" => window(%{"resetsAt" => @thursday})
      }

      assert CodexUsage.limits(codex(%{}, two)) ==
               {:ok,
                [
                  %{minutes: 300, model: nil, used: 76, opens_at: nil, mark: :close},
                  %{minutes: @week, model: nil, used: 18, opens_at: @thursday, mark: :ok}
                ]}
    end

    # Its own word goes before every number.
    test "is used up where Codex says that it will not go on" do
      read = fn more, meter ->
        codex(more, Map.merge(@full, meter)) |> CodexUsage.limits() |> marks()
      end

      stopped = %{"ordinaryUsageAllowed" => false}
      reached = %{"rateLimitReachedType" => "rate_limit_reached"}

      assert read.(stopped, reached) == [{100, :used_up}]
      assert read.(stopped, %{}) == [{100, :used_up}]
      assert read.(%{}, reached) == [{100, :used_up}]
      # It lets the owner go on, whatever the share says.
      assert read.(%{}, %{}) == [{100, :close}]
    end

    test "is close at a full limit that credits carry on past" do
      read = fn allowed, meter ->
        codex(%{"ordinaryUsageAllowed" => allowed}, Map.merge(@full, meter))
        |> CodexUsage.limits()
        |> marks()
      end

      for allowed <- [true, false, nil],
          do: assert(read.(allowed, @credits) == [{100, :close}])

      unlimited = %{"credits" => %{"hasCredits" => false, "unlimited" => true, "balance" => nil}}
      assert read.(false, unlimited) == [{100, :close}]
      # A limit on what may be spent ends that too.
      capped = Map.put(@credits, "spendControlReached", true)
      assert read.(false, capped) == [{100, :used_up}]
      assert read.(nil, %{"credits" => nil}) == [{100, :used_up}]
    end

    # Only the window that is full is used up: the other one's time would be the wrong one.
    test "names the window that is full and not the one beside it" do
      two = %{
        "primary" => window(%{"windowDurationMins" => 300, "usedPercent" => 100}),
        "secondary" => window(%{}),
        "rateLimitReachedType" => "rate_limit_reached"
      }

      assert codex(%{"ordinaryUsageAllowed" => false}, two) |> CodexUsage.limits() |> marks() ==
               [{100, :used_up}, {18, :ok}]
    end

    # That the plan's ordinary use is let through says nothing of a meter beside it.
    test "has the meter of one model beside the plan's, by the name Codex shows" do
      meter = fn more ->
        base = %{"limitId" => "codex_reed", "normalModelSlug" => "reed-3", "secondary" => nil}
        Map.merge(Map.merge(base, @full), more)
      end

      read = fn more ->
        recorded(@codex)
        |> put_in(["rateLimitsByLimitId", "codex_reed"], meter.(more))
        |> CodexUsage.limits()
      end

      assert {:ok, [%{model: nil, used: 18}, reed]} = read.(%{"limitName" => "Reed 3"})
      # The slug says whose name and efforts describe the meter, not which model it counts.
      assert reed == %{
               minutes: @week,
               model: %{label: "Reed 3", names: []},
               used: 100,
               opens_at: nil,
               mark: :used_up
             }

      # One that it gives no name is for something it does not say, and has no line.
      assert {:ok, [%{model: nil, used: 18}]} = read.(%{"limitName" => nil})
    end

    test "is not read where it has a form that is not known" do
      whole = recorded(@codex)

      for wrong <- [
            %{},
            nil,
            %{whole | "rateLimitsByLimitId" => nil},
            %{whole | "rateLimitsByLimitId" => []},
            put_in(whole, ["rateLimitsByLimitId", "codex"], nil),
            put_in(whole, ["rateLimitsByLimitId", "codex"], %{"windows" => []}),
            codex(%{}, %{"primary" => window(%{"windowDurationMins" => nil})}),
            codex(%{}, %{"primary" => window(%{"windowDurationMins" => 0})}),
            codex(%{}, %{"primary" => window(%{"usedPercent" => nil})}),
            codex(%{}, %{"primary" => window(%{"resetsAt" => "Thursday"})}),
            codex(%{}, %{"secondary" => "none"})
          ],
          do: assert(CodexUsage.limits(wrong) == {:error, :unknown_form}, inspect(wrong))
    end

    test "has no limit where the plan has no window" do
      assert CodexUsage.limits(codex(%{}, %{"primary" => nil})) == {:ok, []}
    end
  end

  # It is "sparse" in its schema's word: of one meter, and a member that is null is one it does
  # not say, not one that there is none of.
  describe "Codex's note" do
    defp codex_note(meter \\ %{}),
      do: update_in(recorded(@codex_note)["params"], ["rateLimits"], &Map.merge(&1, meter))

    defp codex_marks(meter), do: meter |> codex_note() |> CodexUsage.note() |> marks()

    test "is each window of the meter it names" do
      assert CodexUsage.note(codex_note()) ==
               [%{minutes: @week, model: nil, used: 76, opens_at: @thursday, mark: :close}]

      two = %{
        "primary" => window(%{"windowDurationMins" => 300, "usedPercent" => 74}),
        "secondary" => window(%{"resetsAt" => @thursday})
      }

      assert CodexUsage.note(codex_note(two)) ==
               [
                 %{minutes: 300, model: nil, used: 74, opens_at: nil, mark: :ok},
                 %{minutes: @week, model: nil, used: 18, opens_at: @thursday, mark: :ok}
               ]
    end

    test "is of the plan's own meter, or of the one with the name that Codex shows" do
      reed = codex_note(%{"limitId" => "codex_reed", "limitName" => "Reed 3"})
      assert [%{model: %{label: "Reed 3", names: []}, used: 76}] = CodexUsage.note(reed)

      for unsaid <- [%{"limitId" => "codex_reed"}, %{"limitId" => nil}, %{"limitId" => 7}],
          do: assert(CodexUsage.note(codex_note(unsaid)) == [])
    end

    test "is used up at a full window where it says what ends it, and close where credits go on" do
      full = &codex_marks(Map.merge(@full, &1))
      unsaid = %{"credits" => nil, "spendControlReached" => nil}

      assert full.(Map.put(unsaid, "rateLimitReachedType", "rate_limit_reached")) ==
               [{100, :used_up}]

      assert full.(%{unsaid | "spendControlReached" => true}) == [{100, :used_up}]
      assert full.(%{}) == [{100, :used_up}]
      assert full.(@credits) == [{100, :close}]
      assert full.(Map.put(@credits, "spendControlReached", true)) == [{100, :used_up}]
      # It says nothing of that, so nothing is known of the mark.
      assert full.(unsaid) == []
    end

    test "is used without the parts that it does not know" do
      odd = [
        window(%{"windowDurationMins" => nil}),
        window(%{"windowDurationMins" => 0}),
        window(%{"usedPercent" => nil}),
        window(%{"resetsAt" => "Thursday"}),
        "none",
        nil,
        []
      ]

      for window <- odd do
        assert codex_marks(%{"secondary" => window}) == [{76, :close}], inspect(window)
        assert codex_marks(%{"primary" => window, "secondary" => window(%{})}) == [{18, :ok}]
      end

      for none <- [%{}, %{"rateLimits" => nil}, %{"rateLimits" => []}, %{"rateLimits" => %{}}],
          do: assert(CodexUsage.note(none) == [])
    end
  end

  describe "Antigravity's answer" do
    defp bucket(more) do
      path = ["command", "data", "groups", Access.at(1), "buckets", Access.at(0)]
      update_in(recorded(@antigravity), path, &Map.merge(&1, more))
    end

    # It gives what is left, for a family of models and not for one.
    test "is the share used of each family, and used up where nothing is left" do
      assert AntigravityUsage.limits(recorded(@antigravity)) ==
               {:ok,
                [
                  %{
                    minutes: @week,
                    model: %{label: "Marble Models", names: []},
                    used: 100,
                    opens_at: @saturday,
                    mark: :used_up
                  },
                  %{
                    minutes: @week,
                    model: %{label: "Pebble Models", names: []},
                    used: 10,
                    opens_at: @saturday,
                    mark: :ok
                  }
                ]}
    end

    test "is close from three quarters used, and never used up while some is left" do
      shares = [{0.26, 74, :ok}, {0.25, 75, :close}, {0.07, 93, :close}, {0.004, 99, :close}]

      for {left, used, mark} <- shares do
        assert {:ok, [_, limit]} =
                 AntigravityUsage.limits(bucket(%{"remaining_fraction" => left}))

        assert {limit.used, limit.mark} == {used, mark}
      end
    end

    test "is not read where it has a form that is not known" do
      whole = recorded(@antigravity)
      groups = &put_in(whole, ["command", "data", "groups"], &1)

      for wrong <- [
            %{},
            nil,
            %{whole | "status" => "ERROR"},
            put_in(whole, ["command", "name"], "help"),
            groups.(nil),
            groups.(["Marble Models"]),
            groups.([%{"name" => "Marble Models"}]),
            bucket(%{"window" => "moonly"}),
            bucket(%{"remaining_fraction" => nil}),
            bucket(%{"remaining_fraction" => 1.2}),
            bucket(%{"remaining_fraction" => -0.1}),
            bucket(%{"reset_time" => "Saturday"})
          ],
          do: assert(AntigravityUsage.limits(wrong) == {:error, :unknown_form}, inspect(wrong))
    end
  end

  # An account, a plan's name, money, an ID of a limit and where the plan was used stand in
  # every fixture, beside what is read.
  describe "what is kept of an answer" do
    @private ["example.test", "account-invented", "invented-tier", "4321", "54321", "1234"] ++
               ["3.57", "9876", "XTS", "opaque-scope", "Potting", "Seed Shelf"]

    test "is the form, and nothing else the harness said" do
      for {fixture, read} <- @readers do
        whole = Jason.encode!(recorded(fixture))
        assert Enum.count(@private, &(whole =~ &1)) >= 4, fixture
        assert {:ok, [_ | _] = limits} = read.(recorded(fixture))
        told = limits |> Usage.read(@thursday) |> Usage.told(& &1)

        for kept <- [inspect(limits), Jason.encode!(told)],
            word <- @private,
            do: refute(kept =~ word, "#{fixture}: #{word}")

        assert Map.keys(told) -- [:state, :read_at, :limits] == []

        for line <- told.limits,
            do:
              assert(
                Map.keys(line) -- [:length, :model, :model_ids, :used, :opens_at, :mark] == []
              )
      end
    end
  end

  describe "what is kept of a note" do
    test "is the form too, and nothing else the harness said" do
      for {note, read} <- [
            {claude_note(), &ClaudeUsage.note/1},
            {codex_note(), &CodexUsage.note/1}
          ] do
        assert Enum.count(@private, &(Jason.encode!(note) =~ &1)) >= 2
        assert [limit] = read.(note)
        assert Usage.limit(limit) == limit
        for word <- @private, do: refute(inspect(limit) =~ word, word)
      end
    end

    # A note is read in the turn it came in, which nothing in it may end.
    test "is in the form whatever stands in any place of the note" do
      session = %{"utilization" => 1, "status" => "rejected", "resetsAt" => @saturday}
      claude = put_in(claude_note(), ["unifiedWindows", "five_hour"], session)
      codex = codex_note(Map.put(@full, "secondary", window(%{"resetsAt" => @thursday})))

      for {note, read} <- [{claude, &ClaudeUsage.note/1}, {codex, &CodexUsage.note/1}],
          spoiled <- spoiled(note),
          limit <- read.(spoiled),
          do: assert(Usage.limit(limit) == limit)
    end

    # The note with each of its members, at any depth, as something else.
    defp spoiled(%{} = note) do
      for {name, value} <- note,
          other <- [nil, true, -1, 0, 7, 2.5, "", "words", [], [1], %{}] ++ spoiled(value),
          do: Map.put(note, name, other)
    end

    defp spoiled(_leaf), do: []
  end

  describe "the question" do
    setup do
      home = SafeRm.make_tmp_dir!("harness-usage")
      on_exit(fn -> SafeRm.rm_rf!(home) end)

      opts = [
        worker: start_supervised!({WorkerManager, name: nil}),
        home: home,
        user: "fixture",
        path: "/bin:/usr/bin",
        find_executable: fn name ->
          file = Path.join(home, name)
          if File.exists?(file), do: file
        end,
        codex_home: Path.join(home, "codex-state"),
        claude_config_dir: Path.join(home, "claude-state")
      ]

      %{home: home, opts: opts}
    end

    # A program that answers as the real one does, and writes down what it was started with
    # and what it heard.
    defp program(ctx, name, script) do
      file = Path.join(ctx.home, name)
      heard = ~S(#!/bin/sh) <> "\nset -eu\necho \"$*\" > \"$HOME/started\"\n"
      File.write!(file, heard <> script)
      File.chmod!(file, 0o700)
    end

    defp answers(ctx, fixture),
      do: File.write!(Path.join(ctx.home, "answer"), Jason.encode!(recorded(fixture)))

    defp said(ctx, file), do: File.read!(Path.join(ctx.home, file))

    # The environment a program wrote down, by name.
    defp environment(ctx) do
      for line <- ctx |> said("environment") |> String.split("\n", trim: true),
          [name, value] <- [String.split(line, "=", parts: 2)],
          into: %{},
          do: {name, value}
    end

    test "is Claude Code's own request, with no message and none of the owner's hooks", ctx do
      answers(ctx, @claude)

      program(ctx, "claude", ~S"""
      while IFS= read -r line; do
        printf '%s\n' "$line" >> "$HOME/heard"
        id=$(printf '%s' "$line" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
        case "$line" in
          *'"subtype":"initialize"'*) body='{"models":[]}' ;;
          *'"subtype":"get_usage"'*) body=$(cat "$HOME/answer") ;;
        esac
        printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":%s}}\n' "$id" "$body"
      done
      """)

      assert Host.usage("claude", ctx.opts) == ClaudeUsage.limits(recorded(@claude))
      asked = ctx |> said("heard") |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
      assert Enum.map(asked, & &1["type"]) == ["control_request", "control_request"]
      assert Enum.map(asked, & &1["request"]["subtype"]) == ["initialize", "get_usage"]
      started = said(ctx, "started")
      assert started =~ "--no-session-persistence" and started =~ "--strict-mcp-config"
      assert started =~ ~s("disableAllHooks":true)
    end

    test "is Codex's own request", ctx do
      answers(ctx, @codex)

      program(ctx, "codex", ~S"""
      while IFS= read -r line; do
        printf '%s\n' "$line" >> "$HOME/heard"
        id=$(printf '%s\n' "$line" | sed -n 's/^.*"id":\([0-9][0-9]*\).*$/\1/p')
        case "$line" in
          *'"method":"initialized"'*) continue ;;
          *'"method":"initialize"'*) body='{}' ;;
          *'"method":"account/rateLimits/read"'*) body=$(tr -d '\n' < "$HOME/answer") ;;
        esac
        printf '{"id":%s,"result":%s}\n' "$id" "$body"
      done
      """)

      assert Host.usage("codex", ctx.opts) == CodexUsage.limits(recorded(@codex))
      assert said(ctx, "started") =~ "app-server"
      asked = ctx |> said("heard") |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

      assert Enum.map(asked, & &1["method"]) ==
               ["initialize", "initialized", "account/rateLimits/read"]
    end

    test "is Antigravity's own command", ctx do
      answers(ctx, @antigravity)
      program(ctx, "agy", ~S(cat "$HOME/answer"))

      {:ok, limits} = AntigravityUsage.limits(recorded(@antigravity))
      assert Host.usage("antigravity", ctx.opts) == {:ok, {:labels_cover_all, limits}}
      assert said(ctx, "started") == "usage --json\n"
    end

    # Asked each minute, it would otherwise put a new Antigravity in place of the owner's.
    test "tells Antigravity not to update itself", ctx do
      answers(ctx, @antigravity)
      program(ctx, "agy", ~S(env > "$HOME/environment"; cat "$HOME/answer"))
      assert {:ok, {:labels_cover_all, [_ | _]}} = Host.usage("antigravity", ctx.opts)

      env = environment(ctx)
      assert env["AGY_CLI_DISABLE_AUTO_UPDATE"] == "true"
      assert {env["HOME"], env["PATH"], env["USER"]} == {ctx.home, "/bin:/usr/bin", "fixture"}
    end

    test "is alone in that: the check of its sign-in says nothing of updates", ctx do
      program(ctx, "agy", ~S"""
      env > "$HOME/environment"
      echo 'Signed in as gardener@example.test (Google OAuth).'
      """)

      assert {:ok, %{email: "gardener@example.test"}} =
               AntigravityAccount.ask(Path.join(ctx.home, "agy"), ctx.opts)

      assert said(ctx, "started") == "login --status\n"
      env = environment(ctx)
      assert env["HOME"] == ctx.home
      refute Map.has_key?(env, "AGY_CLI_DISABLE_AUTO_UPDATE")
    end

    test "has no answer where the program refuses it, and says at which step", ctx do
      program(ctx, "agy", "echo 'not signed in as gardener@example.test' >&2; exit 1")
      assert Host.usage("antigravity", ctx.opts) == {:error, {"usage", :unreadable_answer}}

      program(ctx, "agy", "echo 'Here is your usage.'")
      assert Host.usage("antigravity", ctx.opts) == {:error, {"usage", :unreadable_answer}}

      program(ctx, "codex", ~S"""
      while IFS= read -r line; do
        id=$(printf '%s\n' "$line" | sed -n 's/^.*"id":\([0-9][0-9]*\).*$/\1/p')
        case "$line" in
          *'"method":"initialized"'*) continue ;;
          *'"method":"initialize"'*) printf '{"id":%s,"result":{}}\n' "$id" ;;
          *) printf '{"id":%s,"error":{"code":-32600,"message":"no plan of gardener"}}\n' "$id" ;;
        esac
      done
      """)

      assert Host.usage("codex", ctx.opts) ==
               {:error, {"account/rateLimits/read", :rpc_rejected}}

      program(ctx, "claude", "exit 1")
      assert Host.usage("claude", ctx.opts) == {:error, {"initialize", :cli_exited}}
    end

    test "is not asked with no program, or where the owner runs nothing", ctx do
      for vendor <- ~w(claude codex antigravity) do
        assert Host.usage(vendor, ctx.opts) == {:error, {"program", :cli_unavailable}}

        managed = Keyword.put(ctx.opts, :deployment, :managed)
        assert Host.usage(vendor, managed) == {:error, {"program", :not_permitted}}
      end
    end
  end
end
