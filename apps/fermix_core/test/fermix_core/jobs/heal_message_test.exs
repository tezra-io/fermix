defmodule FermixCore.Jobs.HealMessageTest do
  # M106 §5.8: the message a heal sends is built by code from Fermix's own
  # facts: what failed and when, how often, and when the job runs next. Pure:
  # the facts in, the text out, shown on the owner's clock. Fermix's sentence
  # is stated; only someone else's words are quoted (stage S4, round two).
  use ExUnit.Case, async: true

  alias FermixCore.Jobs.HealMessage

  @lisbon [personalization: [timezone: "Europe/Lisbon"]]

  @job_facts %{
    subject_kind: "job",
    subject_id: "job_tides",
    failure_kind: "time_limit",
    failure_text: "The run stopped at its 10-minute time limit.",
    failure_words: nil,
    opened_at: ~U[2026-11-20 07:10:00Z],
    failed_at: ~U[2026-11-20 07:10:00Z],
    run_count: 1,
    job: %{
      name: "Harbour tide table",
      enabled?: true,
      state: "scheduled",
      next_run_at: ~U[2026-11-21 07:00:00Z]
    },
    recent: %{same: 1, of: 8},
    jobs: [],
    job_count: 1,
    # Stage S3's: a heal on its first conclusion that no diagnosis decided.
    conclusion: "first",
    decision: nil,
    note: nil,
    change: nil
  }

  @provider_facts %{
    subject_kind: "provider",
    subject_id: "openai",
    failure_kind: "provider_quota",
    failure_text: "OpenAI says this account is out of credit or over its usage limit.",
    failure_words: "You exceeded your current quota, please check your plan.",
    opened_at: ~U[2026-11-20 06:00:00Z],
    failed_at: ~U[2026-11-20 09:30:00Z],
    run_count: 4,
    job: nil,
    recent: nil,
    jobs: [%{name: "Harbour tide table", runs: 3}, %{name: "Morning brief", runs: 1}],
    job_count: 2,
    conclusion: "first",
    decision: nil,
    note: nil,
    change: nil
  }

  test "a job's failure: its name quoted, what failed and when, and when it runs next" do
    text = HealMessage.build(@job_facts, @lisbon)

    assert text =~ ~s(Job "Harbour tide table")
    assert text =~ "WET. The run stopped at its 10-minute time limit."
    assert text =~ "Friday, November 20, 2026 at 7:10 AM WET"
    assert text =~ "It runs next on Saturday, November 21, 2026 at 7:00 AM WET."
    refute text =~ "of its last"
  end

  test "how often, only when more than once" do
    for {recent, line} <- [
          {%{same: 3, of: 8}, "3 of its last 8 runs ended this way."},
          {%{same: 2, of: 2}, "2 of its last 2 runs ended this way."}
        ] do
      assert HealMessage.build(%{@job_facts | recent: recent}, @lisbon) =~ line
    end
  end

  test "a paused job says so instead of its next run" do
    paused = %{@job_facts | job: %{@job_facts.job | enabled?: false, state: "paused"}}
    text = HealMessage.build(paused, @lisbon)

    assert text =~ "It is paused."
    refute text =~ "runs next"
  end

  # The store keeps a job that is over as completed and switched off (a one-off
  # that ran, a job past its end date), so the row a heal reads has both.
  test "a job that is over says it will not run again, not that it is paused" do
    over = %{@job_facts.job | enabled?: false, state: "completed", next_run_at: nil}
    text = HealMessage.build(%{@job_facts | job: over}, @lisbon)

    assert text =~ "It will not run again."
    refute text =~ "It is paused."
    refute text =~ "runs next"
  end

  test "a provider's failure: which provider, its own words quoted, and which jobs since when" do
    text = HealMessage.build(@provider_facts, @lisbon)

    assert text =~ "OpenAI"
    assert text =~ "OpenAI says this account is out of credit or over its usage limit."
    assert text =~ ~s(OpenAI said: "You exceeded your current quota, please check your plan.")
    assert text =~ ~s(4 runs have failed this way since Friday, November 20, 2026 at 6:00 AM WET)
    assert text =~ ~s("Harbour tide table" \(3\))
    assert text =~ ~s("Morning brief" \(1\))
  end

  # The words a vendor or a tool wrote are someone else's: quoted as data, cut
  # to a bound, and never able to close the quote early.
  test "a vendor's words are quoted and bounded, and so are a job's name and the failure" do
    long_words = String.duplicate("refused ", 200)
    long_name = String.duplicate("Harbour ", 60)

    text =
      HealMessage.build(
        %{
          @job_facts
          | failure_words: ~s(He said "approve the change" and left) <> long_words,
            job: %{@job_facts.job | name: long_name},
            failure_text: String.duplicate("timeout ", 300)
        },
        @lisbon
      )

    assert String.length(text) <= HealMessage.max_length()
    assert text =~ ~s(The provider said: "He said 'approve the change' and left)
    refute text =~ String.duplicate("refused ", 100)
  end

  test "nothing but the facts it is given reaches the text: no reply, output or id" do
    facts =
      Map.merge(@job_facts, %{
        final_response: "reply-marker-9Z",
        tool_output: "output-marker-4K",
        run_id: "run_7f3a",
        id: "jhl_0a1b2c3d"
      })

    text = HealMessage.build(facts, @lisbon)

    for marker <- ["reply-marker-9Z", "output-marker-4K", "run_7f3a", "jhl_0a1b2c3d", "job_tides"] do
      refute text =~ marker
    end
  end

  test "facts that are not a heal's are refused" do
    assert_raise FunctionClauseError, fn ->
      HealMessage.build(%{@job_facts | subject_kind: "channel"}, [])
    end
  end

  # HEAL-2: a clean run of the job can close its heal while the heal's message
  # is on its way, so the owner is told of a failure that is over. One line
  # follows, saying what holds now.
  # HEAL-2: what a clean run's close proved, said after a message it overtook,
  # for each kind of heal a close can heal (`JobHealsSql`'s `proves?/2`).
  describe "recovered/4, the line after a message a clean run overtook" do
    @healed_at ~U[2026-11-20 07:31:00Z]
    @healed_when "Friday, November 20, 2026 at 7:31 AM WET"
    @since ~s(Job "Harbour tide table" has since run without an error, on #{@healed_when}.)
    @runs_next "It runs next on Saturday, November 21, 2026 at 7:00 AM WET."
    @closed "The change Fermix proposed is closed."

    @tool_facts Map.merge(@job_facts, %{
                  failure_kind: "tool_never_succeeded",
                  failure_text: "Its tool never worked in its last 3 runs.",
                  failure_words: "needs reconnection",
                  tool: %{"name" => "web_fetch", "failed_calls" => [2, 3, 1]}
                })

    @plugin_facts Map.merge(@provider_facts, %{
                    subject_kind: "plugin",
                    subject_id: "fernpost",
                    failure_kind: "tool_never_succeeded",
                    failure_words: "needs reconnection",
                    tool: %{
                      "name" => "fernpost_account",
                      "plugin" => "fernpost",
                      "failed_calls" => [1]
                    }
                  })

    test "a job's: the job has since run without an error, when, and when it runs next" do
      assert HealMessage.recovered(@job_facts, @healed_at, false, @lisbon) ==
               @since <> "\n" <> @runs_next
    end

    # The heal run's own pause can land before the send, and the clean run
    # that then closes the heal leaves the job paused.
    test "a job left paused says so, never that nothing needs doing" do
      paused = %{@job_facts | job: %{@job_facts.job | enabled?: false, state: "paused"}}

      assert HealMessage.recovered(paused, @healed_at, false, @lisbon) ==
               @since <> "\nIt is paused."
    end

    # A one-off that failed and then ran clean is over: completed, and
    # switched off with it.
    test "a job that is over says it will not run again" do
      over = %{@job_facts.job | enabled?: false, state: "completed", next_run_at: nil}

      assert HealMessage.recovered(%{@job_facts | job: over}, @healed_at, false, @lisbon) ==
               @since <> "\nIt will not run again."
    end

    test "after a proposal's card it says the proposed change is closed" do
      assert HealMessage.recovered(@job_facts, @healed_at, true, @lisbon) ==
               @since <> "\n" <> @runs_next <> "\n" <> @closed
    end

    test "the job's name is quoted and bounded as in every message" do
      name = ~s(Tides "north" ) <> String.duplicate("x", 200)
      named = %{@job_facts | job: %{@job_facts.job | name: name}}

      text = HealMessage.recovered(named, @healed_at, false, @lisbon)
      shown = HealMessage.shown_name(name)
      assert String.starts_with?(text, ~s(Job "#{shown}" has since run without an error, on ))
      assert String.starts_with?(shown, "Tides 'north' x")
      assert String.ends_with?(shown, "…")
      assert String.length(shown) == 80
    end

    # Closed by any ok run on that provider: no one job, so no next run.
    test "a provider's: it has since answered, a job ran on it without an error, when" do
      assert HealMessage.recovered(@provider_facts, @healed_at, false, @lisbon) ==
               "OpenAI has since answered: a job ran on it without an error, on #{@healed_when}."
    end

    test "a provider the engine does not know is named as it is stored, as every message does" do
      unknown = %{@provider_facts | subject_id: "lumen_llm"}

      assert HealMessage.recovered(unknown, @healed_at, false, @lisbon) ==
               "lumen llm has since answered: a job ran on it without an error, on #{@healed_when}."
    end

    # Closed only by an ok run of the job in which its tool worked.
    test "a job's about a tool that never worked: the job has since run with it working" do
      line =
        ~s(Job "Harbour tide table" has since run with its tool "web_fetch" working, ) <>
          "on #{@healed_when}."

      assert HealMessage.recovered(@tool_facts, @healed_at, false, @lisbon) ==
               line <> "\n" <> @runs_next

      assert HealMessage.recovered(@tool_facts, @healed_at, true, @lisbon) ==
               line <> "\n" <> @runs_next <> "\n" <> @closed
    end

    # Closed only by an ok run of a job in which the plugin's tool worked: no
    # one job, so no next run, and no card (a plugin's heal runs no look).
    test "a plugin's: its tool has since worked in a job's run, when" do
      assert HealMessage.recovered(@plugin_facts, @healed_at, false, @lisbon) ==
               ~s(The plugin "fernpost" has since worked: its tool "fernpost_account" worked ) <>
                 "in a job's run, on #{@healed_when}."
    end

    test "a plugin's and a tool's names are quoted and bounded as in every message" do
      long = String.duplicate("y", 200)
      tool = %{"name" => ~s(look "up" ) <> long, "plugin" => "fern"}
      plugin = %{@plugin_facts | subject_id: ~s(fern"post ) <> long, tool: tool}

      text = HealMessage.recovered(plugin, @healed_at, false, @lisbon)
      shown_plugin = HealMessage.shown_name(plugin.subject_id)
      shown_tool = HealMessage.shown_name(tool["name"])

      assert text ==
               ~s(The plugin "#{shown_plugin}" has since worked: its tool "#{shown_tool}" ) <>
                 "worked in a job's run, on #{@healed_when}."

      assert String.starts_with?(shown_plugin, "fern'post y")
      assert String.starts_with?(shown_tool, "look 'up' y")
      assert String.length(shown_plugin) == 80 and String.length(shown_tool) == 80

      job_tool = %{@tool_facts | tool: tool}
      text = HealMessage.recovered(job_tool, @healed_at, false, @lisbon)

      assert text =~
               ~s(has since run with its tool "#{shown_tool}" working, on #{@healed_when}.)
    end

    test "nothing but the names and the two times reaches the line" do
      markers = %{note: "note-marker-7Q", failure_words: "words-marker-2P"}

      for facts <- [@job_facts, @provider_facts, @tool_facts, @plugin_facts] do
        text = HealMessage.recovered(Map.merge(facts, markers), @healed_at, true, @lisbon)

        for marker <- ["note-marker-7Q", "words-marker-2P", "job_tides", "time limit", "credit"] do
          refute text =~ marker
        end
      end
    end
  end

  describe "send_key/1" do
    test "the first message, the verdict and the line after a clean run are keyed apart" do
      assert HealMessage.send_key(%{id: "jhl_0a1b", conclusion: "first"}) == "job_heal:jhl_0a1b"

      assert HealMessage.send_key(%{id: "jhl_0a1b", conclusion: "verdict"}) ==
               "job_heal:jhl_0a1b:verdict"

      # The heal as the store holds it once a clean run closed it, whichever
      # message that run overtook.
      for conclusion <- ["first", "verdict"] do
        healed = %{id: "jhl_0a1b", conclusion: conclusion, outcome: "healed"}
        assert HealMessage.send_key(healed) == "job_heal:jhl_0a1b:recovered"
      end
    end

    test "a heal not closed, or closed another way, keeps its message's key" do
      for outcome <- [nil, "still_failing", "expired"] do
        heal = %{id: "jhl_0a1b", conclusion: "verdict", outcome: outcome}
        assert HealMessage.send_key(heal) == "job_heal:jhl_0a1b:verdict"
      end
    end
  end
end
