defmodule FermixCore.Coding.UnmeteredTurnTest do
  @moduledoc """
  A turn whose program ended it as done, and whose last words used no model by the program's own
  count (`unmetered`). Its plan is asked what is left before it is recorded: it failed where a
  limit stopped it, and is done where none did. The turns run through the real store, the real live
  owner and the real worker. The plan is asked only as far as the test lets it, and where the order
  of two ends matters the test plays the worker.
  """
  # A captured log is global: another test's lines would land in it.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import FermixTestSupport.CodingDriver, only: [request: 3]

  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Home.Service
  alias FermixCore.EngineStop
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.PencilHarness

  # A turn starts its own process and reads its folder: a busy machine takes seconds for each.
  @turn_ms 20_000
  @now 1_804_000_000
  @opens 1_804_150_800
  @marble %{
    minutes: 10_080,
    model: %{label: "Marble Models", names: []},
    used: 100,
    opens_at: @opens,
    mark: :used_up
  }
  @pebble %{@marble | model: %{label: "Pebble Models", names: []}, opens_at: nil}
  @pebble_left %{@pebble | used: 62, mark: :ok}
  @used_up {:ok, {:labels_cover_all, [@marble, @pebble]}}
  @told [
    %{
      "length" => "Week",
      "model" => "Marble Models",
      "used" => 100,
      "mark" => "used_up",
      "opens_at" => @opens
    },
    %{"length" => "Week", "model" => "Pebble Models", "used" => 100, "mark" => "used_up"}
  ]
  @unmetered %{type: "result", outcome: "completed", unmetered: true}
  @unanswered "its last words used no model"

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    c = CodeProjects.start!()
    tasks = start_supervised!(Task.Supervisor)
    account = start_supervised!({Agent, fn -> plan("work") end}, id: :account)
    keeper = Supervisor.child_spec({UsageCheck, name: nil, now: fn -> @now end}, id: :keeper)
    own? = Map.get(ctx, :own_worker, false)
    runtime = CodingDriver.options(if(own?, do: [], else: [worker: ctx.worker]))

    more = [
      harnesses: [Harness.Codex, Harness.Claude, PencilHarness],
      # Room for two sessions at once, whatever the computer has.
      total_memory_bytes: 64 * 1024 ** 3,
      task_supervisor: tasks,
      check: fn vendor, _opts -> Map.put(Agent.get(account, & &1), :vendor, vendor) end,
      usage_check: start_supervised!(keeper),
      ask_usage: asked(self())
    ]

    s = %{c.s | opts: c.s.opts |> Keyword.merge(runtime) |> Keyword.merge(more)}
    {:ok, _} = Registry.register(s.opts[:registry], {:index, s.home, s.owner}, :phone)
    source = {:catalog, {:activate, Map.merge(c.source, %{vendor: "pencil", account_id: "a"})}}
    assert {:ok, :active} = MachineStore.operation(source, server: c.store)
    %{s: s, store: c.store, folder: c.folder, tasks: tasks, account: account}
  end

  describe "a turn whose last words used no model" do
    # It is told once how it ended, and by then it is known.
    test "fails where its plan has nothing left, and names each limit from that one answer",
         ctx do
      id = start!(ctx, [print(@unmetered)])
      asker = asked!()
      assert %{"activity" => "running"} = view!(ctx, id)
      answer(asker, @used_up)
      assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
      over!(ctx, id)

      assert %{"last_result" => "failed", "failure" => "quota"} = view = view!(ctx, id)
      assert view["vendor_message"] == nil
      assert view["limits_reached"] == @told
      assert %{"failure" => "quota", "limits_reached" => @told} = turn!(ctx, id)
      refute_received {:asked, _, _}
      refute_received {:coding_activity, _, ^id, :completed}

      # The apps that draw the plan are told its numbers as ever.
      assert_received {:coding_usage, _, "codex", %{state: :read, limits: [_, _]} = told}
      refute is_map_key(told, :labels_cover_all)
    end

    test "is done where its plan has something left, or says of no limit that it counts", ctx do
      for left <- [
            {:ok, {:labels_cover_all, [@marble, @pebble_left]}},
            {:ok, [@marble, @pebble]},
            {:ok, []}
          ] do
        log =
          capture_log(fn ->
            id = start!(ctx, [print(@unmetered)])
            answer(asked!(), left)
            done!(ctx, id)
          end)

        refute log =~ @unanswered
        refute_received {:asked, _, _}
      end
    end

    test "is done where the plan gives no answer, and the log says so once", ctx do
      log =
        capture_log(fn ->
          id = start!(ctx, [print(@unmetered)])
          answer(asked!(), {:error, {"usage", :unreadable_answer}})
          done!(ctx, id)
        end)

      assert once?(log, @unanswered)
      assert log =~ ":unreadable"
      refute_received {:asked, _, _}
    end

    # The numbers would be of somebody else's plan.
    test "is done where another account is signed in by then, whose plan is not asked", ctx do
      gate = Path.join(ctx.s.opts[:os_home], "gate")
      {_, 0} = System.cmd("mkfifo", [gate])

      log =
        capture_log(fn ->
          id = start!(ctx, ["IFS= read -r passed < '#{gate}'", print(@unmetered)])
          assert_receive {:coding_activity, _, ^id, :running}, @turn_ms
          :ok = Agent.update(ctx.account, fn _ -> plan("home") end)
          opened = CodingDriver.open_gate(gate)
          done!(ctx, id)
          File.close(opened)
        end)

      assert once?(log, @unanswered)
      assert log =~ ":another_account"
      unasked!(ctx)
    end

    test "asks nothing where its harness cannot say what is left, or no account is known", ctx do
      nobody = Map.delete(plan("work"), :account_id)

      for {vendor, account} <- [{"pencil", plan("work")}, {"codex", nobody}] do
        :ok = Agent.update(ctx.account, fn _ -> account end)

        log =
          capture_log(fn ->
            id = start!(ctx, vendor, [print(@unmetered)])
            done!(ctx, id)
          end)

        refute log =~ @unanswered
        unasked!(ctx)
      end
    end

    # A session that stays loaded would answer its next message no better.
    test "is never kept loaded, though nothing of it runs", ctx do
      for {left, outcome} <- [{@used_up, :failed}, {{:ok, []}, :completed}] do
        id = start!(ctx, [print(Map.put(@unmetered, :idle, true)), hear()])
        answer(asked!(), left)
        assert_receive {:coding_activity, _, ^id, ^outcome}, @turn_ms
        over!(ctx, id)
        assert owner(ctx, id) == nil
      end
    end

    test "fails for the card it left open, and asks nothing", ctx do
      card = %{
        type: "decision",
        ref: "link-1",
        kind: "command",
        title: "Dig",
        detail: "dig bed-1",
        choices: [
          %{id: "yes", kind: "allow_once", label: "Allow once"},
          %{id: "no", kind: "deny", label: "Deny"}
        ]
      }

      id = start!(ctx, [print(card), print(@unmetered), hear()])
      assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
      over!(ctx, id)
      assert %{"failure" => "pending_decision"} = view!(ctx, id)
      unasked!(ctx)
    end
  end

  test "a turn that says nothing of its last words asks nothing, however it ended", ctx do
    plain = %{type: "result", outcome: "completed"}

    for {result, outcome} <- [
          {plain, :completed},
          {Map.put(plain, :idle, true), :completed},
          {Map.put(plain, :unmetered, false), :completed},
          {%{plain | outcome: "interrupted"}, :interrupted},
          {%{plain | outcome: "failed"}, :failed}
        ] do
      id = start!(ctx, [print(result), hear()])
      assert_receive {:coding_activity, _, ^id, ^outcome}, @turn_ms
      unasked!(ctx)
    end
  end

  # The test is the worker here, so which of the two ends first is the test's to say.
  describe "the program's end and the plan's answer" do
    @describetag :own_worker

    test "are both waited for, whichever comes first", ctx do
      for {left, known, outcome} <- [
            {@used_up, {:used_up, [@marble, @pebble]}, :failed},
            {{:ok, []}, :not_used_up, :completed}
          ],
          first <- [:program, :plan] do
        turn = held!(ctx)
        asker = asked!()

        case first do
          :program ->
            ends(turn, {:ok, %{exit: 0}})
            assert_receive {:stands, {:asking, _}, true}, @turn_ms
            answer(asker, left)

          :plan ->
            answer(asker, left)
            assert_receive {:stands, ^known, false}, @turn_ms
            ends(turn, {:ok, %{exit: 0}})
        end

        recorded!(ctx, turn, outcome)
      end
    end

    test "tell a plan that gave no answer from one with something left", ctx do
      log =
        capture_log(fn ->
          turn = held!(ctx)
          answer(asked!(), {:error, {"usage", :unreadable_answer}})
          assert_receive {:stands, :no_answer, false}, @turn_ms
          ends(turn, {:ok, %{exit: 0}})
          recorded!(ctx, turn, :completed)

          # The question itself can go down too.
          turn = held!(ctx)
          asker = asked!()
          assert_receive {:stands, {:asking, %Task{pid: question}}, false}, @turn_ms
          Process.exit(question, :kill)
          assert_receive {:stands, :no_answer, false}, @turn_ms
          ends(turn, {:ok, %{exit: 0}})
          answer(asker, @used_up)
          recorded!(ctx, turn, :completed)
        end)

      assert log =~ ":unreadable"
      assert log =~ ":crashed"
    end

    test "take no Stop: the turn is over, and is recorded once", ctx do
      turn = held!(ctx)
      asker = asked!()
      assert {:error, :already_terminal} = stop(ctx, turn)
      ends(turn, {:ok, %{exit: 0}})
      assert_receive {:stands, {:asking, _}, true}, @turn_ms
      assert {:error, :already_terminal} = stop(ctx, turn)
      answer(asker, @used_up)
      assert %{"failure" => "quota"} = recorded!(ctx, turn, :failed)
    end

    # Nobody waits for the plan where the folder stays reserved: that is told at once.
    test "are not waited for where the program's end cannot be confirmed", ctx do
      gone = {:error, {:cleanup_unconfirmed, :process_group}}

      log =
        capture_log(fn ->
          turn = held!(ctx)
          _never_answered = asked!()
          assert_receive {:stands, {:asking, %Task{pid: question}}, false}, @turn_ms
          ref = Process.monitor(question)
          ends(turn, gone)
          assert %{"holder" => "unknown"} = recorded!(ctx, turn, :completed)
          assert_receive {:DOWN, ^ref, :process, _, _}, @turn_ms
        end)

      assert once?(log, @unanswered)
    end

    test "keep what the plan said where the program's end cannot be confirmed", ctx do
      capture_log(fn ->
        turn = held!(ctx)
        answer(asked!(), @used_up)
        assert_receive {:stands, {:used_up, _}, false}, @turn_ms
        ends(turn, {:error, {:cleanup_unconfirmed, :process_group}})
        view = recorded!(ctx, turn, :failed)
        assert %{"failure" => "quota", "limits_reached" => @told, "holder" => "unknown"} = view
      end)
    end

    # The stop's bound is one for all of them, and a turn past it would come back unknown.
    test "are not both waited for once the engine stops", ctx do
      log =
        capture_log(fn ->
          turn = held!(ctx)
          _never_answered = asked!()
          test = self()
          opts = [registry: ctx.s.opts[:registry], store: ctx.store, end_call: fn -> :idle end]

          stops =
            start_supervised!({Task, fn -> send(test, {:over, EngineStop.prepare(opts)}) end})

          ref = Process.monitor(stops)
          assert_receive {:stands, :no_answer, false}, @turn_ms
          ends(turn, {:ok, %{exit: 0}})
          recorded!(ctx, turn, :completed)
          assert_receive {:over, :ok}, @turn_ms
          assert_receive {:DOWN, ^ref, :process, _, _}, @turn_ms
        end)

      assert once?(log, @unanswered)
      refute log =~ "had not ended"
    end

    test "leave no question behind where the turn's owner goes first", ctx do
      turn = held!(ctx)
      _never_answered = asked!()
      assert_receive {:stands, {:asking, %Task{pid: question}}, false}, @turn_ms
      ref = Process.monitor(question)
      :ok = GenServer.stop(turn.pid, :shutdown)
      assert_receive {:DOWN, ^ref, :process, _, :killed}, @turn_ms
      :ok = :sys.resume(ctx.s.opts[:worker])
    end
  end

  # --- the plan ---------------------------------------------------------------------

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

  defp asked! do
    assert_receive {:asked, "codex", asker}, @turn_ms
    asker
  end

  defp answer(asker, answer), do: send(asker, {:answers, answer})

  # Nobody asked a harness what is left, so there is nothing held of it either.
  defp unasked!(ctx) do
    assert %{questions: none, held: none} = :sys.get_state(ctx.s.opts[:usage_check])
    assert none == %{}
    refute_received {:asked, _, _}
  end

  defp once?(log, words), do: length(String.split(log, words)) == 2

  # --- the turn ---------------------------------------------------------------------

  # A program that speaks the worker's own events, so that no driver stands between: `ends` is
  # what it does once its turn runs.
  defp spoken(ends) do
    id = "p-#{System.unique_integer([:positive])}"
    bound = print(%{type: "bound", native_id: id})
    runs = print(%{type: "started", native_turn: "turn-" <> id, model: "marble-2-high"})
    script = Enum.join([hear(), bound, hear(), runs | ends], "\n")

    fn task, _request, _opts ->
      program = %{program: "/bin/sh", argv: ["-c", script], env: %{}, cwd: task.cwd}
      {:ok, Map.put(program, :launch, CodingDriver.stays_up())}
    end
  end

  defp hear, do: "IFS= read -r line"
  defp print(event), do: "printf '%s\\n' '#{Jason.encode!(event)}'"

  defp start!(ctx, vendor \\ "codex", ends) do
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, spoken(ends))}
    turn = %{"intent" => "start", "agent" => vendor, "folder_id" => ctx.folder}
    turn = Map.merge(turn, %{"expected_rev" => 0, "text" => "Water the beds"})
    assert {:ok, %{"task_id" => id}} = Service.call(s, request(s, "turn", turn))
    id
  end

  # A turn that runs, with this test standing in for its worker: the turn's program ends only as
  # the test says (`ends/2`), and the real worker, suspended, says nothing of it. It said already
  # that its last words used no model, and how its owner then stands comes here at each change.
  defp held!(ctx) do
    id = start!(ctx, [hear()])
    assert_receive {:coding_activity, _, ^id, :running}, @turn_ms
    pid = owner(ctx, id)
    test = self()
    :ok = :sys.suspend(ctx.s.opts[:worker])
    :sys.replace_state(pid, &put_in(&1.stream.host, test))
    :ok = :sys.install(pid, {&stands/3, test})
    %{stream: %{ref: ref}, r: %{turn_id: turn}} = :sys.get_state(pid)
    send(pid, {:command_host_data, ref, Jason.encode!(@unmetered) <> "\n"})
    assert_receive {:"$gen_call", from, {:cancel, ^ref}}, @turn_ms
    GenServer.reply(from, :ok)
    %{id: id, pid: pid, ref: ref, turn: turn}
  end

  defp stands(test, {:noreply, %{plan_check: check, worker_gone: gone}}, _name),
    do: send(test, {:stands, check, gone}) && test

  defp stands(test, _event, _name), do: test

  defp ends(turn, result), do: send(turn.pid, {:command_host_exit, turn.ref, result})

  defp stop(ctx, turn) do
    asked = %{"task_id" => turn.id, "turn_id" => turn.turn}
    asked = Map.put(asked, "expected_rev", view!(ctx, turn.id)["revision"])
    Service.call(ctx.s, request(ctx.s, "cancel", asked))
  end

  # It is told once how it ended, and nothing more is asked for it. The answer is the session as
  # an app then reads it, before the real worker has a word in it again.
  defp recorded!(ctx, turn, outcome) do
    id = turn.id
    assert_receive {:coding_activity, _, ^id, ^outcome}, @turn_ms
    down!(turn.pid)
    view = view!(ctx, id)
    assert view["last_result"] == Atom.to_string(outcome)

    for over <- [:completed, :failed, :unknown],
        do: refute_received({:coding_activity, _, ^id, ^over})

    refute_received {:asked, _, _}
    forget_stands()
    :ok = :sys.resume(ctx.s.opts[:worker])
    view
  end

  # What the last turn's owner said of itself is not the next one's.
  defp forget_stands do
    receive do
      {:stands, _, _} -> forget_stands()
    after
      0 -> :ok
    end
  end

  defp done!(ctx, id) do
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    over!(ctx, id)
    assert %{"last_result" => "completed", "failure" => nil} = view = view!(ctx, id)
    refute is_map_key(view, "limits_reached")
  end

  defp owner(ctx, id) do
    s = ctx.s

    # The registry drops a name a moment after its process ended.
    case Registry.lookup(s.opts[:active], {s.home, s.executor_id, s.owner, id}) do
      [{pid, _}] -> if Process.alive?(pid), do: pid
      [] -> nil
    end
  end

  # The turn's owner starts what comes after the turn before it ends.
  defp over!(ctx, id) do
    if pid = owner(ctx, id), do: down!(pid)
    for pid <- Task.Supervisor.children(ctx.tasks), do: down!(pid)
  end

  defp down!(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, _, _}, @turn_ms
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
end
