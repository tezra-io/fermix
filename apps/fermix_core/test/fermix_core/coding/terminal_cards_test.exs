defmodule FermixCore.Coding.TerminalCardsTest do
  @moduledoc """
  What an app reads and sends for a request that waits in the owner's own terminal: a
  Code stream of a home, that computer's store, and the holder of such requests. The
  test is the connection that asks, and no turn of Fermix's runs.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import FermixTestSupport.CodingDriver, only: [request: 3]

  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.Sync
  alias FermixCore.Coding.Executor.TerminalCards
  alias FermixCore.Coding.Executor.TerminalRequests
  alias FermixCore.Coding.Home.Alert
  alias FermixCore.Coding.Home.Follow
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.TerminalSession
  alias FermixTestSupport.WireSchema

  @moduletag :capture_log
  @schema Path.expand("../../../priv/companion/coding.schema.json", __DIR__)
          |> File.read!()
          |> Jason.decode!()
  @who %{
    device: "phone",
    client: :phone,
    role: :primary,
    owner: "main",
    caller: :independent,
    pairing: "pairing-1"
  }
  # How long an arrival is waited for, on a machine that is busy.
  @bound 10_000
  @unconfirmed "Claude Code has not confirmed your answer yet. Look in the terminal."
  @answered "This request is no longer waiting for an answer."

  setup do
    root = SafeRm.make_tmp_dir!("terminal-cards")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    private = Path.join(root, "private")
    File.mkdir_p!(private)
    store = CodingStore.start!()

    repo =
      start_supervised!(
        {Repo,
         name: nil,
         enabled: true,
         coding_store: store,
         database_path: Path.join(private, "home.db")}
      )

    # No turn runs here, so nothing asks for a worker.
    runtime = CodingDriver.options(worker: self())
    from = [store: store, repo: repo, registry: runtime[:registry], enabled?: fn -> true end]
    still = [watch: fn _ -> {:ok, []} end, profile_mark: fn _ -> :fixture end]
    scan = [scan: fn _, _, _ -> {:ok, %{changed: 0, cursor: nil}} end]
    index = start_supervised!({Index, [name: nil] ++ from ++ still ++ scan})
    check = fn v, _ -> %{vendor: v, account_id: "account", ready: true, state: :ready} end

    opts =
      runtime ++
        [
          repo: repo,
          index: index,
          check: check,
          passive: fn v, _ -> %{vendor: v, ready: false, state: :login_found} end,
          computer_name: "Studio Mac",
          always_on?: false,
          enabled?: fn -> true end,
          computers: fn -> {:ok, []} end,
          os_home: root,
          home: private,
          protected: []
        ]

    assert {:ok, s, _hello} = Service.open(@who, opts)
    assert {:ok, _} = Service.call(s, request(s, "continue", %{"expected_rev" => 0}))
    clock = :counters.new(1, [])
    :counters.put(clock, 1, 1_797_400_000)
    TerminalSession.reached!(s, clock: fn -> :counters.get(clock, 1) end) |> Map.put(:at, clock)
  end

  defp call(ctx, op, attrs) do
    asked = Map.merge(%{"task_id" => ctx.task_id}, attrs)
    Service.call(ctx.s, request(ctx.s, op, asked))
  end

  # A reply holds to the schema of its request's result, which names every field.
  defp reply(ctx, op, attrs \\ %{}) do
    assert {:ok, reply} = call(ctx, op, attrs)
    name = if op == "decision", do: "coding_decision_card", else: "coding_#{op}_result"
    assert WireSchema.errors(reply, WireSchema.ref(name), @schema) == [], op
    reply
  end

  defp chosen(card, kind, more \\ %{}) do
    choice = Enum.find(card["choices"], &(&1["kind"] == kind))
    given = Map.take(card, ~w(turn_id decision_id digest))
    # A revision that is long past: the terminal's own steps move the row's.
    Map.merge(Map.merge(given, %{"choice_id" => choice["id"], "expected_rev" => 1}), more)
  end

  defp card(ctx, id), do: reply(ctx, "decision", %{"decision_id" => id})

  # An answer that an app waits for, once it is with the asker.
  defp answering(ctx, id, kind) do
    given = chosen(card(ctx, id), kind)
    answer = Task.async(fn -> call(ctx, "answer", given) end)
    assert_receive {:terminal_request, ^id, {:answer, _choice}}
    answer
  end

  defp unconfirmed(ctx, id, kind) do
    answer = answering(ctx, id, kind)
    :ok = TerminalRequests.unconfirmed(ctx.holder, id)
    Task.await(answer, @bound)
  end

  # Of an unanswered card the last but one is what Claude Code was told, if anything. The
  # last is the call, where the record said which it was.
  defp ended(ctx, id, outcome, by_or_given, call \\ nil)

  defp ended(ctx, id, :unanswered, given, call) do
    ending = %{outcome: :unanswered, by: nil, reason: nil, given: given, call: call}
    TerminalRequests.ended(ctx.holder, id, ending)
  end

  defp ended(ctx, id, outcome, by, call) do
    ending = %{outcome: outcome, by: by, reason: nil, call: call}
    TerminalRequests.ended(ctx.holder, id, ending)
  end

  # As an app gets a refusal.
  defp told({:error, reason}), do: Protocol.error("r1", reason)

  test "an app that opens the session reads its cards beside the terminal's own turn", ctx do
    # A first card, now over, has the turn of the session's record in the store.
    first = TerminalSession.ask!(ctx, "call-figs", %{"command" => "wc -l figs.txt"})
    :ok = ended(ctx, first, :allowed, :terminal)
    before = reply(ctx, "open")
    pears = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    plums = TerminalSession.ask!(ctx, "call-plums", %{"command" => "wc -l plums.txt"})

    opened = reply(ctx, "open")
    turn = opened["active_turn_id"]
    assert is_binary(turn)
    assert %{"activity" => "needs_answer", "needs_input" => true, "holder" => "external"} = opened
    assert opened["allowed_actions"] == ~w(open history answer fork)
    # The replies stay the terminal's, so an app goes on following its steps.
    refute Map.has_key?(opened, "turn_id")
    assert opened["tail"] == true
    assert [%{"decision_id" => ^pears} = first, %{"decision_id" => ^plums}] = opened["pending"]
    assert Enum.map(opened["pending"], & &1["turn_id"]) == [turn, turn]
    assert Enum.map(opened["pending"], & &1["asked_in"]) == ["terminal", "terminal"]
    assert %{"kind" => "command", "detail" => "wc -l pears.txt"} = first
    # The session's history has no step for either yet. An app is told so, key and all.
    assert for(card <- opened["pending"], do: Map.fetch(card, "item_id")) == [
             {:ok, nil},
             {:ok, nil}
           ]

    assert Enum.map(first["choices"], & &1["kind"]) == ~w(allow_once deny)
    refute Map.has_key?(opened, "unconfirmed")

    live = reply(ctx, "live", %{"after_seq" => 0})
    assert %{"tail" => true, "turn_id" => nil, "items" => []} = live
    refute Map.has_key?(live, "unconfirmed")
    assert live["pending"] == opened["pending"]
    assert card(ctx, pears) == first

    # What the row had before it has still, but for what a card decides.
    moved = ~w(activity needs_input active_turn_id allowed_actions revision pending)
    assert Map.drop(opened, moved) == Map.drop(before, moved)
  end

  # The holder is done with a card whose ending the store could not take, and the store
  # has it as waiting until it can.
  test "a card is shown under the turn that waits now, whatever an earlier one left", ctx do
    first = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    earlier = reply(ctx, "open")["active_turn_id"]

    TerminalSession.change!(ctx, """
    CREATE TRIGGER no_end BEFORE UPDATE OF state ON coding_questions
      WHEN new.state='resolved' BEGIN SELECT RAISE(ABORT,'no room'); END
    """)

    :ok = ended(ctx, first, :allowed, :terminal)
    next = Map.put(ctx, :prompt, "4a10ffff-0b1c-4d2e-8f3a-9a7c5e1d000f")
    second = TerminalSession.ask!(next, "call-plums", %{"command" => "wc -l plums.txt"})
    states = "SELECT decision_id,state FROM coding_questions ORDER BY rowid"
    left = {:ok, [[first, "pending"], [second, "pending"]]}
    assert TerminalSession.read(ctx, states) == left

    opened = reply(ctx, "open")
    assert %{"activity" => "needs_answer", "active_turn_id" => turn} = opened
    assert turn != earlier
    assert [%{"decision_id" => ^second, "turn_id" => ^turn}] = opened["pending"]
    assert reply(ctx, "live")["pending"] == opened["pending"]
    # And it can be answered.
    answer = answering(ctx, second, "allow_once")
    :ok = TerminalRequests.unconfirmed(ctx.holder, second)
    assert %{code: "outcome_unknown"} = told(Task.await(answer, @bound))
  end

  # The session was read a moment before its cards: its next view has them.
  test "a card of another turn than the row's is not shown", ctx do
    id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    turn = card(ctx, id)["turn_id"]
    task = %{terminal_cards: true, task_id: ctx.task_id, agent: "claude", active_turn_id: turn}
    shown = &TerminalCards.laid(%{pending: []}, ctx.s, &1).pending
    assert [%{decision_id: ^id}] = shown.(task)
    assert shown.(%{task | active_turn_id: "another-turn"}) == []
    assert shown.(%{task | active_turn_id: nil}) == []
  end

  # A card is asked for in an approved folder alone, and outlives the approval. The app is one
  # that says it can show a run's session whose folder waits (`runs_v`, `Coding.AppWords`).
  test "a card in a run's session is not shown once its folder is approved no more", ctx do
    ctx = put_in(ctx.s.opts[:draws_runs], true)
    id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    :ok = of_run!(ctx)
    for op <- ~w(open live), do: assert([%{"decision_id" => ^id}] = reply(ctx, op)["pending"])

    {:ok, %{revision: rev}} = catalog(ctx, {:folder, ctx.s, ctx.listed.folder_id})
    taken_back = %{"folder_id" => ctx.listed.folder_id, "expected_rev" => rev}
    assert {:ok, _} = Service.call(ctx.s, request(ctx.s, "ungrant", taken_back))
    for op <- ~w(open live), do: assert(reply(ctx, op)["pending"] == [])
    assert {:ok, %{cards: [%{decision_id: ^id}]}} = held(ctx)
  end

  defp catalog(ctx, op), do: MachineStore.operation({:catalog, op}, server: ctx.store)
  defp held(ctx), do: TerminalRequests.open(ctx.holder, ctx.s, ctx.task_id)

  # As an engine leaves it that went away before its run's turn had a name: what the terminal
  # then did there can be that turn, so the session is still the run's (`Store.Segments`).
  defp of_run!(ctx) do
    run = %{
      id: "hr_pear",
      vendor: "claude",
      status: "starting",
      worktree_root: ctx.folder,
      lock_roots: [ctx.folder],
      origin_kind: "chat",
      origin_session_id: "main-1"
    }

    admit = {:one_shot, ctx.s.executor_id, {:start, run, OneShot.claim(run, ctx.s.home, 4)}}
    assert {:ok, :reserved} = MachineStore.operation(admit, server: ctx.store)

    TerminalSession.change!(ctx, """
    INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at,ended_at)
      SELECT 'turn-run',task_id,0,thread_id,'chat:main-1','start','unknown',0,0
      FROM coding_threads WHERE native_id='#{ctx.native_id}';
    UPDATE coding_runs SET turn_id='turn-run' WHERE run_id='hr_pear';
    UPDATE coding_threads SET source='one_shot',holder='unknown' WHERE native_id='#{ctx.native_id}';
    """)
  end

  test "cards too long to come together come as headers, and each whole by its ID", ctx do
    long = String.duplicate("a", 6_000)
    pears = TerminalSession.ask!(ctx, "call-pears", %{"command" => "echo #{long}"})
    plums = TerminalSession.ask!(ctx, "call-plums", %{"command" => "echo b#{long}"})

    for op <- ~w(open live) do
      pending = reply(ctx, op)["pending"]
      assert [%{"decision_id" => ^pears} = header, %{"decision_id" => ^plums}] = pending
      assert %{"must_open" => true, "asked_in" => "terminal", "kind" => "command"} = header
      refute Map.has_key?(header, "detail")
      assert Map.delete(header, "must_open") == Map.take(card(ctx, pears), Map.keys(header))
    end
  end

  test "an answer the record shows comes back as taken, and the card is gone", ctx do
    id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    whole = card(ctx, id)
    answer = answering(ctx, id, "allow_once")
    # On its way: in neither list, and nothing says that the session waits.
    opened = reply(ctx, "open")
    assert opened["pending"] == []
    refute Map.has_key?(opened, "unconfirmed")
    assert %{"active_turn_id" => nil, "activity" => "open_elsewhere"} = opened
    :ok = ended(ctx, id, :allowed, :app)
    assert Task.await(answer, @bound) == {:ok, %{"accepted" => true}}

    # Fermix can give the harness one answer to a request, and gave it.
    assert %{code: "already_resolved", message: @answered} =
             told(call(ctx, "answer", chosen(whole, "deny")))

    refute_received {:terminal_request, ^id, _another}

    assert %{code: "expired_decision"} = told(call(ctx, "decision", %{"decision_id" => id}))
    assert reply(ctx, "live")["pending"] == []
  end

  # A rename has the session's place among Fermix's turns while Claude Code takes the name
  # (`Rename`), and no turn runs there.
  test "an answer reaches the terminal while the session is being renamed", ctx do
    id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    renames = {Live, {ctx.s, ctx.task_id, self()}}
    {:ok, _owner} = DynamicSupervisor.start_child(ctx.s.opts[:sessions], renames)
    answer = answering(ctx, id, "allow_once")
    :ok = ended(ctx, id, :allowed, :app)
    assert Task.await(answer, @bound) == {:ok, %{"accepted" => true}}
  end

  test "an answer that nothing confirms is in a list of its own until its card ends", ctx do
    pears = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    plums = TerminalSession.ask!(ctx, "call-plums", %{"command" => "wc -l plums.txt"})
    figs = TerminalSession.ask!(ctx, "call-figs", %{"command" => "wc -l figs.txt"})
    turn = card(ctx, pears)["turn_id"]
    title = card(ctx, plums)["title"]

    :counters.put(ctx.at, 1, 1_797_400_050)
    told = told(unconfirmed(ctx, plums, "allow_once"))
    assert %{code: "outcome_unknown", message: @unconfirmed} = told
    :counters.put(ctx.at, 1, 1_797_400_070)
    assert %{message: @unconfirmed} = told(unconfirmed(ctx, pears, "deny"))

    for op <- ~w(open live) do
      reply = reply(ctx, op)
      assert Enum.map(reply["pending"], & &1["decision_id"]) == [figs]

      # The oldest card first, whichever was answered first, and nobody is named.
      assert reply["unconfirmed"] == [
               %{
                 "decision_id" => pears,
                 "turn_id" => turn,
                 "title" => title,
                 "answer" => "deny",
                 "answered_at" => 1_797_400_070,
                 "message" => @unconfirmed
               },
               %{
                 "decision_id" => plums,
                 "turn_id" => turn,
                 "title" => title,
                 "answer" => "allow_once",
                 "answered_at" => 1_797_400_050,
                 "message" => @unconfirmed
               }
             ]
    end

    assert %{code: "already_resolved", message: @answered} =
             told(call(ctx, "decision", %{"decision_id" => pears}))

    # With no card that waits, the session is the terminal's own.
    :ok = ended(ctx, figs, :allowed, :terminal)
    opened = reply(ctx, "open")
    assert %{"active_turn_id" => nil, "activity" => "open_elsewhere", "pending" => []} = opened
    assert [%{"decision_id" => ^pears}, %{"decision_id" => ^plums}] = opened["unconfirmed"]

    :ok = ended(ctx, pears, :denied, :app)
    :ok = ended(ctx, plums, :unanswered, :allow_once)
    refute Map.has_key?(reply(ctx, "open"), "unconfirmed")
    refute Map.has_key?(reply(ctx, "live"), "unconfirmed")
  end

  test "an answer that lost to the terminal says that the request waits no more", ctx do
    id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    answer = answering(ctx, id, "deny")
    :ok = ended(ctx, id, :allowed, :terminal)
    assert %{code: "already_resolved", message: @answered} = told(Task.await(answer, @bound))
  end

  test "an answer is for the card as it was shown", ctx do
    id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    card = card(ctx, id)
    refused = fn more -> told(call(ctx, "answer", chosen(card, "allow_once", more))).code end
    assert refused.(%{"digest" => String.duplicate("0", 64)}) == "changed_action"
    assert refused.(%{"turn_id" => "another-turn"}) == "wrong_turn"
    assert refused.(%{"choice_id" => "another-choice"}) == "invalid_choice"
    refute_received {:terminal_request, _, _}
    assert reply(ctx, "live")["pending"] == [card]
  end

  @question %{
    "questions" => [
      %{
        "question" => "Which rows?",
        "options" => [%{"label" => "Odd"}, %{"label" => "Even"}],
        "multiSelect" => true
      },
      %{"question" => "Which ladder?", "options" => [%{"label" => "The long one"}]}
    ]
  }

  # `command`, for which Claude Code suggests a rule for the session, and one to save.
  defp ruled(ctx, call, command) do
    suggested =
      for destination <- ["session", "localSettings"] do
        rule = %{"toolName" => "Bash", "ruleContent" => command}
        kept = %{"type" => "addRules", "behavior" => "allow", "destination" => destination}
        Map.put(kept, "rules", [rule])
      end

    ctx |> Map.put(:suggested, suggested) |> TerminalSession.ask!(call, %{"command" => command})
  end

  test "a rule of a terminal's card is shown before it is saved, as a turn's own is", ctx do
    id = ruled(ctx, "call-pears", "wc -l pears.txt")
    card = card(ctx, id)
    assert Enum.map(card["choices"], & &1["kind"]) == ~w(allow_once allow_session save_rule deny)

    # Only a rule that is saved has a preview, and no answer saves one without it.
    for {op, kind, code} <- [
          {"rule_preview", "allow_once", "invalid_choice"},
          {"rule_preview", "allow_session", "invalid_choice"},
          {"answer", "save_rule", "confirmation_required"}
        ],
        do: assert(%{code: ^code} = told(call(ctx, op, chosen(card, kind))))

    shown = reply(ctx, "rule_preview", chosen(card, "save_rule", %{"expected_rev" => 3}))
    assert %{"decision_id" => ^id, "confirmation_id" => proof, "rule" => rule} = shown
    assert %{"match" => "Bash(wc -l pears.txt)", "destination" => _, "impact" => _} = rule
    refute_received {:terminal_request, _, _}

    # The row moved on between the two, as it does with the terminal's own steps.
    confirmed = chosen(card, "save_rule", %{"expected_rev" => 5, "confirmation_id" => proof})
    answer = Task.async(fn -> call(ctx, "answer", confirmed) end)
    assert_receive {:terminal_request, ^id, {:answer, %{kind: :save_rule}}}
    :ok = ended(ctx, id, :allowed, :app)
    assert Task.await(answer, @bound) == {:ok, %{"accepted" => true}}

    assert %{code: "already_resolved", message: @answered} =
             told(call(ctx, "rule_preview", chosen(card, "save_rule")))
  end

  test "a rule of a card that nobody holds any more is not shown", ctx do
    id = ruled(ctx, "call-pears", "wc -l pears.txt")
    asked = chosen(card(ctx, id), "save_rule")
    :ok = stop_supervised(TerminalRequests)
    assert %{code: "expired_decision"} = told(call(ctx, "rule_preview", asked))
  end

  test "a question and a plan of a terminal are answered as a turn's own are", ctx do
    id = TerminalSession.ask!(ctx, "call-which", "AskUserQuestion", @question)
    card = card(ctx, id)
    assert %{"kind" => "question", "asked_in" => "terminal", "fields" => [rows, ladder]} = card
    assert card["detail"] == "Choose an answer or type a reply."
    assert Enum.map(card["choices"], & &1["kind"]) == ~w(submit deny)
    assert %{code: "answer_required"} = told(call(ctx, "answer", chosen(card, "submit")))

    picked = %{"field_id" => rows["field_id"], "value" => Enum.map(rows["options"], & &1["id"])}
    typed = %{"field_id" => ladder["field_id"], "value" => "None of them"}
    given = chosen(card, "submit", %{"answers" => [picked, typed]})
    answer = Task.async(fn -> call(ctx, "answer", given) end)
    assert_receive {:terminal_request, ^id, {:answer, %{kind: :submit, answers: answers}}}
    assert answers == %{"Which rows?" => ["Odd", "Even"], "Which ladder?" => "None of them"}
    :ok = ended(ctx, id, :allowed, :app)
    assert Task.await(answer, @bound) == {:ok, %{"accepted" => true}}

    plan = "## Plan\n\n1. Count row 12\n"
    id = TerminalSession.ask!(ctx, "call-plan", "ExitPlanMode", %{"plan" => plan})
    assert %{"kind" => "plan", "detail" => ^plan, "asked_in" => "terminal"} = card(ctx, id)
    labels = for choice <- card(ctx, id)["choices"], do: {choice["kind"], choice["label"]}
    assert labels == [{"allow_once", "Approve plan"}, {"deny", "Deny"}]
    answer = answering(ctx, id, "allow_once")
    :ok = ended(ctx, id, :allowed, :app)
    assert Task.await(answer, @bound) == {:ok, %{"accepted" => true}}
  end

  test "an answer that nothing confirms is named by what it does", ctx do
    for {kind, n} <- Enum.with_index(~w(allow_once allow_session save_rule submit deny)) do
      id = answerable(ctx, kind, "call-#{n}")
      card = card(ctx, id)
      answer = Task.async(fn -> call(ctx, "answer", whole(ctx, card, kind)) end)
      assert_receive {:terminal_request, ^id, {:answer, _given}}
      :ok = TerminalRequests.unconfirmed(ctx.holder, id)
      assert %{code: "outcome_unknown"} = told(Task.await(answer, @bound))
      [entry] = reply(ctx, "live")["unconfirmed"]
      assert %{"decision_id" => ^id, "answer" => ^kind} = entry
      assert reply(ctx, "open")["unconfirmed"] == [entry]
      :ok = ended(ctx, id, :unanswered, String.to_existing_atom(kind))
    end
  end

  defp answerable(ctx, "submit", call),
    do: TerminalSession.ask!(ctx, call, "AskUserQuestion", @question)

  defp answerable(ctx, _kind, call), do: ruled(ctx, call, "wc -l #{call}.txt")

  # An answer with all that its choice needs.
  defp whole(ctx, card, "save_rule") do
    shown = reply(ctx, "rule_preview", chosen(card, "save_rule"))
    chosen(card, "save_rule", Map.take(shown, ["confirmation_id"]))
  end

  defp whole(_ctx, card, "submit") do
    typed = for field <- card["fields"], do: %{"field_id" => field["field_id"], "value" => "Odd"}
    [%{"options" => [odd, _]} | _] = card["fields"]

    chosen(card, "submit", %{
      "answers" => List.update_at(typed, 0, &%{&1 | "value" => [odd["id"]]})
    })
  end

  defp whole(_ctx, card, kind), do: chosen(card, kind)

  # The home asks before it tells the owner's phone of a request.
  test "the home's notice of a request holds while the request can be answered", ctx do
    asks = &Sync.watch(ctx.s, %{"check" => "request", "task_id" => ctx.task_id, "subject" => &1})
    id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    assert asks.(id) == {:ok, %{"active" => true}}
    assert asks.("another-card") == {:ok, %{"active" => false}}
    _answer = answering(ctx, id, "allow_once")
    assert asks.(id) == {:ok, %{"active" => false}}
    :ok = ended(ctx, id, :allowed, :app)
    assert asks.(id) == {:ok, %{"active" => false}}
  end

  # Claude Code's list of who holds a session is read only now and then, so what is
  # stored can be from before the request.
  for {name, holder, quiet} <- [{"nothing", "unknown", 0}, {"a hold at rest", "external", 1}] do
    test "no turn of Fermix's starts beside a request, and #{name} is stored of the hold", ctx do
      TerminalSession.change!(ctx, """
      UPDATE coding_threads SET holder='#{unquote(holder)}',quiet=#{unquote(quiet)}
      """)

      send = fn ->
        rev = reply(ctx, "open")["revision"]
        words = %{"intent" => "continue", "text" => "And the figs", "expected_rev" => rev}
        told(call(ctx, "turn", words))
      end

      id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
      active = "This session is active elsewhere. Follow it here and answer where it started."
      assert %{code: "external_writer", message: ^active} = send.()
      unconfirmed(ctx, id, "allow_once")
      assert %{code: "external_writer", message: ^active} = send.()
      # Once it is over, the stored hold decides again.
      :ok = ended(ctx, id, :allowed, :app)
      refute reply(ctx, "open")["restriction"] == "external_writer"
    end
  end

  # The turn is the terminal's, and so is its Stop.
  test "no Stop and no steer of Fermix's reaches the turn a request waits in", ctx do
    id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    turn = card(ctx, id)["turn_id"]

    refused = fn ->
      for op <- ~w(cancel steer) do
        rev = reply(ctx, "open")["revision"]
        words = if op == "steer", do: %{"text" => "And the figs"}, else: %{}
        told(call(ctx, op, Map.merge(words, %{"turn_id" => turn, "expected_rev" => rev}))).code
      end
    end

    assert refused.() == ~w(operation_failed operation_failed)
    unconfirmed(ctx, id, "allow_once")
    assert refused.() == ~w(operation_failed operation_failed)
    # The card is as it was.
    assert [%{"decision_id" => ^id}] = reply(ctx, "live")["unconfirmed"]
    refute_received {:terminal_request, ^id, _}
  end

  # The home answers one request once, whatever became of the card since.
  test "an answer sent again under its own ID is told what the first one came to", ctx do
    pears = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    plums = TerminalSession.ask!(ctx, "call-plums", %{"command" => "wc -l plums.txt"})
    figs = TerminalSession.ask!(ctx, "call-figs", %{"command" => "wc -l figs.txt"})
    asked = &request(ctx.s, "answer", Map.put(chosen(card(ctx, &1), &2), "task_id", ctx.task_id))
    send = &Service.call(ctx.s, &1)

    # One that nothing confirmed, before its card ends and after.
    first = asked.(pears, "allow_once")
    answer = Task.async(fn -> send.(first) end)
    assert_receive {:terminal_request, ^pears, {:answer, %{kind: :allow_once}}}
    :ok = TerminalRequests.unconfirmed(ctx.holder, pears)
    assert %{code: "outcome_unknown", message: @unconfirmed} = told(Task.await(answer, @bound))
    general = Protocol.error("r1", :outcome_unknown)
    assert told(send.(first)) == general
    :ok = ended(ctx, pears, :allowed, :app)
    assert told(send.(first)) == general

    # One that came too late, and one that was refused for what it said.
    late = asked.(plums, "allow_once")
    :ok = ended(ctx, plums, :allowed, :terminal)
    assert %{code: "already_resolved", message: @answered} = told(send.(late))
    assert %{code: "previously_rejected"} = told(send.(late))
    wrong = %{asked.(figs, "deny") | "digest" => String.duplicate("0", 64)}
    assert %{code: "changed_action"} = told(send.(wrong))
    assert %{code: "previously_rejected"} = told(send.(wrong))

    # One that was taken.
    taken = asked.(figs, "deny")
    answer = Task.async(fn -> send.(taken) end)
    assert_receive {:terminal_request, ^figs, {:answer, %{kind: :deny}}}
    :ok = ended(ctx, figs, :denied, :app)
    assert Task.await(answer, @bound) == {:ok, %{"accepted" => true}}
    assert send.(taken) == {:ok, %{"accepted" => true}}
    refute_received {:terminal_request, _, _}
  end

  test "a session keeps its name while a request waits in it", ctx do
    named = fn ->
      rev = reply(ctx, "open")["revision"]
      told(call(ctx, "update", %{"title" => "Plum count", "expected_rev" => rev}))
    end

    id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    assert %{code: "turn_active"} = named.()
    unconfirmed(ctx, id, "allow_once")
    assert %{code: "external_writer"} = named.()
    assert reply(ctx, "open")["title"] == "Pear count"
  end

  test "an app keeps the session shown while it reads it, as any open one", ctx do
    shown =
      start_supervised!(
        {Shown,
         name: nil,
         harness: "claude",
         store: ctx.store,
         registry: ctx.s.opts[:registry],
         task_supervisor: start_supervised!(Task.Supervisor),
         holds: fn "claude", _opts -> {:ok, ClaudeHost.holds([])} end,
         now: fn -> :counters.get(ctx.at, 1) end,
         every_ms: 3_600_000}
      )

    ctx = put_in(ctx.s.opts[:shown], shown)
    kept = fn -> shown |> :sys.get_state() |> Map.fetch!(:leases) |> Map.values() end
    id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    reply(ctx, "open")
    [first] = kept.()
    :counters.put(ctx.at, 1, 1_797_400_500)
    reply(ctx, "live")
    assert kept.() == [first + 500]
    unconfirmed(ctx, id, "allow_once")
    :counters.put(ctx.at, 1, 1_797_400_900)
    reply(ctx, "live")
    assert kept.() == [first + 900]
  end

  # What the session's record has of a call that a hook refused, ours or another's.
  defp refused(ctx, call) do
    made = TerminalSession.call(ctx, call, "Bash", %{"command" => "wc -l pears.txt"})
    TerminalSession.write!(ctx, [made, TerminalSession.result(ctx, :denied_by_hook, call)])
  end

  defp step(items, call), do: for(%{"item_id" => ^call} = item <- items, do: item["status"])

  test "a step the owner denied from an app reads so in history, and no other does", ctx do
    turned_down = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    # The record has the refusal after the answer went out, with no word yet on its card.
    answer = answering(ctx, turned_down, "deny")
    refused(ctx, "call-pears")
    refused(ctx, "call-plums")
    history = fn -> reply(ctx, "history", %{})["items"] end
    # The price of a card that waits for no line of its call: which one it was is known a
    # moment later.
    assert step(history.(), "call-pears") == [nil, "failed"]
    :ok = ended(ctx, turned_down, :denied, :app, "call-pears")
    assert Task.await(answer, @bound) == {:ok, %{"accepted" => true}}
    assert step(history.(), "call-pears") == [nil, "declined"]
    assert step(history.(), "call-plums") == [nil, "failed"]
    opened = reply(ctx, "open", %{"history" => true})
    assert step(opened["history"]["items"], "call-pears") == [nil, "declined"]
  end

  # The terminal's own answer came first, and the call failed by itself.
  test "a step the terminal allowed before the owner's no reached it reads as it ended", ctx do
    id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    answer = answering(ctx, id, "deny")
    refused(ctx, "call-pears")
    history = fn -> reply(ctx, "history", %{})["items"] end
    assert step(history.(), "call-pears") == [nil, "failed"]
    :ok = ended(ctx, id, :allowed, :terminal, "call-pears")
    assert %{code: "already_resolved"} = told(Task.await(answer, @bound))
    assert step(history.(), "call-pears") == [nil, "failed"]
  end

  # Which call it was is with nobody then.
  test "a step denied as the engine went reads as the record has it", ctx do
    id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    unconfirmed(ctx, id, "deny")
    refused(ctx, "call-pears")
    :ok = stop_supervised(TerminalRequests)
    again = [name: nil, store: ctx.store, registry: ctx.s.opts[:registry]]
    holder = start_supervised!({TerminalRequests, again})
    # Its first act is to end what the one before held.
    :sys.get_state(holder)
    sql = "SELECT state FROM coding_questions WHERE decision_id=?"
    assert TerminalSession.read(ctx, sql, [id]) == {:ok, [["expired"]]}
    assert step(reply(ctx, "history", %{})["items"], "call-pears") == [nil, "failed"]
  end

  # An engine that stops in order ends its cards so, and so do the ten minutes.
  test "a step the owner denied reads so where nothing says what came of the answer", ctx do
    id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    unconfirmed(ctx, id, "deny")
    refused(ctx, "call-pears")
    :ok = ended(ctx, id, :unanswered, :deny, "call-pears")
    assert step(reply(ctx, "history", %{})["items"], "call-pears") == [nil, "declined"]
  end

  test "a step that no app's answer denied reads as the record has it", ctx do
    allowed = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    lost = TerminalSession.ask!(ctx, "call-plums", %{"command" => "wc -l plums.txt"})
    theirs = TerminalSession.ask!(ctx, "call-figs", %{"command" => "wc -l figs.txt"})
    # The terminal's own no was there before the app's.
    unconfirmed(ctx, theirs, "deny")
    # An app's was taken, and Claude Code never had it.
    untold = TerminalSession.ask!(ctx, "call-sloes", %{"command" => "wc -l sloes.txt"})
    answer = answering(ctx, untold, "deny")
    :ok = ended(ctx, untold, :unanswered, nil, "call-sloes")
    assert %{code: "outcome_unknown"} = told(Task.await(answer, @bound))
    :ok = ended(ctx, allowed, :allowed, :app, "call-pears")
    :ok = ended(ctx, lost, :unanswered, nil, "call-plums")
    :ok = ended(ctx, theirs, :denied, :terminal, "call-figs")
    calls = ~w(call-pears call-plums call-figs call-sloes)
    Enum.each(calls, &refused(ctx, &1))
    items = reply(ctx, "history", %{})["items"]
    for call <- calls, do: assert(step(items, call) == [nil, "failed"])
  end

  # The tail of the app that has the session open. Its timer is far away, so each
  # look at the record is one that a test asks for.
  defp followed(ctx) do
    vendor = Keyword.put(ctx.s.opts[:vendor_opts], :every_ms, 3_600_000)
    ctx = put_in(ctx.s.opts[:vendor_opts], vendor)
    assert %{"tail" => true} = reply(ctx, "open")
    %{home: home, executor_id: executor, owner: owner, actor: actor, stream: stream} = ctx.s
    key = {:tail, home, executor, owner, actor, stream, ctx.task_id}
    [{tail, _}] = Registry.lookup(ctx.s.opts[:active], key)
    Map.put(ctx, :tail, tail)
  end

  # The read it starts hands the tail what it found before it ends.
  defp looked(%{tail: tail}) do
    {token, _timer} = :sys.get_state(tail).tick
    send(tail, {:tick, token})

    with {reader, _monitor, _kind} <- :sys.get_state(tail).reading do
      ref = Process.monitor(reader)
      assert_receive {:DOWN, ^ref, :process, ^reader, _}, @bound
    end

    :sys.get_state(tail)
  end

  # Claude Code goes on after a refusal, and what it writes then is read after the ending.
  defp goes_on(ctx, uuid) do
    TerminalSession.write!(ctx, TerminalSession.prompt(ctx, uuid, "And the plums"))
    looked(ctx)
  end

  test "an app that follows the session reads the step as denied from its card's end on", ctx do
    ctx = followed(ctx)
    id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    answer = answering(ctx, id, "deny")
    refused(ctx, "call-pears")
    :ok = ended(ctx, id, :denied, :app, "call-pears")
    assert Task.await(answer, @bound) == {:ok, %{"accepted" => true}}
    refused(ctx, "call-plums")
    looked(ctx)
    live = reply(ctx, "live")
    assert step(live["items"], "call-pears") == ~w(declined declined)
    assert step(live["items"], "call-plums") == ~w(failed failed)
    # What is read later has nothing to add to either.
    goes_on(ctx, "4a10eeee-0b1c-4d2e-8f3a-9a7c5e1d000e")
    more = reply(ctx, "live", %{"after_seq" => live["seq"]})["items"]
    assert [%{"kind" => "user"}] = more
  end

  # It can read the refusal in the moment before the card has ended.
  test "and one that read it before that has it as denied with what comes next", ctx do
    ctx = followed(ctx)
    id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    answer = answering(ctx, id, "deny")
    refused(ctx, "call-plums")
    refused(ctx, "call-pears")
    looked(ctx)
    live = reply(ctx, "live")
    assert step(live["items"], "call-pears") == ~w(failed failed)
    :ok = ended(ctx, id, :denied, :app, "call-pears")
    assert Task.await(answer, @bound) == {:ok, %{"accepted" => true}}
    goes_on(ctx, "4a10eeee-0b1c-4d2e-8f3a-9a7c5e1d000e")

    # Both rows of the step come again, as they were but for that word.
    more = reply(ctx, "live", %{"after_seq" => live["seq"]})["items"]
    assert step(more, "call-pears") == ~w(declined declined)
    assert step(more, "call-plums") == []
    marked = ~w(status seq)
    before = for %{"item_id" => "call-pears"} = item <- live["items"], do: Map.drop(item, marked)
    now = for %{"item_id" => "call-pears"} = item <- more, do: Map.drop(item, marked)
    assert now == before

    # Once, and no more with what is read after that.
    seq = Enum.max(for item <- more, do: item["seq"])
    goes_on(ctx, "4a10eeee-0b1c-4d2e-8f3a-9a7c5e1d000f")
    later = reply(ctx, "live", %{"after_seq" => seq})["items"]
    assert [%{"kind" => "user"}] = later
  end

  # The steps it has just read, and those before them that can have become the owner's no.
  test "each look asks the store once which steps an app's answer denied", ctx do
    ctx = followed(ctx)
    refused(ctx, "call-pears")
    looked(ctx)
    1 = :erlang.trace(ctx.store, true, [:receive])
    refused(ctx, "call-plums")
    looked(ctx)
    1 = :erlang.trace(ctx.store, false, [:receive])
    store = ctx.store
    told = :erlang.trace_delivered(store)
    assert_receive {:trace_delivered, ^store, ^told}
    assert [calls] = asked_of_store()
    assert Enum.sort(calls) == ["call-pears", "call-plums"]
  end

  # The calls that each of those questions named.
  defp asked_of_store do
    receive do
      {:trace, _, :receive, {:"$gen_call", _, {:sql, :operation, [{:turn, {:terminal, op}}]}}} ->
        {:denied, _task, calls} = op
        [calls | asked_of_store()]
    after
      0 -> []
    end
  end

  # The home of the computer, which takes in what its store tells it, as an engine's does.
  defp following(ctx) do
    {:ok, _} = Registry.register(ctx.s.opts[:registry], {:index, ctx.s.home, ctx.s.owner}, nil)
    # A phone's notice goes out over the push here, which the test receives.
    test = self()
    push = fn notice -> tap(:accepted, fn _ -> send(test, {:pushed, notice}) end) end
    opts = Keyword.merge(ctx.s.opts, name: nil, push: push)
    start_supervised!({Follow, opts})
    Map.put(ctx, :alerts, opts)
  end

  # The entries of the Code inbox, once the home has taken in what was asked or ended.
  defp inbox(ctx, seen) do
    host = ctx.s.executor_id
    assert_receive {:coding_cursor, ^host, cursor} when cursor > seen, @bound
    asked = request(ctx.s, "inbox", %{})
    assert {:ok, %{"entries" => entries, "notice_cursor" => now}} = Service.call(ctx.s, asked)
    {entries, now}
  end

  defp delivery(ctx) do
    now = System.system_time(:millisecond)
    assert {:ok, due} = Repo.coding({:delivery, {:claim, now, 5}}, server: ctx.s.repo)
    due
  end

  test "a request is in the inbox and is notified, until it cannot be answered", ctx do
    ctx = following(ctx)
    task = ctx.task_id

    ways = [
      by_app: fn id -> answering(ctx, id, "allow_once") end,
      by_terminal: fn id -> ended(ctx, id, :denied, :terminal) end,
      unanswered: fn id -> ended(ctx, id, :unanswered, nil) end
    ]

    for {way, over} <- ways, reduce: 0 do
      seen ->
        id = TerminalSession.ask!(ctx, "call-#{way}", %{"command" => "wc -l #{way}.txt"})
        assert {[%{"task_id" => ^task} = entry], opened} = inbox(ctx, seen)
        assert %{"kind" => "request", "status" => "needs_input", "subject" => ^id} = entry
        assert [%{subject: ^id} = first] = delivery(ctx)
        assert :ok = Alert.deliver(first, ctx.alerts)
        assert_received {:pushed, _}

        over.(id)
        assert {[], after_it} = inbox(ctx, opened)
        # One claimed before the end is not sent after it.
        assert :stale = Alert.deliver(first, ctx.alerts)
        refute_received {:pushed, _}
        after_it
    end
  end

  # The connections to the harness went with the engine that held them.
  test "an engine that starts again takes what the one before held out of the inbox", ctx do
    ctx = following(ctx)
    id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    assert {[%{"subject" => ^id}], opened} = inbox(ctx, 0)
    :ok = stop_supervised(TerminalRequests)
    again = [name: nil, store: ctx.store, registry: ctx.s.opts[:registry]]
    start_supervised!({TerminalRequests, again})
    assert {[], _} = inbox(ctx, opened)
    assert %{"needs_input" => false, "active_turn_id" => nil} = reply(ctx, "open")
  end

  test "a session opens without its cards where nothing holds them any more", ctx do
    id = TerminalSession.ask!(ctx, "call-pears", %{"command" => "wc -l pears.txt"})
    whole = card(ctx, id)
    :ok = stop_supervised(TerminalRequests)

    log =
      capture_log(fn ->
        opened = reply(ctx, "open")
        assert opened["pending"] == []
        refute Map.has_key?(opened, "unconfirmed")
      end)

    assert log =~ "[warning] Code shows no request for approval of a terminal session"
    assert %{code: "expired_decision"} = told(call(ctx, "answer", chosen(whole, "deny")))
  end
end
