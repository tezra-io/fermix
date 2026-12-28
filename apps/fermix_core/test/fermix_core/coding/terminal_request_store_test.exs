defmodule FermixCore.Coding.TerminalRequestStoreTest do
  @moduledoc """
  What the store keeps of a request a session makes in the owner's terminal: the
  turn it is under, its one opening and its one ending, and who may answer it.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Store.Segments
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.TerminalSession

  setup do: TerminalSession.list!()

  defp terminal(ctx, op),
    do: MachineStore.operation({:turn, {:terminal, op}}, server: ctx.store)

  defp session(ctx) do
    assert {:ok, session} = terminal(ctx, {:session, "claude", ctx.native_id})
    session
  end

  defp card(id, turn, request \\ "request-1"),
    do: %{decision_id: id, turn_id: turn, digest: "digest-" <> id, request_id: request}

  defp asked(ctx, id, request \\ "request-1") do
    s = session(ctx)
    assert {:ok, turn} = terminal(ctx, {:turn, s, TerminalSession.prompt_id()})
    card = card(id, turn, request)
    assert {:ok, at} = terminal(ctx, {:ask, s, card})
    assert is_integer(at)
    {s, card}
  end

  defp stored(ctx, id) do
    sql = "SELECT state,actor,answer_id FROM coding_questions WHERE decision_id=?"
    {:ok, rows} = TerminalSession.read(ctx, sql, [id])
    rows
  end

  defp revision(ctx) do
    {:ok, [[rev]]} =
      TerminalSession.read(ctx, "SELECT revision FROM coding_tasks WHERE task_id=?", [ctx.task_id])

    rev
  end

  defp told(ctx) do
    {:ok, changes} =
      MachineStore.operation({:journal, {:pending, ctx.source.home}}, server: ctx.store)

    for c <- changes, do: {c.kind, c.subject, c.turn_id}
  end

  describe "the session a request is for" do
    test "is the one the store has under that ID, with the record it has for it", ctx do
      assert %{
               home: "home1",
               owner: "owner",
               vendor: "claude",
               executor_id: executor,
               task_id: task,
               native_id: native,
               cwd: folder
             } = session(ctx)

      assert {executor, task, native, folder} ==
               {ctx.source.executor_id, ctx.task_id, ctx.native_id, ctx.folder}
    end

    # Its folder can be one inside a checkout: the project's settings are read from both.
    test "names the checkout its folder is in", ctx do
      assert %{root: root, cwd: root} = session(ctx)
      checkout = Path.dirname(ctx.folder)
      TerminalSession.change!(ctx, "UPDATE coding_tasks SET worktree_root='#{checkout}'")
      assert %{root: ^checkout, cwd: ^root} = session(ctx)
    end

    test "is none that Fermix does not know, has not approved or has archived", ctx do
      assert terminal(ctx, {:session, "claude", "no-such-id"}) == {:error, :unknown_session}
      assert terminal(ctx, {:session, "codex", ctx.native_id}) == {:error, :unknown_session}

      other = TerminalSession.add!(ctx, "7b0c2f1a-0000-4e19-9a52-000000000002", approved: false)
      assert terminal(ctx, {:session, "claude", other.native_id}) == {:error, :not_approved}

      TerminalSession.change!(ctx, "UPDATE coding_tasks SET archived=1")
      assert terminal(ctx, {:session, "claude", ctx.native_id}) == {:error, :archived}

      TerminalSession.change!(ctx, "UPDATE coding_sources SET coverage='missing'")
      assert terminal(ctx, {:session, "claude", ctx.native_id}) == {:error, :agent_unavailable}
    end

    test "is none that Fermix runs a turn in", ctx do
      TerminalSession.change!(ctx, "UPDATE coding_threads SET holder='managed'")
      assert terminal(ctx, {:session, "claude", ctx.native_id}) == {:error, :fermix_turn}
    end
  end

  describe "the turn a request is under" do
    test "is the one the record names, recorded once and by the ID history has for it", ctx do
      s = session(ctx)
      assert {:ok, turn} = terminal(ctx, {:turn, s, TerminalSession.prompt_id()})
      assert {:ok, ^turn} = terminal(ctx, {:turn, s, TerminalSession.prompt_id()})

      sql = "SELECT turn_id,intent,status,native_turn,cursor_end FROM coding_turns"
      ref = Segments.reference(ctx.task_id, TerminalSession.prompt_id())
      row = [turn, "external", "observed", TerminalSession.prompt_id(), ref]
      assert TerminalSession.read(ctx, sql) == {:ok, [row]}

      # A later prompt opens the next one.
      assert {:ok, next} = terminal(ctx, {:turn, s, "4a10ffff-0b1c-4d2e-8f3a-9a7c5e1d000f"})
      assert next != turn
    end

    # The list finds it already there, so the row says itself that it moved. Its card may
    # yet be refused, and then nothing else would.
    test "is told of as it is recorded, whatever becomes of the card", ctx do
      before = revision(ctx)
      s = session(ctx)
      assert {:ok, turn} = terminal(ctx, {:turn, s, TerminalSession.prompt_id()})
      assert {:ok, ^turn} = terminal(ctx, {:turn, s, TerminalSession.prompt_id()})
      TerminalSession.change!(ctx, "UPDATE coding_project_roots SET approved=0")
      assert terminal(ctx, {:ask, s, card("card-1", turn)}) == {:error, :not_approved}

      # A look that has nothing to add to the turn.
      TerminalSession.looked!(ctx, %{native_turn: TerminalSession.prompt_id(), turn_model: nil})
      assert revision(ctx) == before + 1
    end

    test "has the model that the list's next look says, and keeps it", ctx do
      assert {:ok, turn} = terminal(ctx, {:turn, session(ctx), TerminalSession.prompt_id()})
      model = "SELECT observed_model FROM coding_turns WHERE turn_id=?"
      look = &TerminalSession.looked!(ctx, Map.put(&1, :native_turn, TerminalSession.prompt_id()))

      look.(%{turn_model: nil})
      assert TerminalSession.read(ctx, model, [turn]) == {:ok, [[nil]]}
      at = revision(ctx)
      look.(%{turn_model: ctx.listed.model})
      assert TerminalSession.read(ctx, model, [turn]) == {:ok, [[ctx.listed.model]]}
      assert revision(ctx) == at + 1

      look.(%{turn_model: "claude-opus-5-6"})
      assert TerminalSession.read(ctx, model, [turn]) == {:ok, [[ctx.listed.model]]}
      sql = "SELECT count(*) FROM coding_turns"
      assert TerminalSession.read(ctx, sql) == {:ok, [[1]]}
    end

    # What Fermix ran it with is its own to say, and it may have said none.
    test "is given no model by a look where Fermix ran it", ctx do
      ref = Segments.reference(ctx.task_id, TerminalSession.prompt_id())

      TerminalSession.change!(ctx, """
      INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,native_turn,cursor_end,
          status,started_at,ended_at)
        SELECT 'own',task_id,1,thread_id,'phone','continue','#{TerminalSession.prompt_id()}','#{ref}',
          'completed',1,2 FROM coding_threads
      """)

      at = revision(ctx)
      looked = %{native_turn: TerminalSession.prompt_id(), turn_model: ctx.listed.model}
      TerminalSession.looked!(ctx, looked)
      sql = "SELECT turn_id,observed_model FROM coding_turns"
      assert TerminalSession.read(ctx, sql) == {:ok, [["own", nil]]}
      assert revision(ctx) == at
    end

    test "is none where Fermix began one meanwhile", ctx do
      s = session(ctx)
      TerminalSession.change!(ctx, "UPDATE coding_threads SET holder='managed'")

      assert terminal(ctx, {:turn, s, TerminalSession.prompt_id()}) == {:error, :no_turn}
      assert TerminalSession.read(ctx, "SELECT turn_id FROM coding_turns") == {:ok, []}
    end
  end

  test "a request opens once and ends once, and the home is told both", ctx do
    assert {:ok, _} = terminal(ctx, {:turn, session(ctx), TerminalSession.prompt_id()})
    before = revision(ctx)
    {s, card} = asked(ctx, "card-1")
    assert stored(ctx, "card-1") == [["pending", nil, nil]]
    assert revision(ctx) == before + 1

    assert terminal(ctx, {:end, s, card, "resolved"}) == {:ok, :ended}
    assert stored(ctx, "card-1") == [["resolved", nil, nil]]
    assert revision(ctx) == before + 2
    assert terminal(ctx, {:end, s, card, "expired"}) == {:ok, :gone}
    assert stored(ctx, "card-1") == [["resolved", nil, nil]]
    assert revision(ctx) == before + 2

    assert told(ctx) == [
             {"request", "card-1", card.turn_id},
             {"resolved", "card-1", card.turn_id}
           ]
  end

  test "a request of a session that is not to be asked for any more opens nothing", ctx do
    s = session(ctx)
    assert {:ok, turn} = terminal(ctx, {:turn, s, TerminalSession.prompt_id()})
    TerminalSession.change!(ctx, "UPDATE coding_tasks SET archived=1")
    assert terminal(ctx, {:ask, s, card("card-1", turn)}) == {:error, :archived}
    TerminalSession.change!(ctx, "UPDATE coding_tasks SET archived=0")
    assert terminal(ctx, {:ask, s, card("card-1", "another-turn")}) == {:error, :no_turn}
    assert stored(ctx, "card-1") == []
    assert told(ctx) == []
  end

  # From here on nobody can answer it, so the home takes it out of its inbox, and the
  # row no longer says that it needs an answer.
  test "an answer is taken once, for the card as it was shown, and the home is told", ctx do
    {s, card} = asked(ctx, "card-1")
    at = revision(ctx)
    changed = %{card | digest: "another"}
    assert terminal(ctx, {:claim, s, changed, "phone", "a1"}) == {:error, :already_resolved}
    assert revision(ctx) == at
    assert terminal(ctx, {:claim, s, card, "phone", "a1"}) == {:ok, :claimed}
    assert stored(ctx, "card-1") == [["answering", "phone", "a1"]]
    assert revision(ctx) == at + 1
    resolved = {"resolved", "card-1", card.turn_id}
    assert List.last(told(ctx)) == resolved
    assert terminal(ctx, {:claim, s, card, "desk", "a2"}) == {:error, :already_resolved}
    assert revision(ctx) == at + 1

    # Its ending moves the row once more, and is no more to the home.
    assert terminal(ctx, {:end, s, card, "resolved"}) == {:ok, :ended}
    assert stored(ctx, "card-1") == [["resolved", "phone", "a1"]]
    assert revision(ctx) == at + 2
    assert Enum.count(told(ctx), &(&1 == resolved)) == 1
    assert terminal(ctx, {:claim, s, card, "desk", "a3"}) == {:error, :already_resolved}
  end

  test "an answer that nothing confirms moves the row, and tells the home nothing", ctx do
    {s, card} = asked(ctx, "card-1")
    at = revision(ctx)
    # Nobody answered it yet.
    assert terminal(ctx, {:unconfirmed, s, card}) == {:ok, :gone}
    assert revision(ctx) == at
    assert terminal(ctx, {:claim, s, card, "phone", "a1"}) == {:ok, :claimed}
    before = told(ctx)
    assert terminal(ctx, {:unconfirmed, s, card}) == {:ok, :moved}
    assert stored(ctx, "card-1") == [["answering", "phone", "a1"]]
    assert revision(ctx) == at + 2
    assert told(ctx) == before
    assert terminal(ctx, {:end, s, card, "expired"}) == {:ok, :ended}
    assert terminal(ctx, {:unconfirmed, s, card}) == {:ok, :gone}
    assert revision(ctx) == at + 3
  end

  # The record has the refused call from after the claim on, so the claim says whose it was.
  test "a call an app denied is known by its ID as the answer is claimed", ctx do
    {s, card} = asked(ctx, "card-1")
    {_, other} = asked(ctx, "card-2", "request-2")
    {_, unnamed} = asked(ctx, "card-3", "request-3")
    denied = &terminal(ctx, {:denied, &1, &2})
    calls = ["call-1", "call-2"]
    assert denied.(ctx.task_id, calls) == {:ok, []}
    denies = Map.put(card, :denied, "call-1")
    assert terminal(ctx, {:claim, s, denies, "phone", "a1"}) == {:ok, :claimed}
    assert terminal(ctx, {:claim, s, other, "phone", "a2"}) == {:ok, :claimed}
    no_call = Map.put(unnamed, :denied, nil)
    assert terminal(ctx, {:claim, s, no_call, "phone", "a3"}) == {:ok, :claimed}
    assert denied.(ctx.task_id, calls) == {:ok, ["call-1"]}
    assert denied.(ctx.task_id, []) == {:ok, []}
    assert denied.("another-task", calls) == {:ok, []}
    # A claim that comes too late names nothing.
    late = Map.put(other, :denied, "call-2")
    assert terminal(ctx, {:claim, s, late, "desk", "a4"}) == {:error, :already_resolved}
    assert denied.(ctx.task_id, calls) == {:ok, ["call-1"]}
  end

  test "a denied call stays known until another decision than the app's counts", ctx do
    names = ~w(app terminal unanswered lost)

    [app, terminal, unanswered, _lost] =
      for name <- names do
        {s, card} = asked(ctx, "card-" <> name, "request-" <> name)
        denies = Map.put(card, :denied, name)
        assert terminal(ctx, {:claim, s, denies, "phone", name}) == {:ok, :claimed}
        {s, card}
      end

    denied = fn -> terminal(ctx, {:denied, ctx.task_id, names}) end
    {s, card} = app
    assert terminal(ctx, {:end, s, Map.put(card, :overruled, false), "resolved"}) == {:ok, :ended}
    # The terminal decided this one before the answer reached it.
    {s, card} = terminal
    assert terminal(ctx, {:end, s, Map.put(card, :overruled, true), "resolved"}) == {:ok, :ended}
    # Nobody knows what came of this one, and nothing contradicts the answer.
    {s, card} = unanswered
    assert terminal(ctx, {:end, s, Map.put(card, :overruled, false), "expired"}) == {:ok, :ended}
    assert {:ok, known} = denied.()
    assert Enum.sort(known) == ["app", "lost", "unanswered"]

    # The engine stopped before the last one ended.
    assert {:ok, [%{decision_id: "card-lost"}]} = terminal(ctx, {:expire, []})
    assert {:ok, known} = denied.()
    assert Enum.sort(known) == ["app", "lost", "unanswered"]
  end

  test "no answer is taken once the folder's approval is gone", ctx do
    {s, card} = asked(ctx, "card-1")
    TerminalSession.change!(ctx, "UPDATE coding_project_roots SET approved=0")
    assert terminal(ctx, {:claim, s, card, "phone", "a1"}) == {:error, :access_required}
    assert stored(ctx, "card-1") == [["pending", nil, nil]]
  end

  defp own_question!(ctx) do
    TerminalSession.change!(ctx, """
    INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at,ended_at)
      SELECT 'own',task_id,99,thread_id,'phone','continue','needs_input',1,2 FROM coding_threads;
    INSERT INTO coding_questions(decision_id,task_id,turn_id,worker,digest,state,opened_at)
      SELECT 'own-card',task_id,'own','w','d','pending',1 FROM coding_threads;
    """)
  end

  test "a card that ended is told from one that never was", ctx do
    {s, card} = asked(ctx, "card-1")
    asked = &terminal(ctx, {:asked, {&1, &2, &3}, &4})
    assert asked.("home1", "owner", ctx.task_id, "card-1") == {:ok, true}
    assert terminal(ctx, {:end, s, card, "expired"}) == {:ok, :ended}
    assert asked.("home1", "owner", ctx.task_id, "card-1") == {:ok, true}
    assert asked.("home1", "owner", ctx.task_id, "card-2") == {:ok, false}
    assert asked.("home1", "owner", "another-task", "card-1") == {:ok, false}
    assert asked.("home1", "another", ctx.task_id, "card-1") == {:ok, false}
    assert asked.("home2", "owner", ctx.task_id, "card-1") == {:ok, false}

    # A question of a turn Fermix runs is that turn's.
    own_question!(ctx)
    assert asked.("home1", "owner", ctx.task_id, "own-card") == {:ok, false}
  end

  # What waited when the engine or the holder went can be answered no more.
  test "what nobody holds any more expires, but for a card that is held", ctx do
    {_s, _card} = asked(ctx, "card-1", "request-1")
    {s, lost} = asked(ctx, "card-2", "request-2")
    assert terminal(ctx, {:claim, s, lost, "phone", "a1"}) == {:ok, :claimed}

    # A question of a turn Fermix ran is that turn's to settle.
    own_question!(ctx)

    assert {:ok, [one]} = terminal(ctx, {:expire, ["card-1"]})

    assert %{
             decision_id: "card-2",
             request_id: "request-2",
             task_id: task,
             vendor: "claude",
             home: "home1",
             owner: "owner",
             executor_id: executor,
             waited_s: waited
           } = one

    assert {task, executor} == {ctx.task_id, ctx.source.executor_id}
    assert is_integer(waited) and waited >= 0
    assert [["pending" | _]] = stored(ctx, "card-1")
    assert [["expired" | _]] = stored(ctx, "card-2")
    assert [["pending" | _]] = stored(ctx, "own-card")
    assert {"resolved", "card-2", lost.turn_id} in told(ctx)
    assert terminal(ctx, {:expire, ["card-1"]}) == {:ok, []}
  end

  test "anything else is refused", ctx do
    assert terminal(ctx, {:answer, "card-1"}) == {:error, :invalid_request}
  end
end
