defmodule FermixCore.Coding.UsageCheckTest do
  @moduledoc """
  When a harness is asked what is left of its plan, and who is told
  (`FermixCore.Coding.Executor.UsageCheck`). The clock is the test's own, and the harness
  answers only once the test lets it where that matters.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixCore.Coding.Usage

  @key {"home", "main", "claude"}
  @start 1_800_000_000

  setup do
    tasks = start_supervised!(Task.Supervisor)
    clock = start_supervised!({Agent, fn -> @start end}, id: :clock)
    now = fn -> Agent.get(clock, & &1) end
    server = start_supervised!({UsageCheck, name: nil, task_supervisor: tasks, now: now})
    :ok = :sys.install(server, {&reported/3, self()})
    registry = :"usage_check_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, "home", "main"}, :desktop)
    answer = start_supervised!({Agent, fn -> {:ok, [week(40)]} end}, id: :answer)
    test = self()

    ask = fn vendor, _vendor_opts ->
      send(test, {:question, vendor})
      Agent.get(answer, & &1)
    end

    %{
      server: server,
      clock: clock,
      answer: answer,
      opts: [usage_check: server, ask_usage: ask, registry: registry]
    }
  end

  # The server's own word that it is done with a message nobody waits on, such as the end
  # of a question.
  defp reported(test, {:noreply, _state}, _name), do: send(test, :taken_in) && test
  defp reported(test, _event, _name), do: test

  defp week(used, more \\ %{}),
    do: Map.merge(%{minutes: 10_080, model: nil, used: used, opens_at: @start, mark: :ok}, more)

  defp plan(id), do: %{ready: true, state: :ready, billing: :subscription, account_id: id}
  defp set(agent, value), do: Agent.update(agent, fn _ -> value end)

  # What moves the clock has first heard that the server is done with all it was sent.
  defp later(ctx, seconds) do
    _state = :sys.get_state(ctx.server)
    Agent.update(ctx.clock, &(&1 + seconds))
  end

  # Whose computer is asked, as the scope of its app says it.
  defp scope(ctx, {home, owner, _vendor} \\ @key),
    do: %{home: home, owner: owner, executor_id: "lab", opts: ctx.opts}

  # What a view is given, with that account found for it.
  defp shown(ctx, found \\ plan("work"), key \\ @key),
    do: UsageCheck.shown(key, found, [], scope(ctx, key))

  defp beside(ctx, check \\ fn -> plan("work") end, key \\ @key),
    do: key |> UsageCheck.beside([], scope(ctx, key), check) |> tap(fn _ -> done(ctx) end)

  # What an app is told of `limits`, read at that time.
  defp drawn(limits, at \\ @start), do: Usage.told(Usage.read(limits, at))

  # A refresh whose account check ends only once the test lets it, with what the test found.
  defp checking(ctx) do
    test = self()

    refresh =
      Task.async(fn ->
        beside(ctx, fn ->
          send(test, {:checking, self()})
          assert_receive {:checked, found}, 10_000
          found
        end)
      end)

    assert_receive {:checking, checker}
    {refresh, checker}
  end

  # An answer is held, and it is more than a minute old.
  defp stale(ctx) do
    assert {_, %{limits: [%{used: 40}]}} = beside(ctx)
    assert_received {:question, _}
    later(ctx, 61)
  end

  defp again(ctx, check \\ fn -> plan("work") end),
    do: @key |> UsageCheck.again([], scope(ctx), check) |> tap(fn _ -> done(ctx) end)

  # A refresh has its answer before the server has told the apps of it.
  defp done(ctx), do: :sys.get_state(ctx.server)

  # A harness that answers each question only once the test lets it.
  defp held(ctx) do
    test = self()

    ask = fn _vendor, _vendor_opts ->
      send(test, {:asking, self()})

      receive do
        {:answer, answer} -> answer
        :crash -> raise "no answer"
      after
        10_000 -> raise "the test never answered the question"
      end
    end

    put_in(ctx.opts[:ask_usage], ask)
  end

  defp under_way(ctx) do
    questions = Map.values(:sys.get_state(ctx.server).questions)
    Enum.count(questions, &is_nil(&1.usage))
  end

  # The question `asked` is answered, and the answer is taken in.
  defp ended(ctx, asked, word) do
    running = under_way(ctx)
    send(asked, word)
    down_to(ctx, running - 1)
  end

  defp settled(ctx), do: down_to(ctx, 0)

  # What the server said so far is read, so the next word of it is of what comes now.
  defp heard do
    receive do
      :taken_in -> heard()
    after
      0 -> :ok
    end
  end

  # The questions that began, as far as the test has heard.
  defp asking do
    receive do
      {:asking, asked} -> [asked | asking()]
    after
      0 -> []
    end
  end

  defp down_to(ctx, left) do
    if under_way(ctx) > left do
      assert_receive :taken_in
      down_to(ctx, left)
    end
  end

  describe "a view" do
    test "is answered at once, and asks behind it when nothing is held", ctx do
      assert shown(ctx) == nil
      settled(ctx)
      assert_received {:question, "claude"}
      told = drawn([week(40)])
      assert_received {:coding_usage, "lab", "claude", ^told}
      assert shown(ctx) == %{state: :read, read_at: @start, limits: [week(40)]}
      refute_received {:question, _}
    end

    test "served twice within a minute asks once, and after it once more", ctx do
      assert shown(ctx) == nil
      settled(ctx)
      assert_received {:question, _}

      later(ctx, 60)
      assert %{read_at: @start} = shown(ctx)
      refute_received {:question, _}
      assert under_way(ctx) == 0

      later(ctx, 1)
      assert %{read_at: @start} = shown(ctx)
      settled(ctx)
      assert_received {:question, _}
      assert %{read_at: at} = shown(ctx)
      assert at == @start + 61
      refute_received {:question, _}
    end

    test "is what asks: with none, nothing is asked however far the clock moves", ctx do
      assert shown(ctx) == nil
      settled(ctx)
      assert_received {:question, _}

      # Nothing wakes the server: it has no timer, and it stays as it was.
      before = :sys.get_state(ctx.server)
      for seconds <- [61, 3_600, 7 * 86_400], do: later(ctx, seconds)
      assert :sys.get_state(ctx.server) == before
      refute_received {:question, _}
    end

    test "asks one question however many there are", ctx do
      slow = held(ctx)
      for _view <- 1..4, do: assert(shown(slow) == nil)
      assert_receive {:asking, asked}
      assert under_way(ctx) == 1
      ended(ctx, asked, {:answer, {:ok, [week(40)]}})
      refute_received {:asking, _}
      assert_received {:coding_usage, _, _, _}
      refute_received {:coding_usage, _, _, _}
    end

    # A clock that was set back leaves an answer from the future, which is no fresher.
    test "asks again when the clock went back", ctx do
      shown(ctx)
      settled(ctx)
      assert_received {:question, _}
      later(ctx, -5)
      assert %{read_at: @start} = shown(ctx)
      settled(ctx)
      assert_received {:question, _}
    end
  end

  describe "the apps are told" do
    # An answer is held, and they were told of it.
    setup ctx do
      assert shown(ctx) == nil
      settled(ctx)
      assert_received {:question, _}
      assert_received {:coding_usage, _, _, _}
      :ok
    end

    test "only when what they draw differs, and not for a newer time alone", ctx do
      later(ctx, 61)
      assert %{read_at: @start} = shown(ctx)
      settled(ctx)
      assert %{read_at: at} = shown(ctx)
      assert at == @start + 61
      refute_received {:coding_usage, _, _, _}

      later(ctx, 61)
      set(ctx.answer, {:ok, [week(80, %{mark: :close})]})
      assert %{limits: [%{used: 40}]} = shown(ctx)
      settled(ctx)
      told = drawn([week(80, %{mark: :close})], @start + 122)
      assert_received {:coding_usage, "lab", "claude", ^told}
      refute_received {:coding_usage, _, _, _}
    end

    # Each app that was told reads again, and that asks nothing and tells nobody.
    test "so one question never brings a second", ctx do
      later(ctx, 61)
      set(ctx.answer, {:ok, [week(80)]})
      shown(ctx)
      settled(ctx)
      assert_received {:question, _}
      assert_received {:coding_usage, _, _, %{limits: [%{used: 80}]}}
      for _app <- 1..2, do: assert(%{limits: [%{used: 80}]} = shown(ctx))
      assert under_way(ctx) == 0
      refute_received {:question, _}
      refute_received {:coding_usage, _, _, _}
    end

    test "of what a refresh brought too", ctx do
      later(ctx, 61)
      set(ctx.answer, {:ok, [week(99)]})
      assert {_found, %{limits: [%{used: 99}]}} = beside(ctx)
      assert_received {:coding_usage, _, _, %{limits: [%{used: 99}]}}
      refute_received {:coding_usage, _, _, _}
    end

    # A sign-out drops it, and nothing is drawn in its place.
    test "once that nothing is held any more", ctx do
      for _twice <- 1..2, do: :ok = UsageCheck.forget(@key, ctx.opts)
      done(ctx)
      assert_received {:coding_usage, "lab", "claude", nil}
      refute_received {:coding_usage, _, _, _}

      assert {_, nil} = beside(ctx, fn -> %{ready: false, state: :signed_out} end)
      refute_received {:coding_usage, _, _, _}
      refute_received {:question, _}
    end

    # It is of a plan, and never of a folder's choices.
    test "by a word of its own, and never to read their choices again", ctx do
      later(ctx, 61)
      set(ctx.answer, {:ok, [week(99)]})
      beside(ctx)
      :ok = UsageCheck.forget(@key, ctx.opts)
      done(ctx)
      refute_received {:coding_options, _, _, _}
    end
  end

  describe "a refresh" do
    # The account check waits here for the question to have begun, and the question for the
    # check to have ended: neither could if one came after the other.
    test "asks beside its account check where an old answer is held", ctx do
      stale(ctx)
      slow = held(ctx)
      {refresh, checker} = checking(slow)
      assert_receive {:asking, asked}
      send(checker, {:checked, plan("work")})
      send(asked, {:answer, {:ok, [week(50)]}})

      assert Task.await(refresh, 10_000) ==
               {plan("work"), %{state: :read, read_at: @start + 61, limits: [week(50)]}}

      refute_received {:asking, _}
    end

    # Nothing says yet that it has a plan.
    test "with none held asks once its check has found a plan, and waits for the answer", ctx do
      slow = held(ctx)
      {refresh, checker} = checking(slow)
      assert under_way(ctx) == 0
      send(checker, {:checked, plan("work")})
      assert_receive {:asking, asked}
      await_waiting(ctx)
      ended(ctx, asked, {:answer, {:ok, [week(40)]}})

      assert Task.await(refresh, 10_000) ==
               {plan("work"), %{state: :read, read_at: @start, limits: [week(40)]}}

      refute_received {:asking, _}
    end

    test "with none held is one question, however many refresh", ctx do
      slow = held(ctx)
      refreshes = for _ <- 1..3, do: checking(slow)
      for {_, checker} <- refreshes, do: send(checker, {:checked, plan("work")})
      assert_receive {:asking, asked}
      await_waiting(ctx, 3)
      ended(ctx, asked, {:answer, {:ok, [week(40)]}})

      for {refresh, _} <- refreshes,
          do: assert({_, %{limits: [%{used: 40}]}} = Task.await(refresh, 10_000))

      refute_received {:asking, _}
    end

    # The time told, and the minute, are of the answer, however long the check took after it.
    test "has the time its harness answered, and not the time its check ended", ctx do
      stale(ctx)
      slow = held(ctx)
      {refresh, checker} = checking(slow)
      assert_receive {:asking, asked}
      ended(ctx, asked, {:answer, {:ok, [week(50)]}})
      later(ctx, 40)
      send(checker, {:checked, plan("work")})
      assert {_, %{read_at: at}} = Task.await(refresh, 10_000)
      assert at == @start + 61

      later(ctx, 20)
      assert {_, %{read_at: ^at}} = beside(ctx)
      refute_received {:question, _}
      later(ctx, 1)
      assert {_, %{read_at: later}} = beside(ctx)
      assert later == at + 61
      assert_received {:question, _}
    end

    test "takes what is held for a minute, and asks nothing", ctx do
      assert {_, %{read_at: @start}} = beside(ctx)
      assert_received {:question, _}
      later(ctx, 60)
      assert {_, %{read_at: @start}} = beside(ctx)
      refute_received {:question, _}
      later(ctx, 1)
      assert {_, %{read_at: at}} = beside(ctx)
      assert at == @start + 61
      assert_received {:question, _}
    end

    test "has no numbers of an account that is not signed in, or that has no plan", ctx do
      for found <- no_plan() do
        stale(ctx)
        assert {^found, nil} = beside(ctx, fn -> found end)
        assert %{held: held, questions: questions} = :sys.get_state(ctx.server)
        assert {held, questions} == {%{}, %{}}
      end
    end

    # A question would be seen as the check runs, or after it.
    test "never asks a harness with nobody signed in, or billed by use", ctx do
      for found <- no_plan(), seconds <- [0, 1, 61, 3_600, 7 * 86_400] do
        later(ctx, seconds)

        check = fn ->
          assert :sys.get_state(ctx.server).questions == %{}
          found
        end

        assert {^found, nil} = beside(ctx, check)
        assert {^found, nil} = again(ctx, check)
        assert shown(ctx, found) == nil
        assert :sys.get_state(ctx.server).questions == %{}
      end

      refute_received {:question, _}
    end

    test "joins the question of a view, and a view the question of a refresh", ctx do
      slow = held(ctx)
      assert shown(slow) == nil
      assert_receive {:asking, asked}
      refresh = Task.async(fn -> beside(slow) end)
      await_waiting(ctx)
      ended(ctx, asked, {:answer, {:ok, [week(40)]}})
      assert {_, %{limits: [%{used: 40}]}} = Task.await(refresh, 10_000)
      assert_received {:coding_usage, _, _, %{limits: [%{used: 40}]}}

      later(ctx, 61)
      {refresh, checker} = checking(slow)
      assert_receive {:asking, asked}
      assert %{limits: [%{used: 40}]} = shown(slow)
      ended(ctx, asked, {:answer, {:ok, [week(70)]}})
      # Whose numbers they are is not known before the check has ended.
      refute_received {:coding_usage, _, _, _}
      assert %{limits: [%{used: 40}]} = shown(slow)
      refute_received {:asking, _}

      send(checker, {:checked, plan("work")})
      assert {_, %{limits: [%{used: 70}]}} = Task.await(refresh, 10_000)
      assert_received {:coding_usage, _, _, %{limits: [%{used: 70}]}}
      refute_received {:asking, _}
    end

    # That one ended with its app before it said whose the numbers are.
    test "takes no answer that an abandoned one left", ctx do
      stale(ctx)
      slow = held(ctx)
      test = self()

      {refresh, ref} =
        spawn_monitor(fn ->
          beside(slow, fn ->
            send(test, :checking)
            Process.sleep(:infinity)
          end)
        end)

      assert_receive :checking
      assert_receive {:asking, asked}
      ended(ctx, asked, {:answer, {:ok, [week(50)]}})
      Process.exit(refresh, :kill)
      assert_receive {:DOWN, ^ref, :process, _, :killed}

      set(ctx.answer, {:ok, [week(10)]})
      assert {_, %{limits: [%{used: 10}]}} = beside(ctx)
    end

    # Such a check finds neither another account nor none.
    test "whose check could not finish leaves what is held, and tells nothing", ctx do
      assert {_, %{limits: [_]}} = beside(ctx)
      assert_received {:question, _}
      assert_received {:coding_usage, _, _, %{limits: [_]}}
      later(ctx, 30)
      for found <- unfinished(), do: assert(beside(ctx, fn -> found end) == {found, nil})
      assert shown(ctx) == %{state: :read, read_at: @start, limits: [week(40)]}
      refute_received {:question, _}
      refute_received {:coding_usage, _, _, _}
    end

    test "whose check could not finish leaves its answer to nobody, and a view asks anew",
         ctx do
      [unverified, _] = unfinished()
      unclaimed(ctx, unverified)
      set(ctx.answer, {:ok, [week(60)]})
      assert %{read_at: @start, limits: [%{used: 40}]} = shown(ctx)
      settled(ctx)
      assert_received {:question, _}
      assert_received {:coding_usage, _, _, %{limits: [%{used: 60}]}}
      assert shown(ctx) == %{state: :read, read_at: @start + 61, limits: [week(60)]}
      refute_received {:question, _}
    end

    test "whose check could not finish leaves its answer to nobody, and the next asks anew",
         ctx do
      [_, worker_unavailable] = unfinished()
      unclaimed(ctx, worker_unavailable)
      set(ctx.answer, {:ok, [week(60)]})
      assert {_, %{read_at: at, limits: [%{used: 60}]}} = beside(ctx)
      assert at == @start + 61
      assert_received {:question, _}
      assert_received {:coding_usage, _, _, %{limits: [%{used: 60}]}}
      refute_received {:question, _}
    end
  end

  describe "Check again" do
    test "always asks, though an answer was read a moment ago", ctx do
      assert {_, %{limits: [%{used: 40}]}} = again(ctx)
      assert_received {:question, _}
      set(ctx.answer, {:ok, [week(41)]})
      assert {_, %{limits: [%{used: 41}]}} = again(ctx)
      assert_received {:question, _}
    end

    # Whoever reads which limits a turn ran into needs it. An app draws the same without it.
    test "keeps what an answer says of its labels, and tells the apps nothing of it", ctx do
      marble = week(100, %{model: %{label: "Marble Models", names: []}, mark: :used_up})
      set(ctx.answer, {:ok, {:labels_cover_all, [marble]}})

      assert {_, %{state: :read, limits: [^marble], labels_cover_all: true} = usage} = again(ctx)
      told = drawn([marble])
      assert_received {:coding_usage, "lab", "claude", ^told}
      assert Usage.reached(usage, "marble-2-high") == [marble]

      set(ctx.answer, {:ok, [marble]})
      assert {_, usage} = again(ctx)
      refute is_map_key(usage, :labels_cover_all)
      refute_received {:coding_usage, _, _, _}
    end

    test "asks anew where the answer of a refresh waits for its check", ctx do
      stale(ctx)
      slow = held(ctx)
      {refresh, checker} = checking(slow)
      assert_receive {:asking, asked}
      ended(ctx, asked, {:answer, {:ok, [week(50)]}})

      assert {_, %{limits: [%{used: 40}]}} = again(ctx)
      assert_received {:question, _}
      send(checker, {:checked, plan("work")})
      assert {_, %{limits: [%{used: 40}]}} = Task.await(refresh, 10_000)
      refute_received {:asking, _}
    end

    # An app sends it every few seconds while the owner signs in, in a terminal.
    test "that finds nobody signed in, or no CLI, asks nothing and takes what is held away",
         ctx do
      for state <- [:signed_out, :missing] do
        assert {_, %{limits: [_]}} = again(ctx)
        assert_received {:question, _}
        assert_received {:coding_usage, _, _, %{limits: [_]}}

        found = %{ready: false, state: state}
        for _twice <- 1..2, do: assert(again(ctx, fn -> found end) == {found, nil})
        assert %{held: held, questions: questions} = done(ctx)
        assert {held, questions} == {%{}, %{}}
        assert_received {:coding_usage, "lab", "claude", nil}
        refute_received {:coding_usage, _, _, _}
        refute_received {:question, _}
      end
    end

    # It proves nothing of the account, so nothing of the plan changes.
    test "that could not finish asks nothing, tells nothing and leaves what is held", ctx do
      for found <- unfinished(), do: assert(again(ctx, fn -> found end) == {found, nil})
      refute_received {:question, _}
      assert {_, %{limits: [_]}} = again(ctx)
      assert_received {:question, _}
      assert_received {:coding_usage, _, _, %{limits: [_]}}

      later(ctx, 30)
      for found <- unfinished(), do: assert(again(ctx, fn -> found end) == {found, nil})
      assert shown(ctx) == %{state: :read, read_at: @start, limits: [week(40)]}
      refute_received {:question, _}
      refute_received {:coding_usage, _, _, _}
    end
  end

  describe "a question with no answer" do
    setup ctx do
      stale(ctx)
      assert_received {:coding_usage, _, _, _}
      :ok
    end

    test "leaves no number, is told and logged once, and is not asked again for a minute",
         ctx do
      assert %{state: :read} = shown(ctx)
      settled(ctx)
      assert_received {:question, _}
      later(ctx, 61)
      set(ctx.answer, {:error, {"get_usage", :cli_exited}})

      log =
        capture_log(fn ->
          assert %{state: :read} = shown(ctx)
          settled(ctx)
        end)

      assert log =~ "usage for claude could not be read at get_usage: :cli_exited"
      assert_received {:question, _}
      unreadable = %{state: :unreadable, read_at: @start + 122}
      assert_received {:coding_usage, _, _, ^unreadable}

      assert capture_log(fn ->
               assert shown(ctx) == unreadable
               assert {_, ^unreadable} = beside(ctx)
             end) =~ ~r/\A\s*\z/

      refute_received {:question, _}
      refute_received {:coding_usage, _, _, _}
    end

    test "is logged as it fails, and not again as its refresh ends", ctx do
      slow = held(ctx)
      {refresh, checker} = checking(slow)
      assert_receive {:asking, asked}
      failed = {:error, {"usage", :unreadable_answer}}
      log = capture_log(fn -> ended(ctx, asked, {:answer, failed}) end)
      assert log =~ "usage for claude could not be read at usage: :unreadable_answer"

      assert capture_log(fn ->
               send(checker, {:checked, plan("work")})
               assert {_, %{state: :unreadable}} = Task.await(refresh, 10_000)
             end) =~ ~r/\A\s*\z/
    end

    test "ends at its limit, and the entry goes out without it", ctx do
      slow = put_in(held(ctx).opts[:usage_ms], 20)

      log = capture_log(fn -> assert {_, %{state: :unreadable}} = beside(slow) end)
      assert log =~ "could not be read at answer: :timeout"
      # Nothing of it goes on. A busy computer may have ended it before it began.
      assert Enum.all?(asking(), &(not Process.alive?(&1)))
    end

    test "may have crashed", ctx do
      slow = held(ctx)
      refresh = Task.async(fn -> beside(slow) end)
      assert_receive {:asking, asked}
      await_waiting(ctx)
      log = capture_log(fn -> ended(ctx, asked, :crash) end)
      assert log =~ "could not be read at answer: :crashed"
      assert {%{account_id: "work"}, %{state: :unreadable}} = Task.await(refresh, 10_000)
    end

    # A harness that hands on more than the form is at fault, and no app ever sees it.
    test "may be one that says more than the form", ctx do
      set(ctx.answer, {:ok, [week(40, %{account: "gardener@example.test"})]})
      log = capture_log(fn -> assert {_, %{state: :unreadable}} = beside(ctx) end)
      assert log =~ "could not be read at answer: :crashed"
    end
  end

  describe "another account" do
    test "is never shown the numbers of the one before it", ctx do
      assert {_, %{limits: [_]}} = beside(ctx)
      assert_received {:question, _}
      assert_received {:coding_usage, _, _, %{limits: [%{used: 40}]}}
      set(ctx.answer, {:ok, [week(5)]})
      assert shown(ctx, plan("home")) == nil
      # Nothing is held of it yet, and then there is: the apps are told each.
      assert_received {:coding_usage, _, _, nil}
      settled(ctx)
      assert_received {:question, _}
      assert_received {:coding_usage, _, _, %{limits: [%{used: 5}]}}
      refute_received {:coding_usage, _, _, _}
      assert %{limits: [%{used: 5}]} = shown(ctx, plan("home"))
      assert shown(ctx, plan("work")) == nil
    end

    test "has the question of the one before it count for nothing", ctx do
      slow = held(ctx)
      assert shown(slow) == nil
      assert_receive {:asking, old}
      assert shown(slow, plan("home")) == nil
      assert_receive {:asking, new}
      send(new, {:answer, {:ok, [week(5)]}})
      settled(ctx)
      heard()
      send(old, {:answer, {:ok, [week(95)]}})
      assert_receive :taken_in
      assert %{limits: [%{used: 5}]} = shown(slow, plan("home"))
    end

    test "found by a refresh is asked about, whatever is held of the one before it", ctx do
      assert {_, %{limits: [%{used: 40}]}} = beside(ctx)
      assert_received {:question, _}
      set(ctx.answer, {:ok, [week(5)]})

      assert {%{account_id: "home"}, %{limits: [%{used: 5}]}} =
               beside(ctx, fn -> plan("home") end)

      assert_received {:question, _}
      refute_received {:question, _}
    end

    # Nobody can tell which of the two that question was of.
    test "found by a refresh has no answer of the question asked beside its check", ctx do
      stale(ctx)
      slow = held(ctx)
      {refresh, checker} = checking(slow)
      assert_receive {:asking, old}
      send(checker, {:checked, plan("home")})
      assert_receive {:asking, new}
      heard()
      send(old, {:answer, {:ok, [week(95)]}})
      assert_receive :taken_in
      assert under_way(ctx) == 1
      send(new, {:answer, {:ok, [week(5)]}})
      assert {%{account_id: "home"}, %{limits: [%{used: 5}]}} = Task.await(refresh, 10_000)
    end

    test "is not waited for by what was forgotten", ctx do
      assert {_, %{limits: [_]}} = beside(ctx)
      assert :ok = UsageCheck.forget(@key, ctx.opts)
      assert shown(ctx) == nil
      settled(ctx)

      slow = held(ctx)
      refresh = Task.async(fn -> again(slow) end)
      assert_receive {:asking, _asked}
      await_waiting(ctx)
      assert :ok = UsageCheck.forget(@key, ctx.opts)
      assert {_, nil} = Task.await(refresh, 10_000)
      assert :sys.get_state(ctx.server).held == %{}
    end
  end

  # A harness says a part of it unasked, in a turn of the owner's.
  describe "a turn's own note" do
    # What Claude Code says of its week in a turn.
    defp said(share, more \\ %{}) do
      week = %{"utilization" => share, "resetsAt" => @start, "status" => "allowed"}
      %{"status" => "allowed", "unifiedWindows" => %{"seven_day" => Map.merge(week, more)}}
    end

    # It is taken in once this ends.
    defp noted(ctx, note, account \\ "work", key \\ @key) do
      assert UsageCheck.noted(key, account, note, ctx.opts) == :ok
      done(ctx)
    end

    # An answer is held, its question is heard, and the apps were told.
    defp known(ctx, limits \\ [week(40)], key \\ @key) do
      set(ctx.answer, {:ok, limits})
      assert {_, %{limits: ^limits}} = beside(ctx, fn -> plan("work") end, key)
      assert_received {:question, _}
      assert_received {:coding_usage, _, _, _}
    end

    defp limits(ctx, key \\ @key), do: done(ctx).held[key].usage.limits

    defp untold do
      refute_received {:question, _}
      refute_received {:coding_usage, _, _, _}
    end

    test "changes what is held, is told once, and asks nothing", ctx do
      known(ctx)
      later(ctx, 30)
      note = said(0.8, %{"status" => "allowed_warning"})
      noted(ctx, note)
      # The time stays that of the answer, which is the last that was whole.
      told = drawn([week(80, %{mark: :close})], @start)
      assert_received {:coding_usage, "lab", "claude", ^told}
      untold()

      # The same again draws nothing new.
      noted(ctx, note)
      untold()
      assert shown(ctx) == %{state: :read, read_at: @start, limits: [week(80, %{mark: :close})]}
      untold()
    end

    test "is in what the turn reads next, with nothing to wait for", ctx do
      known(ctx)
      assert :ok = UsageCheck.noted(@key, "work", said(0.5), ctx.opts)
      assert %{limits: [%{used: 50}]} = shown(ctx)
    end

    test "changes the limit it names and no other, each in its place", ctx do
      meadow = %{label: "Meadow", names: ["meadow-5"]}
      session = week(12, %{minutes: 300})
      alone = week(90, %{model: meadow, mark: :close})
      known(ctx, [session, week(40), alone])
      noted(ctx, said(0.41))
      assert limits(ctx) == [session, week(41), alone]
      assert_received {:coding_usage, _, _, %{limits: [_, %{used: 41}, _]}}
      untold()
    end

    # Codex's meter of one model, by the name both the answer and the note have for it.
    test "changes the limit of one model, and keeps which model that is", ctx do
      key = {"home", "main", "codex"}
      reed = week(40, %{model: %{label: "Reed 3", names: ["reed-3"]}})
      known(ctx, [week(40), reed], key)
      window = %{"usedPercent" => 88, "windowDurationMins" => 10_080}
      meter = %{"limitId" => "codex_reed", "limitName" => "Reed 3", "primary" => window}
      noted(ctx, %{"rateLimits" => meter}, "work", key)
      # It gave no time, which is no word that there is none.
      assert limits(ctx, key) == [week(40), %{reed | used: 88, mark: :close}]
      assert_received {:coding_usage, "lab", "codex", %{limits: [_, %{used: 88}]}}
      untold()

      # A limit of another model is not the one that is held.
      other = %{meter | "limitName" => "Reed 4", "primary" => %{window | "usedPercent" => 12}}
      noted(ctx, %{"rateLimits" => other}, "work", key)
      assert limits(ctx, key) == [week(40), %{reed | used: 88, mark: :close}]
      untold()
    end

    test "brings the time a limit opens again", ctx do
      known(ctx, [week(97, %{mark: :close})])
      next = @start + 7 * 86_400
      noted(ctx, said(0.01, %{"resetsAt" => next}))
      assert limits(ctx) == [week(1, %{opens_at: next})]
      assert_received {:coding_usage, _, _, %{limits: [%{opens_at: ^next, used: 1}]}}
    end

    # A part is never shown as the whole, and adds nothing to it.
    test "of a limit that is not held is left out", ctx do
      session = week(12, %{minutes: 300})
      known(ctx, [session])
      noted(ctx, said(0.8))
      assert limits(ctx) == [session]
      untold()
    end

    test "changes nothing where it proves no limit", ctx do
      known(ctx)
      before = done(ctx)
      for none <- [%{}, %{"unifiedWindows" => nil}, said("0.8"), said(-1)], do: noted(ctx, none)
      assert done(ctx) == before
      untold()
    end

    test "is dropped where nothing is held, and where what is held could not be read", ctx do
      noted(ctx, said(0.8))
      assert done(ctx).held == %{}
      untold()

      set(ctx.answer, {:error, {"get_usage", :unknown_form}})
      capture_log(fn -> assert {_, %{state: :unreadable}} = beside(ctx) end)
      assert_received {:question, _}
      assert_received {:coding_usage, _, _, %{state: :unreadable}}
      before = done(ctx)
      noted(ctx, said(0.8))
      assert done(ctx) == before
      untold()
    end

    # It never forgets what is held either: a turn goes on as the account it began with.
    test "of another account, or of none, is dropped", ctx do
      known(ctx)
      before = done(ctx)
      for other <- ["home", nil], do: noted(ctx, said(0.8), other)
      assert done(ctx) == before
      assert shown(ctx) == %{state: :read, read_at: @start, limits: [week(40)]}
      untold()
    end

    test "makes no answer newer: a view after the minute still asks", ctx do
      known(ctx)
      later(ctx, 60)
      noted(ctx, said(0.5))
      assert_received {:coding_usage, _, _, %{read_at: @start, limits: [%{used: 50}]}}
      later(ctx, 1)
      assert %{read_at: @start, limits: [%{used: 50}]} = shown(ctx)
      settled(ctx)
      assert_received {:question, _}
      assert %{limits: [%{used: 40}], read_at: at} = shown(ctx)
      assert at == @start + 61
    end

    # The question under way is of the whole, so its answer goes before the part.
    test "waits for no answer, and is replaced by the one that comes", ctx do
      known(ctx)
      later(ctx, 61)
      slow = held(ctx)
      assert %{limits: [%{used: 40}]} = shown(slow)
      assert_receive {:asking, asked}
      noted(ctx, said(0.5))
      assert limits(ctx) == [week(50)]
      assert under_way(ctx) == 1
      ended(ctx, asked, {:answer, {:ok, [week(51)]}})
      assert limits(ctx) == [week(51)]
    end

    test "is taken of a harness that says one, and of no other", ctx do
      for vendor <- ~w(antigravity paper) do
        key = {"home", "main", vendor}
        known(ctx, [week(40)], key)
        noted(ctx, said(0.8), "work", key)
        assert limits(ctx, key) == [week(40)]
      end

      noted(ctx, said(0.8), "work", {"home", "main", "pencil"})
      untold()
    end
  end

  test "each harness, home and owner has its own", ctx do
    assert {_, %{limits: [_]}} = beside(ctx)
    assert_received {:question, "claude"}

    for key <- [
          {"home", "main", "codex"},
          {"other", "main", "claude"},
          {"home", "other", "claude"}
        ] do
      {_, _, vendor} = key
      assert shown(ctx, plan("work"), key) == nil
      assert_receive {:question, ^vendor}
    end
  end

  test "a harness that has no such question is asked nothing and has none", ctx do
    key = {"home", "main", "pencil"}
    assert shown(ctx, plan("work"), key) == nil
    assert beside(ctx, fn -> plan("work") end, key) == {plan("work"), nil}
    assert UsageCheck.again(key, [], scope(ctx), fn -> plan("work") end) == {plan("work"), nil}
    assert under_way(ctx) == 0
    refute_received {:question, _}
  end

  # What a check finds of an account that has no plan to ask of.
  defp no_plan do
    [
      %{ready: false, state: :signed_out},
      %{ready: true, state: :ready, billing: :api, account_id: "key"}
    ]
  end

  # What a check that could not finish gives.
  defp unfinished,
    do: for(state <- [:unverified, :worker_unavailable], do: %{ready: false, state: state})

  # A refresh asked beside its check, which could not finish. Its question went on without it,
  # and then had an answer. What was held stood through all of it, and nothing was told.
  defp unclaimed(ctx, found) do
    stale(ctx)
    assert_received {:coding_usage, _, _, %{limits: [%{used: 40}]}}
    slow = held(ctx)
    {refresh, checker} = checking(slow)
    assert_receive {:asking, asked}
    gone = Process.monitor(checker)
    send(checker, {:checked, found})
    assert Task.await(refresh, 10_000) == {found, nil}
    # Its answer waits for a refresh that still runs.
    assert_receive {:DOWN, ^gone, :process, _, _}

    # A view goes by that question while it is under way: there is one at a time.
    assert shown(slow) == %{state: :read, read_at: @start, limits: [week(40)]}
    ended(ctx, asked, {:answer, {:ok, [week(50)]}})
    assert %{held: %{@key => %{usage: %{limits: [%{used: 40}]}}}} = done(ctx)
    refute_received {:asking, _}
    refute_received {:coding_usage, _, _, _}
  end

  # So many wait for the answer of the question under way.
  defp await_waiting(ctx, count \\ 1) do
    questions = Map.values(:sys.get_state(ctx.server).questions)

    unless Enum.any?(questions, &(length(&1.waiting) >= count)) do
      assert_receive :taken_in
      await_waiting(ctx, count)
    end
  end
end
