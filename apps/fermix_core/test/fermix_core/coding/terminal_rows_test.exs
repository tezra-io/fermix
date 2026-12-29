defmodule FermixCore.Coding.TerminalRowsTest do
  @moduledoc """
  What the list says of a session whose request for approval waits in the owner's
  terminal: its row, its place in the list, and what stays the terminal's.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Repair
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.TerminalSession

  @now 1_765_432_100

  setup do
    clock = :counters.new(1, [])
    :counters.put(clock, 1, @now)
    store = CodingStore.start!(clock: fn -> :counters.get(clock, 1) end)
    Map.put(TerminalSession.list!(store: store, holder: "unknown"), :clock, clock)
  end

  defp terminal(ctx, op),
    do: MachineStore.operation({:turn, {:terminal, op}}, server: ctx.store)

  # The turn the session's record is in, as the list has it from the record too.
  defp turn(ctx) do
    {:ok, session} = terminal(ctx, {:session, "claude", ctx.native_id})
    {:ok, turn} = terminal(ctx, {:turn, session, TerminalSession.prompt_id()})
    {session, turn}
  end

  # A card of session `ctx`, as the holder asks the store for one.
  defp asked(ctx, id) do
    {session, turn} = turn(ctx)
    card = %{decision_id: id, turn_id: turn, digest: "d", request_id: "request-" <> id}
    {:ok, _at} = terminal(ctx, {:ask, session, card})
    {session, card}
  end

  defp claimed(ctx, {session, card}) do
    answer = "answer-" <> card.decision_id
    assert terminal(ctx, {:claim, session, card, "phone", answer}) == {:ok, :claimed}
  end

  defp ended(ctx, {session, card}),
    do: assert({:ok, :ended} = terminal(ctx, {:end, session, card, "resolved"}))

  defp hold(ctx, holder, quiet, exclusive) do
    TerminalSession.change!(ctx, """
    UPDATE coding_threads SET holder='#{holder}',quiet=#{quiet},exclusive=#{exclusive}
    WHERE native_id='#{ctx.native_id}'
    """)
  end

  defp page(ctx, query) do
    assert {:ok, page} = TerminalSession.catalog(ctx, {:list, ctx.source, query})
    page
  end

  defp row(ctx, query \\ %{}), do: Enum.find(page(ctx, query).rows, &(&1.task_id == ctx.task_id))

  defp details(ctx) do
    assert {:ok, task} = TerminalSession.catalog(ctx, {:open, ctx.source, ctx.task_id})
    task
  end

  defp state(ctx) do
    ids = [ctx.task_id]
    assert {:ok, names} = TerminalSession.catalog(ctx, {:names, ctx.source, ids})
    names[ctx.task_id].state
  end

  # Claude Code's list of who holds a session is read only now and then, so what is
  # stored of the hold can be older than the request, or nothing.
  for {name, holder, quiet, exclusive} <- [
        {"none", "unknown", 0, 0},
        {"one at rest", "external", 1, 0},
        {"one at rest that lets no one else write", "external", 1, 1},
        {"one at work", "external", 0, 0}
      ] do
    test "a request that waits decides the row, and the hold stored is #{name}", ctx do
      hold(ctx, unquote(holder), unquote(quiet), unquote(exclusive))
      turn(ctx)
      before = row(ctx)
      {_, card} = one = asked(ctx, "card-1")
      row = row(ctx)

      assert %{activity: "needs_answer", needs_input: true, holder: "external"} = row
      assert row.active_turn_id == card.turn_id
      assert row.allowed_actions == ~w(open history answer fork)
      # As of any session a terminal works in: it says why no message can be sent.
      assert row.restriction == "external_writer"
      assert row.revision > before.revision
      # Nothing else of it moves, and what the store alone reads stays there.
      moved = ~w(activity needs_input holder active_turn_id allowed_actions restriction revision)a
      assert Map.drop(row, moved) == Map.drop(before, moved)
      assert state(ctx) == "needs_answer"

      task = details(ctx)
      assert Map.take(task, moved) == Map.take(row, moved)
      assert is_integer(task.started_at) and is_integer(task.ended_at)

      # Answered, and nothing says yet what came of it: the turn is the terminal's.
      claimed(ctx, one)
      assert %{activity: "open_elsewhere", needs_input: false, holder: "external"} = row(ctx)
      assert %{active_turn_id: nil, restriction: "external_writer"} = row(ctx)
      assert row(ctx).allowed_actions == ~w(open history notify fork)
      assert Pages.hold(details(ctx)) == :external_writer
      assert state(ctx) == "working"
      assert row(ctx, %{filter: "active"})

      ended(ctx, one)
      assert Map.drop(row(ctx), [:revision]) == Map.drop(before, [:revision])
    end
  end

  # Left out of the list, its request would wait where nobody looks.
  test "a session a program started is in the list while a request in it waits", ctx do
    source = "UPDATE coding_threads SET source='automation' WHERE native_id='#{ctx.native_id}'"
    TerminalSession.change!(ctx, source)
    without = %{automated: false}
    assert row(ctx).automated and is_nil(row(ctx, without))
    one = asked(ctx, "card-1")
    assert %{activity: "needs_answer", automated: false} = row(ctx, without)
    claimed(ctx, one)
    ended(ctx, one)
    assert row(ctx).automated and is_nil(row(ctx, without))
  end

  test "a card that is answered leaves the row to one that waits still", ctx do
    first = asked(ctx, "card-1")
    {_, %{turn_id: turn}} = second = asked(ctx, "card-2")
    claimed(ctx, first)
    assert %{activity: "needs_answer", active_turn_id: ^turn} = row(ctx)
    claimed(ctx, second)
    assert %{activity: "open_elsewhere", active_turn_id: nil} = row(ctx)
    ended(ctx, second)
    assert %{activity: "open_elsewhere", active_turn_id: nil} = row(ctx)
  end

  # The newest turn can be another by then: one the owner sent meanwhile.
  test "a request's turn is the row's, whatever turn is the newest", ctx do
    {session, card} = asked(ctx, "card-1")
    {:ok, newer} = terminal(ctx, {:turn, session, "4a10ffff-0b1c-4d2e-8f3a-9a7c5e1d000f"})
    assert newer != card.turn_id
    assert %{activity: "needs_answer", active_turn_id: turn} = row(ctx)
    assert turn == card.turn_id
  end

  test "a question of a turn Fermix runs reads as it did", ctx do
    TerminalSession.change!(ctx, """
    INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at)
      SELECT 'own',task_id,99,thread_id,'phone','continue','needs_input',1 FROM coding_threads;
    UPDATE coding_threads SET holder='managed';
    INSERT INTO coding_questions(decision_id,task_id,turn_id,worker,digest,state,opened_at)
      SELECT 'own-card',task_id,'own','w','d','answering',1 FROM coding_threads;
    """)

    assert %{activity: "needs_answer", active_turn_id: "own", holder: "managed"} = row(ctx)
    assert row(ctx).allowed_actions == ~w(open history answer cancel)
  end

  # A call that ran beside the one that waits, `s` seconds after the last, and the look
  # the list takes at a record that grew (`Executor.Index`).
  defp grown(ctx, n, s) do
    :counters.add(ctx.clock, 1, s)
    now = :counters.get(ctx.clock, 1)
    id = "toolu_01Row#{n}"
    said = %{"timestamp" => now |> DateTime.from_unix!() |> DateTime.to_iso8601()}
    call = TerminalSession.call(ctx, id, "Bash", %{"command" => "wc -l row-#{n}.txt"})
    call = Jason.encode!(Map.merge(Jason.decode!(call), said)) <> "\n"
    result = TerminalSession.result(ctx, :allowed_by_rule, id, said)
    TerminalSession.write!(ctx, [call, TerminalSession.started(ctx, id), result])
    File.touch!(ctx.path, now)
    look(ctx)
  end

  defp look(ctx) do
    source = Map.put(ctx.source, :dir, Path.join(ctx.profile, "projects"))
    root = Path.dirname(ctx.profile)
    opts = [os_home: root, home: Path.join(root, "private"), protected: []]
    assert {:ok, %{reads: 1}} = Repair.run(source, ctx.store, opts, MapSet.new([ctx.path]), nil)
  end

  defp moves(ctx, work) do
    before = row(ctx).revision
    work.()
    row(ctx).revision - before
  end

  # How often a phone hears of the row while the terminal's turn works on beside a request.
  test "a record that grows while a request waits does not move the row line by line", ctx do
    grown(ctx, 0, 1)
    assert moves(ctx, fn -> asked(ctx, "card-1") end) > 0

    # Ten minutes, with a call every fifty seconds: each comes within the minute after
    # the last, and few of them keep the test's file work small.
    assert moves(ctx, fn -> for n <- 1..12, do: grown(ctx, n, 50) end) == 0
    assert %{activity: "needs_answer"} = row(ctx)

    # Every one of those looks took what it read to the store.
    seen = "SELECT observed_at FROM coding_threads WHERE native_id=?"
    now = :counters.get(ctx.clock, 1)
    assert TerminalSession.read(ctx, seen, [ctx.native_id]) == {:ok, [[now]]}

    # A line after a minute without one is new work, as on any row, and moves it once.
    assert moves(ctx, fn -> grown(ctx, "later", 61) end) == 1
    assert moves(ctx, fn -> grown(ctx, "after", 5) end) == 0
  end

  describe "the list" do
    # Four sessions beside the one that waits, one of them pinned, all newer than it.
    setup ctx do
      others =
        for n <- 1..4 do
          id = "7b0c2f1a-0000-4e19-9a52-00000000000#{n}"
          other = TerminalSession.add!(ctx, id, holder: "unknown")
          TerminalSession.looked!(other, %{updated_at: 10 + n})
          other
        end

      pinned = hd(others).task_id
      TerminalSession.change!(ctx, "UPDATE coding_tasks SET pinned=1 WHERE task_id='#{pinned}'")
      %{others: others}
    end

    defp paged(ctx, query, cursor \\ nil) do
      page = page(ctx, Map.merge(query, %{limit: 2, cursor: cursor}))
      ids = for row <- page.rows, do: row.task_id
      if page.next_cursor, do: ids ++ paged(ctx, query, page.next_cursor), else: ids
    end

    test "has a session that waits first, and once, whatever page it is read by", ctx do
      own = ctx.task_id
      [pinned | _] = others = for other <- ctx.others, do: other.task_id

      TerminalSession.change!(
        ctx,
        "UPDATE coding_tasks SET project_id=NULL WHERE task_id='#{own}'"
      )

      of = fn filter -> paged(ctx, %{filter: filter}) end
      filters = [nil, "active", "attention", "ungrouped", "pinned"]
      newest_first = [pinned | others |> tl() |> Enum.reverse()]
      assert Enum.map(filters, of) == [newest_first ++ [own], [], [], [own], [pinned]]

      one = asked(ctx, "card-1")
      assert Enum.map(filters, of) == [[own | newest_first], [own], [own], [own], [pinned]]
      TerminalSession.change!(ctx, "UPDATE coding_tasks SET pinned=1 WHERE task_id='#{own}'")
      assert of.("pinned") == [own, pinned]
      TerminalSession.change!(ctx, "UPDATE coding_tasks SET pinned=0 WHERE task_id='#{own}'")

      # Two wait, so a page ends after them and the next starts with none of them.
      third = Enum.at(ctx.others, 2)
      asked(third, "card-3")
      assert [first, second | rest] = paged(ctx, %{})
      assert Enum.sort([first, second]) == Enum.sort([own, third.task_id])
      assert length(rest) == 3 and own not in rest and third.task_id not in rest

      claimed(ctx, one)
      assert length(paged(ctx, %{})) == 5
      assert hd(paged(ctx, %{})) == third.task_id
      assert paged(ctx, %{filter: "attention"}) == [third.task_id]
    end

    test "goes on after a page that ended with a session that waits", ctx do
      asked(ctx, "card-1")
      first = page(ctx, %{limit: 1})
      assert [%{activity: "needs_answer"}] = first.rows
      rest = page(ctx, %{limit: 10, cursor: first.next_cursor})
      assert length(rest.rows) == 4
      refute Enum.any?(rest.rows, &(&1.task_id == ctx.task_id))
    end
  end
end
