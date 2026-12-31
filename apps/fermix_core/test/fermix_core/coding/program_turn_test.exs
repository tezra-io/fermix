defmodule FermixCore.Coding.ProgramTurnTest do
  @moduledoc """
  Turns of a harness whose sessions are in no file Fermix reads, and that cannot say that one
  of them is closed elsewhere (`FermixTestSupport.ChalkHarness`), through the real store, the
  real live owner, the real worker and the real driver. The stand-in for a program that
  speaks the Agent Client Protocol plays it: a part for each start, and another for whoever
  reads the session meanwhile.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.Sources
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.ChalkHarness
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.FakeAgy
  alias FermixTestSupport.ThirdHarness
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  # A turn starts its own process and reads its folder: a busy machine takes
  # seconds for each.
  @turn_ms 20_000
  @session "11111111-aaaa-4aaa-8aaa-000000000001"
  @copy "11111111-aaaa-4aaa-8aaa-000000000002"

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    c = CodeProjects.start!()
    source = Map.merge(c.source, %{vendor: "chalk", account_id: "a"})
    assert {:ok, :active} = catalog(c, {:activate, source})
    {:ok, %{cwd: cwd}} = Folders.folder(c.dir, c.s, c.opts)

    # What the program plays when it is next started, for each it is started for.
    parts = start_supervised!({Agent, fn -> %{} end})
    runtime = CodingDriver.options(worker: ctx.worker)
    replays = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :replays)

    opts =
      c.s.opts
      |> Keyword.merge(runtime)
      |> Keyword.merge(harnesses: [Harness.Codex, Harness.Claude, ChalkHarness])
      |> Keyword.merge(total_memory_bytes: 64 * 1024 ** 3)
      |> Keyword.delete(:holds)

    {:ok, _} = Registry.register(opts[:registry], {:index, c.s.home, c.s.owner}, :phone)

    more = [
      chalk_args: fn asked -> Agent.get(parts, & &1[asked]) || ["-c", ":"] end,
      active: opts[:active],
      replays: replays,
      worker: ctx.worker
    ]

    home = c.s.opts[:os_home]
    s = ThirdHarness.computer(%{c.s | opts: opts}, home, ~S(exec /bin/sh "$@"), more)
    %{s: s, c: c, store: c.store, source: source, dir: cwd, parts: parts}
  end

  test "a turn is in its own view while it runs, and in the session's history once it ended",
       ctx do
    first = [
      FakeAgy.thought(@session, "step-1", "Which can?"),
      ran("call-1", "completed"),
      FakeAgy.asks(@session, "ask-1", FakeAgy.command("call-2", "drain")),
      {:hear, ~s("optionId":"allow")},
      ran("call-2", "completed"),
      FakeAgy.reply(@session, "step-4", "All wet."),
      FakeAgy.ends("end_turn")
    ]

    plays(ctx, :turn, opens("session/new", @session) ++ first)

    # The program tells another reader that a step which still runs failed.
    before = [FakeAgy.asked(@session, "Water it"), FakeAgy.thought(@session, "step-1", "Which?")]
    plays(ctx, :replay, says(before ++ [ran("call-1", "completed"), ran("call-2", "failed")]))

    id = start!(ctx, "Water it")
    assert_receive {:coding_activity, _, ^id, :needs_input}, @turn_ms
    assert %{"items" => [], "next_cursor" => nil} = history(ctx, id)
    assert %{"pending" => [card], "items" => live} = view = view!(ctx, id)
    assert "call-1" in ids(live)
    answer!(ctx, view, card, "Allow", [])
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

    done = [ran("call-1", "completed"), ran("call-2", "completed")]
    plays(ctx, :replay, says(before ++ done ++ [FakeAgy.reply(@session, "step-4", "All wet.")]))
    assert %{"items" => read} = history(ctx, id)
    assert ids(read) == ["message-0", "call-1", "call-2", "step-4"]
    # Each is the item the app already has, in the turn it has it in.
    refs = for %{"item_id" => item, "turn_ref" => ref} <- live, into: %{}, do: {item, ref}
    assert [ref] = read |> Enum.map(& &1["turn_ref"]) |> Enum.uniq()
    assert refs["call-1"] == ref

    # It is one that Fermix started, so who has it open is known, whatever a look says.
    plays(ctx, :list, lists([FakeAgy.row(@session, ctx.dir, "Water", "2027-01-15T07:00:00Z")]))
    assert {:ok, _} = Sources.scan(ctx.source, ctx.store, ctx.s.opts[:vendor_opts])
    assert %{"restriction" => nil, "allowed_actions" => actions} = row!(ctx, id)
    assert "turn" in actions and "fork" in actions
  end

  test "a session started outside goes on in a copy, which is Fermix's own", ctx do
    plays(ctx, :list, lists([FakeAgy.row("slate", ctx.dir, "Slate", "2027-01-15T07:00:00Z")]))
    assert {:ok, %{changed: 1}} = Sources.scan(ctx.source, ctx.store, ctx.s.opts[:vendor_opts])
    assert [%{"restriction" => "hold_unknown"} = slate] = rows(ctx)

    ends = [FakeAgy.reply(@copy, "step-1", "Copied."), FakeAgy.ends("end_turn")]
    turn = plays(ctx, :turn, opens("session/fork", @copy) ++ ends)
    id = sent!(ctx, slate, "fork", "Go on")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    assert id != slate["task_id"]
    assert ["initialize", "session/fork", "session/prompt"] = methods(turn)
    assert %{"params" => %{"sessionId" => "slate"}} = Enum.at(FakeAgy.heard(turn), 1)

    assert %{"restriction" => nil, "allowed_actions" => actions} = row!(ctx, id)
    assert "turn" in actions
    assert %{"restriction" => "hold_unknown"} = row!(ctx, slate["task_id"])
  end

  # What another app wrote is in the session as the program opens it, so no turn goes to a
  # program that has it open from before.
  test "once another app let a session go, the next turn opens it anew", ctx do
    ends = &[FakeAgy.reply(@session, &1, "Wet."), FakeAgy.ends("end_turn")]
    first = plays(ctx, :turn, opens("session/new", @session) ++ ends.("step-1"))
    id = start!(ctx, "Water it")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

    seen(ctx, %{@session => :quiet}, 60)
    assert %{"restriction" => "held_elsewhere"} = row = row!(ctx, id)
    assert refused(ctx, row, "Drain it") == {:error, :held_elsewhere}

    seen(ctx, %{}, 120)
    second = plays(ctx, :turn, opens("session/resume", @session) ++ ends.("step-2"))
    sent!(ctx, row!(ctx, id), "continue", "Drain it")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    assert methods(first) == ["initialize", "session/new", "session/prompt"]
    assert methods(second) == ["initialize", "session/resume", "session/prompt"]
  end

  # A card is answered once. What the program could not take leaves it open.
  test "a form is answered with a number where it takes one, and without what may stay empty",
       ctx do
    form = %{
      "properties" => %{
        "rows" => %{"type" => "integer", "title" => "Rows"},
        "note" => %{"type" => "string", "title" => "Note"}
      },
      "required" => ["rows"]
    }

    steps = [
      FakeAgy.reply(@session, "step-1", "How many?"),
      FakeAgy.form(@session, "form-1", "What shall I sow?", form),
      {:hear, ~s("action":"accept")},
      FakeAgy.ends("end_turn")
    ]

    turn = plays(ctx, :turn, opens("session/new", @session) ++ steps)
    id = start!(ctx, "Sow it")
    assert_receive {:coding_activity, _, ^id, :needs_input}, @turn_ms
    assert %{"pending" => [card]} = view = view!(ctx, id)
    assert [%{"label" => "Note", "required" => false}, rows] = card["fields"]
    refute Map.has_key?(rows, "required")

    for {given, why} <- [{[], :answer_required}, {[{rows, "four"}], :invalid_answer}],
        do: assert(answered(ctx, view, card, "Answer", given) == {:error, why})

    answer!(ctx, view, card, "Answer", [{rows, "4"}])
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

    assert %{"id" => "form-1", "result" => %{"content" => %{"rows" => 4} = content}} =
             List.last(FakeAgy.heard(turn))

    assert map_size(content) == 1
  end

  # --- the program --------------------------------------------------------------

  defp plays(ctx, asked, steps) do
    launch = FakeAgy.launch(ctx.c.s.opts[:os_home], steps)
    :ok = Agent.update(ctx.parts, &Map.put(&1, asked, launch["argv"]))
    launch
  end

  # A start in which a session is opened, or copied, and is given a message.
  defp opens(method, session) do
    FakeAgy.greets() ++
      FakeAgy.answers(method, FakeAgy.opened(session)) ++ [FakeAgy.hears("session/prompt")]
  end

  defp says(steps) do
    loaded = [FakeAgy.answer(FakeAgy.opened(@session))]
    FakeAgy.greets() ++ [FakeAgy.hears("session/load")] ++ steps ++ loaded
  end

  defp lists(rows),
    do: FakeAgy.greets() ++ FakeAgy.answers("session/list", %{"sessions" => rows})

  defp ran(id, status) do
    more = FakeAgy.printed(status, "wet")
    FakeAgy.update(@session, "tool_call", FakeAgy.command(id, "water", more))
  end

  defp methods(launch), do: launch |> FakeAgy.heard() |> Enum.map(& &1["method"])

  # --- the app ------------------------------------------------------------------

  defp start!(ctx, text) do
    fields = %{"intent" => "start", "agent" => "chalk", "folder_id" => ctx.c.folder}
    send!(ctx, Map.merge(fields, %{"expected_rev" => 0, "text" => text}))
  end

  defp sent!(ctx, row, intent, text), do: send!(ctx, on_row(row, intent, text), row)

  # An app shows the menus of the place it sends to first.
  defp send!(ctx, fields, place \\ nil) do
    asked = ThirdHarness.chosen(fields, ThirdHarness.options!(ctx.s, place || fields))
    assert {:ok, %{"task_id" => id}} = Service.call(ctx.s, request(ctx.s, "turn", asked))
    id
  end

  defp refused(ctx, row, text),
    do: Service.call(ctx.s, request(ctx.s, "turn", on_row(row, "continue", text)))

  defp on_row(%{"task_id" => id, "revision" => rev}, intent, text),
    do: %{"intent" => intent, "task_id" => id, "expected_rev" => rev, "text" => text}

  defp answer!(ctx, view, card, label, given),
    do: assert({:ok, _} = answered(ctx, view, card, label, given))

  defp answered(ctx, view, card, label, given) do
    assert %{"id" => choice} = Enum.find(card["choices"], &(&1["label"] == label))

    fields = %{
      "task_id" => card["task_id"],
      "turn_id" => card["turn_id"],
      "decision_id" => card["decision_id"],
      "digest" => card["digest"],
      "choice_id" => choice,
      "expected_rev" => view["revision"]
    }

    answers =
      for {field, value} <- given, do: %{"field_id" => field["field_id"], "value" => value}

    fields = if answers == [], do: fields, else: Map.put(fields, "answers", answers)
    Service.call(ctx.s, request(ctx.s, "answer", fields))
  end

  defp history(ctx, id) do
    assert {:ok, page} = Service.call(ctx.s, request(ctx.s, "history", %{"task_id" => id}))
    page
  end

  defp view!(ctx, id) do
    assert {:ok, view} = Service.call(ctx.s, request(ctx.s, "open", %{"task_id" => id}))
    view
  end

  defp rows(ctx) do
    assert {:ok, %{"rows" => rows}} = Service.call(ctx.s, request(ctx.s, "list"))
    rows
  end

  defp row!(ctx, id) do
    assert %{} = row = Enum.find(rows(ctx), &(&1["task_id"] == id))
    row
  end

  defp ids(items), do: for(%{"item_id" => id} when is_binary(id) <- items, do: id)

  # What a look some seconds after the turn found. One from the second it ended in moves no
  # hold of it.
  defp seen(ctx, held, later) do
    read = {held, System.os_time(:second) + later}
    assert :ok = Shown.take(ctx.source, read, ctx.store, ctx.s.opts[:registry])
  end

  defp catalog(ctx, op), do: MachineStore.operation({:catalog, op}, server: ctx.store)
end
