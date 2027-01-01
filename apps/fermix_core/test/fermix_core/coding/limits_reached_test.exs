defmodule FermixCore.Coding.LimitsReachedTest do
  @moduledoc """
  A turn that its harness refused at a limit names each limit of the plan that is used up, and
  when it opens (`FermixCore.Coding.Executor.LimitsReached`). The turns run through the real store,
  the real live owner and the real worker. A harness answers what is left of its plan only once the
  test lets it, so what an app reads before that answer and after it are two things.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.PencilHarness
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.ThirdHarness

  # A turn starts its own process and reads its folder: a busy machine takes seconds for each.
  @turn_ms 20_000
  @now 1_804_000_000
  @opens 1_804_150_800
  @week %{minutes: 10_080, model: nil, used: 100, opens_at: @opens, mark: :used_up}
  @hours %{minutes: 300, model: nil, used: 100, opens_at: @now + 4_000, mark: :used_up}
  @told_week %{"length" => "Week", "used" => 100, "mark" => "used_up", "opens_at" => @opens}
  @told_hours %{@told_week | "length" => "5 hours", "opens_at" => @now + 4_000}
  @words "You have used all of it. Come back on Thursday."

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    c = CodeProjects.start!()
    tasks = start_supervised!(Task.Supervisor)
    account = start_supervised!({Agent, fn -> plan("work") end}, id: :account)
    keeper = Supervisor.child_spec({UsageCheck, name: nil, now: fn -> @now end}, id: :keeper)

    more = [
      harnesses: [Harness.Codex, Harness.Claude, PaperHarness, PencilHarness],
      # Room for two sessions at once, whatever the computer has.
      total_memory_bytes: 64 * 1024 ** 3,
      task_supervisor: tasks,
      check: fn vendor, _opts -> Map.put(Agent.get(account, & &1), :vendor, vendor) end,
      usage_check: start_supervised!(keeper),
      ask_usage: asked(self())
    ]

    runtime = CodingDriver.options(worker: ctx.worker)
    s = %{c.s | opts: c.s.opts |> Keyword.merge(runtime) |> Keyword.merge(more)}
    {:ok, _} = Registry.register(s.opts[:registry], {:index, s.home, s.owner}, :phone)

    for vendor <- ["paper", "pencil"] do
      source = Map.merge(c.source, %{vendor: vendor, account_id: "a"})
      operation = {:catalog, {:activate, source}}
      assert {:ok, :active} = MachineStore.operation(operation, server: c.store)
    end

    %{s: s, store: c.store, dir: c.dir, folder: c.folder, tasks: tasks, account: account}
  end

  describe "a turn refused at a limit of the plan" do
    # Nobody waits for the harness: the turn is told failed, as it always was, and read so.
    test "is told failed at once, and then names the limit and when it opens", ctx do
      for {vendor, word} <- [{"codex", "quota"}, {"claude", "rate_limited"}] do
        id = start!(ctx, vendor, refused(word))
        assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
        asker = asked!(vendor)
        failed = view!(ctx, id)

        assert %{"failure" => ^word, "vendor_message" => @words, "last_result" => "failed"} =
                 failed

        for turn <- [failed, turn!(ctx, id)], do: refute(is_map_key(turn, "limits_reached"))

        answer(asker, [%{@hours | used: 31, mark: :ok}, @week])
        assert named!(ctx, id) == [@told_week]
        assert turn!(ctx, id)["limits_reached"] == [@told_week]
        named = view!(ctx, id)
        assert Map.drop(named, ["limits_reached", "git"]) == Map.delete(failed, "git")
        over!(ctx, id)
        refute_received {:asked, _, _}
      end
    end

    test "names each that is used up for every model, in the answer's order", ctx do
      for limits <- [[@hours, @week], [@week, @hours]] do
        id = start!(ctx, "codex", refused("quota"))
        answer(asked!("codex"), limits)
        told = Enum.map(limits, &if(&1 == @week, do: @told_week, else: @told_hours))
        assert named!(ctx, id) == told
      end
    end

    # Its label is for people, and no proof: a harness that names no model in it says of none
    # which it is for.
    test "names one of a model alone only where the turn ran on that model", ctx do
      of = fn label, names -> %{@week | model: %{label: label, names: names}} end
      meadow = of.("Meadow 5.2", ["meadow-5-2"])
      others = [of.("Fern", ["fern-2"]), of.("Meadow", []), of.("Meadow 5", ["meadow-5"])]

      id = start!(ctx, "claude", refused("rate_limited", "meadow-5-2"))
      answer(asked!("claude"), others ++ [meadow, @week])
      assert named!(ctx, id) == [Map.put(@told_week, "model", "Meadow 5.2"), @told_week]

      unnamed!(ctx, "claude", refused("rate_limited", "meadow-5-2"), {:ok, others})
      # A program that never says what it runs proves nothing.
      unnamed!(ctx, "claude", refused("rate_limited", nil), {:ok, [meadow]})
    end

    test "names none where no limit is used up, as where too many requests came at once", ctx do
      limits = [%{@hours | used: 12, mark: :ok}, %{@week | mark: :close}]
      unnamed!(ctx, "claude", refused("rate_limited"), {:ok, limits})
      unnamed!(ctx, "codex", refused("quota"), {:ok, []})
    end

    test "names none where the answer could not be read, or never came", ctx do
      assert capture_log(fn ->
               unnamed!(ctx, "codex", refused("quota"), {:error, {"left", :unknown_form}})
             end) =~ "usage for codex could not be read at left"

      never = [ask_usage: fn _vendor, _opts -> Process.sleep(:infinity) end, usage_ms: 0]
      ctx = update_in(ctx.s.opts, &Keyword.merge(&1, never))

      assert capture_log(fn ->
               id = start!(ctx, "codex", refused("quota"))
               assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
               plain!(ctx, id, "quota")
             end) =~ "usage for codex could not be read at answer: :timeout"
    end

    # The numbers would be of somebody else's plan, or there is no plan to ask about.
    test "asks nothing where its own account has no plan, or is signed in no more", ctx do
      for now <- [
            plan("home"),
            %{plan("work") | billing: :api},
            %{ready: false, state: :login_required}
          ] do
        gate = gate(ctx)
        id = start!(ctx, "claude", ["IFS= read -r passed < gate", refusal("rate_limited")])
        assert_receive {:coding_activity, _, ^id, :running}, @turn_ms
        :ok = Agent.update(ctx.account, fn _ -> now end)
        opened = CodingDriver.open_gate(gate)
        assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
        plain!(ctx, id, "rate_limited")
        File.close(opened)
        unasked!(ctx)
        :ok = Agent.update(ctx.account, fn _ -> plan("work") end)
      end
    end

    test "asks nothing of a harness that does not say what is left", ctx do
      id = start!(ctx, "pencil", refused("quota"))
      assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
      plain!(ctx, id, "quota")
      unasked!(ctx)
    end

    # The list hears of it as a change of the row, which moves nothing that an app's next
    # request names: one made before it is not refused for it.
    test "is a change of its session's row, at the revision the row had", ctx do
      id = start!(ctx, "codex", refused("quota"))
      asker = asked!("codex")
      over = view!(ctx, id)
      assert {:ok, page} = Service.call(ctx.s, request(ctx.s, "list"))
      answer(asker, [@week])
      assert named!(ctx, id) == [@told_week]

      since = request(ctx.s, "changes", %{"cursor" => page["change_cursor"]})
      assert {:ok, %{"rows" => [row]}} = Service.call(ctx.s, since)
      assert %{"task_id" => ^id, "last_result" => "failed"} = row
      assert row["revision"] == over["revision"]
      refute is_map_key(row, "limits_reached")
      assert view!(ctx, id)["revision"] == over["revision"]
    end

    # The answer is the plan's as any other is: held, and told once to the apps that draw it.
    test "has its answer held and told like any other, and keeps its own of it", ctx do
      id = start!(ctx, "codex", refused("quota"))
      answer(asked!("codex"), [@week])
      assert named!(ctx, id) == [@told_week]
      assert_receive {:coding_usage, _, "codex", told}
      assert %{state: :read, read_at: @now, limits: [%{used: 100, mark: :used_up}]} = told
      key = {ctx.s.home, ctx.s.owner, "codex"}
      assert %{held: %{^key => %{account: "work", usage: held}}} = keeper(ctx)
      assert held.limits == [@week]
      refute_received {:coding_usage, _, _, _}

      # What the harness says later is of the plan then, and not of this turn.
      later = Task.async(fn -> UsageCheck.again(key, [], ctx.s, fn -> plan("work") end) end)
      answer(asked!("codex"), [%{@week | used: 3, mark: :ok}])
      assert {_found, %{limits: [%{used: 3}]}} = Task.await(later, @turn_ms)
      assert named!(ctx, id) == [@told_week]
    end

    test "has it still once the engine starts again, and one of before has none", ctx do
      unnamed = unnamed!(ctx, "codex", refused("quota"), {:ok, []})
      id = start!(ctx, "codex", refused("quota"))
      answer(asked!("codex"), [@week])
      assert named!(ctx, id) == [@told_week]
      over!(ctx, id)
      store = CodingStore.restart!(ctx.store)

      kept = fn id ->
        ask = {:catalog, {:details, %{task_id: id, revision: 1}, nil, 5}}
        assert {:ok, %{turns: [turn]}} = MachineStore.operation(ask, server: store)
        turn
      end

      assert %{failure: "quota", limits_reached: [@told_week]} = kept.(id)
      assert %{failure: "quota"} = turn = kept.(unnamed)
      refute is_map_key(turn, :limits_reached)
    end
  end

  # The words Claude Code and Codex end such a turn with, through their own drivers.
  test "each harness Fermix ships ends a refused turn so that its limit is named", ctx do
    model = %{@week | model: %{label: "Fixture", names: ["fixture-model"]}}

    for {vendor, word, frames} <- [
          {"claude", "rate_limited", claude_refused()},
          {"codex", "quota", codex_refused()}
        ] do
      steps = [:handshake, :started | Enum.map(frames, &{:frame, &1})]
      id = start!(ctx, vendor, CodingDriver.provider(vendor, steps))
      answer(asked!(vendor), [model, @week])
      assert named!(ctx, id) == [Map.put(@told_week, "model", "Fixture"), @told_week]
      assert %{"failure" => ^word, "vendor_message" => @words} = view!(ctx, id)
    end
  end

  # Nothing in the tree names it, its program answers for itself what is left, and its own
  # driver reads that the turn was refused.
  test "a further harness has its limit named, on the page of its history too", ctx do
    named = [%{"length" => "Day", "used" => 100, "mark" => "used_up", "opens_at" => @opens}]

    for word <- ["quota", "rate_limited"] do
      ctx = paper(ctx, word)
      asks = asks(ctx, "paper")
      turn = ThirdHarness.chosen(asks, ThirdHarness.options!(ctx.s, asks))
      assert {:ok, %{"task_id" => id}} = Service.call(ctx.s, request(ctx.s, "turn", turn))
      assert named!(ctx, id) == named
      assert %{"failure" => ^word, "vendor_message" => @words} = view!(ctx, id)
      assert turn!(ctx, id)["limits_reached"] == named

      ask = request(ctx.s, "history", %{"task_id" => id})
      assert {:ok, %{"turns" => [turn], "items" => [_ | _]}} = Service.call(ctx.s, ask)
      assert %{"status" => "failed", "failure" => ^word, "limits_reached" => ^named} = turn
    end
  end

  describe "a turn that no limit refused" do
    test "asks nothing where it completed, or failed for another reason", ctx do
      done = print(%{type: "result", outcome: "completed"})

      for {ends, outcome} <- [
            {done, :completed},
            {refusal("provider_busy"), :failed},
            {refusal("signed_out"), :failed},
            {"exit 0", :failed}
          ] do
        capture_log(fn ->
          id = start!(ctx, "claude", [ends])
          assert_receive {:coding_activity, _, ^id, ^outcome}, @turn_ms
          over!(ctx, id)
          refute is_map_key(view!(ctx, id), "limits_reached")
        end)

        unasked!(ctx)
      end
    end

    test "asks nothing where the owner stopped it", ctx do
      id = start!(ctx, "claude", [hear(), refusal("rate_limited")])
      assert_receive {:coding_activity, _, ^id, :running}, @turn_ms
      view = view!(ctx, id)
      turn = %{"task_id" => id, "turn_id" => view["turn_id"], "expected_rev" => view["revision"]}
      assert {:ok, _} = Service.call(ctx.s, request(ctx.s, "cancel", turn))
      assert_receive {:coding_activity, _, ^id, :interrupted}, @turn_ms
      over!(ctx, id)
      assert %{"failure" => "owner_stop"} = view = view!(ctx, id)
      refute is_map_key(view, "limits_reached")
      unasked!(ctx)
    end
  end

  # --- the harness ------------------------------------------------------------------

  defp plan(id), do: %{ready: true, state: :ready, billing: :subscription, account_id: id}

  # A question waits until the test answers it.
  defp asked(test) do
    fn vendor, _opts ->
      send(test, {:asked, vendor, self()})

      receive do
        {:answers, answer} -> answer
      end
    end
  end

  defp asked!(vendor) do
    assert_receive {:asked, ^vendor, asker}, @turn_ms
    asker
  end

  defp answer(asker, limits) when is_list(limits), do: answer(asker, {:ok, limits})
  defp answer(asker, answer), do: send(asker, {:answers, answer})

  defp keeper(ctx), do: :sys.get_state(ctx.s.opts[:usage_check])

  # Nobody asked a harness what is left, so there is nothing held of it either.
  defp unasked!(ctx) do
    assert %{questions: none, held: none} = keeper(ctx)
    assert none == %{}
    refute_received {:asked, _, _}
  end

  # --- the turn --------------------------------------------------------------------

  defp refused(word, model \\ "meadow-5-2"), do: {model, [refusal(word)]}
  defp refusal(word), do: print(%{type: "error", code: word, vendor_message: @words})

  # A program that speaks the worker's own events, so that no driver stands between: `ends` is
  # what it does once its turn runs, on `model` where it says so.
  defp spoken({model, ends}) do
    id = "p-#{System.unique_integer([:positive])}"
    runs = %{type: "started", native_turn: "turn-" <> id}
    runs = if model, do: Map.put(runs, :model, model), else: runs
    lines = [hear(), print(%{type: "bound", native_id: id}), hear(), print(runs) | ends]

    fn task, _request, _opts ->
      program = %{program: "/bin/sh", argv: ["-c", Enum.join(lines, "\n")], env: %{}}
      {:ok, Map.merge(program, %{cwd: task.cwd, launch: CodingDriver.stays_up()})}
    end
  end

  defp claude_refused do
    said = %{"content" => [%{"type" => "text", "text" => @words}]}
    tagged = %{"type" => "assistant", "uuid" => "u-1", "error" => "rate_limit", "message" => said}
    result = %{"type" => "result", "subtype" => "success", "is_error" => true, "result" => @words}
    for frame <- [tagged, result], do: Map.put(frame, "session_id", CodingDriver.claude_session())
  end

  defp codex_refused do
    error = %{"codexErrorInfo" => "usageLimitExceeded", "message" => @words}
    turn = %{"id" => "turn-A", "status" => "failed", "error" => error}
    [%{"method" => "turn/completed", "params" => %{"threadId" => "thread-A", "turn" => turn}}]
  end

  defp hear, do: "IFS= read -r line"

  defp print(event) do
    text = event |> Jason.encode!() |> String.replace("'", ~S('\''))
    "printf '%s\\n' '#{text}'"
  end

  defp gate(ctx) do
    path = Path.join(ctx.dir, "gate")
    SafeRm.rm_rf!(path)
    {_, 0} = System.cmd("mkfifo", [path])
    path
  end

  # --- the app --------------------------------------------------------------------

  defp start!(ctx, vendor, ends) when is_list(ends), do: start!(ctx, vendor, {"meadow-5-2", ends})
  defp start!(ctx, vendor, {_, _} = ends), do: start!(ctx, vendor, spoken(ends))

  defp start!(ctx, vendor, prepare) when is_function(prepare, 3) do
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, prepare)}
    assert {:ok, %{"task_id" => id}} = Service.call(s, request(s, "turn", asks(ctx, vendor)))
    id
  end

  # A computer with Paper's own program, whose turn is refused with `word` on a sheet called so,
  # and which says itself that its day's paper is all used.
  defp paper(%{s: s} = ctx, word) do
    home = s.opts[:os_home]
    sheet = PaperHarness.sheet(word, home: home)
    row = %{type: "agentMessage", id: "m1", text: "A crane, half folded.", turn: "f-1"}
    File.mkdir_p!(Path.dirname(sheet))
    File.write!(sheet, Jason.encode!(row) <> "\n")

    records = [
      %{type: "sheet", id: word, by: "folder-2"},
      %{type: "folding", turn: "f-1"},
      %{type: "spent", word: word, why: @words}
    ]

    script = Enum.map_join(records, "\n", &print/1)
    s = ThirdHarness.computer(s, home, script, left: "100 until #{@opens}")
    %{ctx | s: %{s | opts: Keyword.delete(s.opts, :ask_usage)}}
  end

  defp asks(ctx, vendor) do
    fields = %{"intent" => "start", "agent" => vendor, "folder_id" => ctx.folder}
    Map.merge(fields, %{"expected_rev" => 0, "text" => "Check the totals"})
  end

  defp view!(ctx, id) do
    assert {:ok, view} = Service.call(ctx.s, request(ctx.s, "open", %{"task_id" => id}))
    view
  end

  # The session's one turn, as its history of turns has it.
  defp turn!(ctx, id) do
    ask = request(ctx.s, "details", %{"task_id" => id})
    assert {:ok, %{"turns" => [turn]}} = Service.call(ctx.s, ask)
    turn
  end

  # Reads the session again at each change of a row, as an app does, until its turn names a limit.
  defp named!(ctx, id) do
    case view!(ctx, id) do
      %{"limits_reached" => limits} ->
        limits

      _not_yet ->
        assert_receive {:coding_index, _}, @turn_ms
        named!(ctx, id)
    end
  end

  # A turn whose harness answers `answer`, which names nothing.
  defp unnamed!(ctx, vendor, {_, [refusal]} = ends, answer) do
    id = start!(ctx, vendor, ends)
    assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
    answer(asked!(vendor), answer)
    [word] = for word <- ["quota", "rate_limited"], refusal =~ word, do: word
    plain!(ctx, id, word)
    refute_received {:asked, _, _}
    id
  end

  # Once all that came of the turn is over, it is as it was before any of it was asked.
  defp plain!(ctx, id, word) do
    over!(ctx, id)
    assert %{"failure" => ^word, "vendor_message" => @words} = view = view!(ctx, id)
    for turn <- [view, turn!(ctx, id)], do: refute(is_map_key(turn, "limits_reached"))
  end

  # The turn's owner starts what comes after the turn before it ends.
  defp over!(%{s: s} = ctx, id) do
    owner = Registry.lookup(s.opts[:active], {s.home, s.executor_id, s.owner, id})
    for {pid, _} <- owner, do: down!(pid)
    for pid <- Task.Supervisor.children(ctx.tasks), do: down!(pid)
  end

  defp down!(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, _, _}, @turn_ms
  end
end
