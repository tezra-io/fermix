defmodule FermixCore.Coding.MessagesTest do
  @moduledoc """
  The messages one coding session sends another, as this computer's store
  keeps them: which session one may reach, how it is handed over once, what
  comes back when the turn that read it ends, and when its text is gone.
  """
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Telemetry
  alias FermixTestSupport.CodingPeers
  alias FermixTestSupport.TelemetryCapture
  import FermixTestSupport.CodingPeers

  @day 86_400

  setup do: CodingPeers.start!()

  defp send!(ctx, r, to, text, opts \\ []) do
    ask = %{to: to, text: text, reply: Keyword.get(opts, :reply, false)}
    assert {:ok, sent} = message(ctx, {:send, ctx.source, sender(r), ask})
    sent
  end

  defp refused(ctx, r, to, text \\ "Is it done?") do
    assert {:error, why} =
             message(ctx, {:send, ctx.source, sender(r), %{to: to, text: text, reply: false}})

    why
  end

  defp next(ctx, to) do
    assert {:ok, found} = message(ctx, {:next, to})
    found
  end

  defp stored(ctx, sql) do
    {:ok, conn} = Sqlite3.open(ctx.path, mode: :readwrite)
    {:ok, statement} = Sqlite3.prepare(conn, sql)
    {:ok, rows} = Sqlite3.fetch_all(conn, statement)
    :ok = Sqlite3.release(conn, statement)
    :ok = Sqlite3.close(conn)
    rows
  end

  test "a message is handed to a turn once, and its text goes as it is read", ctx do
    r = running(ctx, ctx.apples)
    sent = send!(ctx, r, ctx.boats, "Is the hull done?")
    assert %{depth: 1, target: %{task_id: boats, title: "Paint the boats"}} = sent
    assert boats == ctx.boats
    assert {:ok, [^boats]} = message(ctx, :due)

    assert %{
             message_id: id,
             text: "Is the hull done?",
             kind: "message",
             reply: false,
             standing: :idle,
             expired: false,
             archived: false,
             binding: %{"device" => "phone"},
             sender: %{task_id: from, title: "Count the apples", agent: "claude"}
           } = next(ctx, boats)

    assert from == ctx.apples
    reader = running(ctx, boats, id)
    assert next(ctx, boats) == nil
    assert {:ok, %{state: "read", kind: "message"}} = message(ctx, {:read, id, reader.turn_id})
    assert [["read", nil]] = stored(ctx, "SELECT state,text FROM coding_messages")

    refute Map.has_key?(
             settled(ctx, reader, "completed", %{answers: %{id => ["It is."]}}),
             :messages
           )

    assert {:ok, []} = message(ctx, :due)
  end

  # A crash between the turn's start and its first word leaves the receipt of
  # a turn with the message's own ID, so no later look can start a second one.
  test "a message whose turn already began starts no other", ctx do
    r = running(ctx, ctx.apples)
    %{message_id: id} = send!(ctx, r, ctx.boats, "Is the hull done?")
    reader = running(ctx, ctx.boats, id)
    settled(ctx, reader, "failed", %{failure: "launch_failed"})
    assert next(ctx, ctx.boats) == nil

    assert %{kind: "notice", sender: %{title: "Paint the boats"}, text: text} =
             next(ctx, ctx.apples)

    assert text =~ "not read"
    assert text =~ "The harness could not start."
  end

  # A stop or a restart of Fermix is no word of the owner's, so what waited is
  # read after it. A turn that began takes no second message by the same ID.
  test "a message whose turn the engine stopped before it was read waits for another", ctx do
    r = running(ctx, ctx.apples)
    %{message_id: id} = send!(ctx, r, ctx.boats, "Is the hull done?", reply: true)
    reader = running(ctx, ctx.boats, id)
    change = settled(ctx, reader, "interrupted", %{failure: "engine_stopped"})
    assert [%{state: "waiting", kind: "message", message_id: again}] = change.messages
    assert again != id
    assert row(ctx, ctx.apples).waiting_for == [%{task_id: ctx.boats, title: "Paint the boats"}]

    # The next one is stopped before it is dispatched, which the next start settles.
    {:ok, {:new, _}} = begin(ctx, ctx.boats, again)
    ctx = restart!(ctx)

    assert %{message_id: last, text: "Is the hull done?", standing: :idle} =
             next(ctx, ctx.boats)

    assert last not in [id, again]
    assert next(ctx, ctx.apples) == nil
  end

  test "a session is found by its ID or by a title only one has, and named when several do",
       ctx do
    r = running(ctx, ctx.apples)
    assert %{target: %{task_id: found}} = send!(ctx, r, "Paint the boats", "Hello.")
    assert found == ctx.boats
    seen(ctx, "ropes", %{title: "Paint the boats", updated_at: now(ctx) - 500} |> in_dir(ctx))
    assert {:several, rows} = refused(ctx, r, "Paint the boats")
    assert Enum.sort(for row <- rows, do: row.task_id) == Enum.sort([ctx.boats, ctx.ropes])
    assert refused(ctx, r, "Moor the boats") == :unknown_session
    assert refused(ctx, r, ctx.apples) == :own_session
    assert refused(ctx, r, "Count the apples") == :own_session
  end

  defp in_dir(fields, ctx),
    do: Map.merge(fields, %{cwd: ctx.harbour, root: ctx.harbour, folder_id: "harbour"})

  test "a session no message may reach is refused, each for its own reason", ctx do
    r = running(ctx, ctx.apples)
    assert refused(ctx, r, ctx.boats, String.duplicate("a", 32_769)) == :message_too_long
    assert refused(ctx, r, ctx.boats, "  \n ") == :empty_message
    seen(ctx, "boats", in_dir(%{title: "Paint the boats", holder: "external", quiet: true}, ctx))
    assert refused(ctx, r, ctx.boats) == {:open_elsewhere, "claude"}

    revision = open(ctx, ctx.ropes).revision
    filed = %{"task_id" => ctx.ropes, "expected_rev" => revision, "archived" => true}
    catalog(ctx, {:update, ctx.source, filed})
    assert refused(ctx, r, ctx.ropes) == :archived
    assert {:revoked, _} = catalog(ctx, {:ungrant, ctx.source, "harbour", 2})
    assert refused(ctx, r, ctx.ropes) == :archived
    assert refused(ctx, r, ctx.boats) == :folder_not_approved
  end

  test "a call of a turn that is stopping or over sends nothing", ctx do
    r = running(ctx, ctx.apples)
    stop(ctx, r)
    assert refused(ctx, r, ctx.boats) == :turn_over
    settled(ctx, r, "interrupted", %{failure: "owner_stop"})
    assert refused(ctx, r, ctx.boats) == :turn_over
    assert {:ok, []} = message(ctx, :due)
  end

  test "a message being handed over counts among the twenty for its session", ctx do
    r = running(ctx, ctx.apples)
    reader = running(ctx, ctx.boats)
    for n <- 1..10, do: send!(ctx, r, ctx.boats, "Hello #{n}.")
    settled(ctx, r)
    r = running(ctx, ctx.apples)
    [%{message_id: id} | _] = for n <- 1..10, do: send!(ctx, r, ctx.boats, "Hello again #{n}.")
    {:ok, :handed} = message(ctx, {:hand, id, reader.turn_id})
    settled(ctx, r)
    assert refused(ctx, running(ctx, ctx.apples), ctx.boats) == :too_many_waiting
  end

  test "ten may wait of one turn, and twenty for one session", ctx do
    r = running(ctx, ctx.apples)
    for n <- 1..10, do: send!(ctx, r, ctx.boats, "Hello #{n}.")
    assert refused(ctx, r, ctx.ropes) == :too_many_from_turn
    settled(ctx, r)
    r = running(ctx, ctx.apples)
    for n <- 1..10, do: send!(ctx, r, ctx.boats, "Hello again #{n}.")
    settled(ctx, r)
    r = running(ctx, ctx.apples)
    assert refused(ctx, r, ctx.boats) == :too_many_waiting
    assert %{depth: 1} = send!(ctx, r, ctx.ropes, "Hello.")
  end

  # One exchange: each message counts one more than the most of those its
  # turn read, until the owner speaks.
  test "twenty in a row without the owner's word is the last", ctx do
    r = running(ctx, ctx.apples)
    %{message_id: id, depth: 1} = send!(ctx, r, ctx.boats, "One.")
    settled(ctx, r)
    reader = running(ctx, ctx.boats, id)
    {:ok, _} = message(ctx, {:read, id, reader.turn_id})
    assert %{depth: 2} = send!(ctx, reader, ctx.apples, "Two.")
    stored(ctx, "UPDATE coding_turns SET depth=20 WHERE turn_id='#{reader.turn_id}'")
    assert refused(ctx, reader, ctx.apples) == :exchange_limit
    assert {:ok, :heard} = message(ctx, {:owner_word, reader.turn_id})
    assert %{depth: 1} = send!(ctx, reader, ctx.apples, "Three.")
  end

  # A session at work reads each message at once, so none waits and no bound on
  # those that wait holds the one that writes them.
  test "a turn that goes on writing is stopped after twenty as well", ctx do
    r = running(ctx, ctx.apples)
    reader = running(ctx, ctx.boats)

    for n <- 1..20 do
      assert %{message_id: id, depth: ^n} = send!(ctx, r, ctx.boats, "Hello #{n}.")
      reads(ctx, reader, id)
    end

    assert refused(ctx, r, ctx.boats) == :exchange_limit
    assert {:ok, :heard} = message(ctx, {:owner_word, r.turn_id})
    assert %{depth: 1} = send!(ctx, r, ctx.boats, "Hello again.")
  end

  describe "an answer" do
    # Session `boats` reads what `apples` asked and wants answered.
    setup ctx do
      r = running(ctx, ctx.apples)
      %{message_id: id} = send!(ctx, r, ctx.boats, "Is the hull done?", reply: true)
      settled(ctx, r)
      reader = running(ctx, ctx.boats, id)
      {:ok, %{state: "read"}} = message(ctx, {:read, id, reader.turn_id})
      %{asked: id, reader: reader}
    end

    test "is the turn's whole final answer", ctx do
      said = String.duplicate("It is. ", 200)
      change = settled(ctx, ctx.reader, "completed", %{answers: %{ctx.asked => [said]}})

      assert [
               %{state: "answered", message_id: asked},
               %{state: "waiting", kind: "answer", depth: 2, from_task: from, to_task: to}
             ] = change.messages

      assert {asked, from, to} == {ctx.asked, ctx.boats, ctx.apples}
      answer = next(ctx, ctx.apples)
      assert %{kind: "answer", text: ^said, reply: false} = answer
      assert %{binding: %{"device" => "phone"}, sender: %{title: "Paint the boats"}} = answer
      assert next(ctx, ctx.boats) == nil
    end

    test "past 32 KB is cut between characters and says so", ctx do
      long = String.duplicate("é", 20_000)
      settled(ctx, ctx.reader, "completed", %{answers: %{ctx.asked => [long]}})
      %{text: text} = next(ctx, ctx.apples)
      assert String.valid?(text)
      assert byte_size(text) <= 32_768
      assert text =~ "cut"
      assert String.starts_with?(text, "éé")
    end

    # A steer read only once the turn's first work was over is answered by a
    # reply of its own, which is not what the first message asked.
    test "of a turn that replied more than once has each reply, in order", ctx do
      said = ["The hull is done.", "The mast is not."]
      settled(ctx, ctx.reader, "completed", %{answers: %{ctx.asked => said}})
      assert %{text: "The hull is done.\n\nThe mast is not."} = next(ctx, ctx.apples)
    end

    test "too long for all its replies keeps the start of each", ctx do
      said = [String.duplicate("a", 40_000), "The mast is not."]
      settled(ctx, ctx.reader, "completed", %{answers: %{ctx.asked => said}})
      %{text: text} = next(ctx, ctx.apples)
      assert byte_size(text) <= 32_768
      assert text =~ "was cut here.]\n\nThe mast is not."
    end

    for {outcome, failure, words} <- [
          {"completed", nil, "without a final answer"},
          {"failed", "quota", "usage or spending limit was reached"},
          {"interrupted", "owner_stop", "The person stopped"},
          {"unknown", "worker_lost", "Fermix was interrupted"}
        ] do
      test "that never comes is a notice of what happened instead: #{outcome}", ctx do
        settled(ctx, ctx.reader, unquote(outcome), %{failure: unquote(failure)})
        assert %{kind: "notice", text: text} = next(ctx, ctx.apples)
        assert text =~ unquote(words)
      end
    end

    test "goes once to a session that asked twice", ctx do
      r = running(ctx, ctx.apples)
      %{message_id: again} = send!(ctx, r, ctx.boats, "And the mast?", reply: true)
      {:ok, :handed} = message(ctx, {:hand, again, ctx.reader.turn_id})
      {:ok, %{state: "read"}} = message(ctx, {:read, again, ctx.reader.turn_id})
      settled(ctx, ctx.reader, "completed", %{answers: %{ctx.asked => ["Both are."]}})
      states = stored(ctx, "SELECT kind,state FROM coding_messages ORDER BY rowid")
      assert states == [["message", "answered"], ["message", "answered"], ["answer", "waiting"]]
    end

    test "follows a turn the engine lost as it stopped", ctx do
      TelemetryCapture.attach([[:fermix, :code, :message]], from_task: ctx.boats)
      ctx = restart!(ctx)
      assert %{kind: "notice", text: text} = next(ctx, ctx.apples)
      assert text =~ "Fermix was interrupted"
      assert_receive {:telemetry, _, _, %{kind: "notice", state: "waiting"}}
    end

    # No owner is left to tell of it, so the store does.
    test "of a turn whose owner is gone is on its way at once, and is told", ctx do
      settled(ctx, ctx.reader)
      r = running(ctx, ctx.apples)
      %{message_id: id} = send!(ctx, r, ctx.ropes, "Is the rope done?", reply: true)
      TelemetryCapture.attach([[:fermix, :code, :message]], from_task: ctx.ropes)
      registry = :"code_answer_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :duplicate, name: registry})
      {:ok, _} = Registry.register(registry, {:index, ctx.source.home, ctx.source.owner}, :watch)

      observe = %{
        executor_id: ctx.source.executor_id,
        home: ctx.source.home,
        owner: ctx.source.owner,
        opts: [registry: registry],
        trace: Telemetry.metadata(%{turn_id: "invented", agent: "claude"}),
        attached: nil
      }

      reading = fn ->
        reader = running(ctx, ctx.ropes, id, %{observe: observe})
        {:ok, %{state: "read"}} = message(ctx, {:read, id, reader.turn_id})
        exit(:lost)
      end

      {_, ref} = spawn_monitor(reading)
      assert_receive {:DOWN, ^ref, :process, _, :lost}
      host = ctx.source.executor_id
      assert_receive {:coding_index, ^host}
      assert_receive {:telemetry, _, _, %{kind: "notice", state: "waiting"}}
      assert {:ok, due} = message(ctx, :due)
      assert ctx.apples in due
    end

    test "is owed no more once the session that asked is forgotten", ctx do
      catalog(ctx, {:forget, ctx.source, ctx.apples, open(ctx, ctx.apples).revision})
      said = %{answers: %{ctx.asked => ["It is."]}}
      refute Map.has_key?(settled(ctx, ctx.reader, "completed", said), :messages)
      assert stored(ctx, "SELECT * FROM coding_messages") == []
    end
  end

  # The last words of a turn at work are for the person who started it, so its
  # agent answers another session with the tool.
  describe "a message read in mid-work" do
    # Session `boats` works for its owner as it reads what `apples` asks.
    setup ctx do
      r = running(ctx, ctx.apples)
      %{message_id: id} = send!(ctx, r, ctx.boats, "Is the hull done?", reply: true)
      reader = running(ctx, ctx.boats)
      reads(ctx, reader, id)
      %{asker: r, asked: id, reader: reader}
    end

    defp reads(ctx, reader, id) do
      {:ok, :handed} = message(ctx, {:hand, id, reader.turn_id})
      {:ok, %{state: "read"}} = message(ctx, {:read, id, reader.turn_id})
    end

    defp kept(ctx),
      do: stored(ctx, "SELECT kind,state,answers FROM coding_messages ORDER BY rowid")

    test "is answered by what its turn tells that session, and by nothing after", ctx do
      ask = %{to: ctx.apples, text: "It is.", reply: false}
      from = sender(ctx.reader, %{"device" => "desktop"})
      cursor = catalog(ctx, {:list, ctx.source, %{}}).change_cursor
      assert {:ok, sent} = message(ctx, {:send, ctx.source, from, ask})
      assert %{answered: true, target: %{title: "Count the apples"}, depth: 2} = sent
      asked = ctx.asked

      assert [
               %{state: "answered", message_id: ^asked},
               %{state: "waiting", kind: "answer"}
             ] = sent.points

      page = catalog(ctx, {:changes, ctx.source, cursor, 50})
      asker = Enum.find(page.rows, &(&1.task_id == ctx.apples))
      refute Map.has_key?(asker, :waiting_for)
      assert kept(ctx) == [["message", "answered", nil], ["answer", "waiting", asked]]

      # It goes under the access the question came with, as every answer does.
      settled(ctx, ctx.asker)

      assert %{kind: "answer", text: "It is.", binding: %{"device" => "phone"}} =
               next(ctx, ctx.apples)

      said = %{answers: %{asked => ["I painted on."]}}
      refute Map.has_key?(settled(ctx, ctx.reader, "completed", said), :messages)
      assert length(kept(ctx)) == 2
    end

    test "counts, once answered, among what its turn has sent", ctx do
      assert %{answered: true} = send!(ctx, ctx.reader, ctx.apples, "It is.")
      assert %{depth: 3} = send!(ctx, ctx.reader, ctx.ropes, "The hull is done.")
    end

    # No bound stands between a session and an answer it waits for: the turn's
    # final reply would go to it whatever that session is at.
    test "is answered wherever its session is now, and after any number in a row", ctx do
      for n <- 1..10, do: send!(ctx, ctx.reader, ctx.ropes, "Hello #{n}.")
      settled(ctx, ctx.asker)
      here = %{title: "Count the apples", cwd: ctx.orchard, root: ctx.orchard}
      seen(ctx, "apples", Map.merge(here, %{folder_id: "orchard", holder: "external"}))
      stored(ctx, "UPDATE coding_turns SET depth=20 WHERE turn_id='#{ctx.reader.turn_id}'")
      assert refused(ctx, ctx.reader, ctx.ropes) == :exchange_limit
      # By its title too, which no other session that asked here has.
      %{answered: true, message_id: answer} = send!(ctx, ctx.reader, "Count the apples", "It is.")
      assert refused(ctx, ctx.reader, ctx.apples) == {:open_elsewhere, "claude"}

      # One that never arrives ends there: no one waits to hear of it.
      assert {:ok, [%{kind: "answer", state: "returned"}]} =
               message(ctx, {:return, answer, "expired", "It waited a day."})

      assert {:ok, [boats]} = message(ctx, :due)
      assert boats == ctx.ropes
    end

    test "is answered by its ID alone when another that asked has its title", ctx do
      seen(ctx, "ropes", in_dir(%{title: "Count the apples"}, ctx))

      stored(
        ctx,
        "INSERT INTO coding_messages SELECT 'twin',home,owner,'#{ctx.ropes}'," <>
          "from_turn,title,agent,project_id,to_task,to_title,to_agent,kind,reply,answers,depth,binding,text,state," <>
          "refusal,read_turn,after_seq,created_at,read_at,closed_at FROM coding_messages"
      )

      assert {:several, [_, _]} = refused(ctx, ctx.reader, "Count the apples")

      assert %{answered: true, target: %{task_id: ropes}} =
               send!(ctx, ctx.reader, ctx.ropes, "Yes.")

      assert ropes == ctx.ropes
    end

    test "that comes after the first was answered has the turn's last words", ctx do
      assert %{answered: true} = send!(ctx, ctx.reader, ctx.apples, "It is.")
      %{message_id: id} = send!(ctx, ctx.asker, ctx.boats, "And the mast?", reply: true)
      reads(ctx, ctx.reader, id)
      said = %{answers: %{ctx.asked => ["Both are."], id => ["The mast is too."]}}
      settled(ctx, ctx.reader, "completed", said)
      settled(ctx, ctx.asker)

      texts =
        stored(ctx, "SELECT text,answers FROM coding_messages WHERE kind='answer' ORDER BY rowid")

      assert texts == [["It is.", ctx.asked], ["The mast is too.", id]]
    end

    test "is the oldest that waits, and one never answered has the turn's last words", ctx do
      [mast, sail] =
        for text <- ["And the mast?", "And the sail?"] do
          %{message_id: id} = send!(ctx, ctx.asker, ctx.boats, text, reply: true)
          reads(ctx, ctx.reader, id)
          id
        end

      assert %{answered: true, unanswered: 2} =
               send!(ctx, ctx.reader, "Count the apples", "The hull is.")

      assert %{answered: true, unanswered: 1} =
               send!(ctx, ctx.reader, ctx.apples, "The mast is.")

      asked = ctx.asked
      done = ["message", "answered", nil]
      told = [["answer", "waiting", asked], ["answer", "waiting", mast]]
      assert kept(ctx) == [done, done, ["message", "read", nil] | told]

      said = %{answers: Map.new([asked, mast, sail], &{&1, ["The sail is not."]})}
      settled(ctx, ctx.reader, "completed", said)
      assert kept(ctx) == [done, done, done | told] ++ [["answer", "waiting", sail]]
    end

    test "still waits when the turn asks something back or writes to another", ctx do
      assert %{answered: false} = send!(ctx, ctx.reader, ctx.apples, "Which one?", reply: true)
      assert %{answered: false} = send!(ctx, ctx.reader, ctx.ropes, "The hull is done.")
      assert [["message", "read", nil], ["message", "waiting", nil], _] = kept(ctx)
      settled(ctx, ctx.reader, "completed", %{answers: %{ctx.asked => ["It is."]}})
      assert ["answer", "waiting", asked] = List.last(kept(ctx))
      assert asked == ctx.asked
    end

    test "that wants no answer gets a message", ctx do
      settled(ctx, ctx.reader, "completed", %{answers: %{ctx.asked => ["It is."]}})
      reader = running(ctx, ctx.boats)
      %{message_id: id} = send!(ctx, ctx.asker, ctx.boats, "The apples are counted.")
      reads(ctx, reader, id)
      assert %{answered: false} = send!(ctx, reader, ctx.apples, "Good.")
    end
  end

  # What such a turn sends on its way can be a word of how far it is.
  test "a turn a message started answers it with its final reply alone", ctx do
    r = running(ctx, ctx.apples)
    %{message_id: id} = send!(ctx, r, ctx.boats, "Is the hull done?", reply: true)
    reader = running(ctx, ctx.boats, id)
    {:ok, _} = message(ctx, {:read, id, reader.turn_id})
    assert %{answered: false, depth: 2} = send!(ctx, reader, ctx.apples, "I look at it.")
    change = settled(ctx, reader, "completed", %{answers: %{id => ["It is."]}})
    assert ["answered", "waiting"] = Enum.map(change.messages, & &1.state)
  end

  # The agent had the message, and the store could not be told: sending it
  # again would run it twice.
  test "a message its turn says was read is read, whatever the store had heard", ctx do
    r = running(ctx, ctx.apples)
    %{message_id: id} = send!(ctx, r, ctx.boats, "Is the hull done?", reply: true)
    settled(ctx, r)
    reader = running(ctx, ctx.boats, id)
    change = settled(ctx, reader, "completed", %{answers: %{id => ["It is."]}})
    assert ["read", "answered", "waiting"] = Enum.map(change.messages, & &1.state)
    assert next(ctx, ctx.boats) == nil
    assert %{kind: "answer", text: "It is."} = next(ctx, ctx.apples)
  end

  test "a message put into a running turn goes back to waiting when that turn ends unread",
       ctx do
    r = running(ctx, ctx.apples)
    reader = running(ctx, ctx.boats)
    %{message_id: id} = send!(ctx, r, ctx.boats, "Is the hull done?")
    assert {:ok, :handed} = message(ctx, {:hand, id, reader.turn_id})
    assert next(ctx, ctx.boats) == nil
    assert {:ok, %{state: "waiting"}} = message(ctx, {:back, id, "steering_unavailable"})
    assert {:ok, :handed} = message(ctx, {:hand, id, reader.turn_id})
    ctx = restart!(ctx)
    assert %{message_id: ^id, text: "Is the hull done?"} = next(ctx, ctx.boats)
    assert message(ctx, {:hand, id, reader.turn_id}) == {:error, :turn_over}
  end

  # A message starts a turn by itself, which no person expects who has just
  # stopped that session: it stays stopped until they write in it.
  describe "a session its owner stopped" do
    setup ctx do
      r = running(ctx, ctx.apples)
      reader = running(ctx, ctx.boats)
      held = send!(ctx, r, ctx.boats, "Is the hull done?", reply: true).message_id
      {:ok, :handed} = message(ctx, {:hand, held, reader.turn_id})
      waits = send!(ctx, r, ctx.boats, "And the mast?", reply: true).message_id
      stop(ctx, reader)
      %{asker: r, reader: reader, held: held, waits: waits}
    end

    defp ended(ctx, outcome \\ "interrupted", failure \\ "owner_stop"),
      do: settled(ctx, ctx.reader, outcome, %{failure: failure})

    @stopped {:waits, "owner_stop"}

    test "takes nothing by itself, neither what it had not read nor what comes later", ctx do
      assert %{standing: @stopped} = send!(ctx, ctx.asker, ctx.boats, "And the sail?")
      %{held: held, waits: waits} = ctx
      assert [%{message_id: ^held, state: "waiting"}] = ended(ctx).messages
      assert %{message_id: ^held, standing: @stopped} = next(ctx, ctx.boats)
      assert %{standing: @stopped} = send!(ctx, ctx.asker, ctx.boats, "And the flag?")
      assert row(ctx, ctx.apples).waiting_for == [%{task_id: ctx.boats, title: "Paint the boats"}]
      assert next(ctx, ctx.apples) == nil

      # One that was looked at before the Stop starts no turn after it either.
      assert begin(ctx, ctx.boats, held) == {:error, :owner_stop}

      # The owner writes there again, and the oldest goes into that turn first.
      reader = running(ctx, ctx.boats)
      assert %{message_id: ^held, standing: :running} = next(ctx, ctx.boats)
      reads(ctx, reader, held)
      assert %{message_id: ^waits} = next(ctx, ctx.boats)
      settled(ctx, reader)
      assert %{message_id: ^waits, standing: :idle} = next(ctx, ctx.boats)
    end

    test "is stopped as well when the end of that turn was lost, or the engine starts anew",
         ctx do
      held = ctx.held
      ctx = restart!(ctx)
      assert %{message_id: ^held, standing: @stopped} = next(ctx, ctx.boats)
    end

    # A turn in a terminal is none that a message could go into.
    test "stays stopped when its owner goes on in a terminal alone", ctx do
      held = ctx.held
      ended(ctx)
      typed = in_dir(%{title: "Paint the boats", native_turn: "typed", updated_at: now(ctx)}, ctx)
      seen(ctx, "boats", typed)

      last =
        "SELECT intent FROM coding_turns WHERE task_id='#{ctx.boats}' ORDER BY seq DESC LIMIT 1"

      assert stored(ctx, last) == [["external"]]
      assert %{message_id: ^held, standing: @stopped} = next(ctx, ctx.boats)
    end

    test "waits a day like any other, and no longer", ctx do
      ended(ctx)
      later(ctx, @day)
      assert %{expired: true} = next(ctx, ctx.boats)
    end

    test "answers what it had read with a notice, and is not set to work by what follows", ctx do
      assert {:ok, %{state: "read"}} = message(ctx, {:read, ctx.held, ctx.reader.turn_id})
      ended(ctx)
      settled(ctx, ctx.asker)
      assert %{kind: "notice", text: text, message_id: notice} = next(ctx, ctx.apples)
      assert text == "The person stopped that turn, so no answer comes."
      asker = running(ctx, ctx.apples, notice)
      {:ok, _} = message(ctx, {:read, notice, asker.turn_id})
      assert %{standing: @stopped} = send!(ctx, asker, ctx.boats, "Go on, please.")
    end

    test "keeps an answer that came for it", ctx do
      ended(ctx)
      {:ok, _} = message(ctx, {:close, ctx.held})
      reader = running(ctx, ctx.boats)
      %{message_id: id} = send!(ctx, reader, ctx.apples, "How many?", reply: true)
      reads(ctx, ctx.asker, id)
      stop(ctx, reader)
      settled(ctx, reader, "interrupted", %{failure: "owner_stop"})
      assert %{answered: true} = send!(ctx, ctx.asker, ctx.boats, "Forty.")
      assert %{kind: "answer", text: "Forty.", standing: @stopped} = next(ctx, ctx.boats)
    end

    # The ID a message had as it started a turn is that turn's request, and
    # starts no second one.
    test "keeps the message its turn was to start with, for a turn of its own later", ctx do
      ended(ctx)
      {:ok, _} = message(ctx, {:close, ctx.held})
      settled(ctx, running(ctx, ctx.boats))
      %{message_id: id} = send!(ctx, ctx.asker, ctx.boats, "Is the hull done?", reply: true)
      reader = running(ctx, ctx.boats, id)
      stop(ctx, reader)
      change = settled(ctx, reader, "interrupted", %{failure: "owner_stop"})
      assert [%{state: "waiting", kind: "message", message_id: again}] = change.messages
      assert again != id
      settled(ctx, running(ctx, ctx.boats))

      assert %{message_id: ^again, text: "Is the hull done?", standing: :idle} =
               next(ctx, ctx.boats)

      assert %{turn_id: _} = running(ctx, ctx.boats, again)
    end
  end

  # An engine that stops, a worker that is lost and a turn that fails are no
  # word of the owner's.
  for {outcome, failure} <- [
        {"interrupted", "engine_stopped"},
        {"unknown", "worker_lost"},
        {"failed", "quota"}
      ] do
    test "a session whose turn ended otherwise takes its messages: #{failure}", ctx do
      r = running(ctx, ctx.apples)
      reader = running(ctx, ctx.boats)
      %{message_id: id} = send!(ctx, r, ctx.boats, "Is the hull done?")
      {:ok, :handed} = message(ctx, {:hand, id, reader.turn_id})
      settled(ctx, reader, unquote(outcome), %{failure: unquote(failure)})
      assert %{message_id: ^id, standing: :idle} = next(ctx, ctx.boats)
    end
  end

  # Its sender waits for nothing, so nobody would be told that it is lost, and
  # another turn that Fermix starts on it would fail as that one did.
  describe "an answer whose own turn failed before its agent read it" do
    # `apples` asked `boats`, whose answer starts a turn there.
    setup ctx do
      r = running(ctx, ctx.apples)
      %{message_id: id} = send!(ctx, r, ctx.boats, "Is the hull done?", reply: true)
      reader = running(ctx, ctx.boats, id)
      {:ok, _} = message(ctx, {:read, id, reader.turn_id})
      settled(ctx, reader, "completed", %{answers: %{id => ["It is."]}})
      settled(ctx, r)
      %{kind: "answer", message_id: answer} = next(ctx, ctx.apples)
      %{answer: answer}
    end

    defp fails(ctx, id \\ nil, {outcome, failure} \\ {"failed", "launch_failed"}),
      do: settled(ctx, running(ctx, ctx.apples, id), outcome, %{failure: failure})

    # The agent runs, so from here on the turn takes what waits for it.
    defp works(ctx, r) do
      observed = {:observed, "native-#{r.turn_id}", nil}
      :observed = machine(ctx, {:turn, {:transition, r, observed}})
    end

    defp rests(ctx) do
      assert next(ctx, ctx.apples) == nil
      assert message(ctx, :due) == {:ok, []}
    end

    for {outcome, failure} <- [
          {"failed", "launch_failed"},
          {"failed", "handshake_timeout"},
          {"unknown", "worker_lost"}
        ] do
      test "waits for a later turn there, and starts none by itself: #{failure}", ctx do
        change = fails(ctx, ctx.answer, {unquote(outcome), unquote(failure)})
        assert [%{kind: "answer", state: "waiting", message_id: again}] = change.messages
        assert again != ctx.answer
        rests(ctx)
        ctx = restart!(ctx)
        rests(ctx)

        later = running(ctx, ctx.apples)
        works(ctx, later)

        assert %{message_id: ^again, text: "It is.", standing: :running, expired: false} =
                 next(ctx, ctx.apples)

        assert message(ctx, :due) == {:ok, [ctx.apples]}
        reads(ctx, later, again)
        settled(ctx, later)
        rests(ctx)
      end
    end

    test "waits so too when the engine was killed as that turn began", ctx do
      running(ctx, ctx.apples, ctx.answer)
      ctx = restart!(ctx)
      rests(ctx)
      works(ctx, running(ctx, ctx.apples))
      assert %{kind: "answer", text: "It is."} = next(ctx, ctx.apples)
    end

    test "waits on when a later turn fails to start as well, or is another app's", ctx do
      # Its own turn is no later one, though its agent ran and the store never
      # heard that it had read the answer.
      own = running(ctx, ctx.apples, ctx.answer)
      works(ctx, own)
      settled(ctx, own, "unknown", %{failure: "worker_lost"})
      rests(ctx)
      fails(ctx)
      rests(ctx)
      typed = %{title: "Count the apples", native_turn: "typed", updated_at: now(ctx)}
      seen(ctx, "apples", in_dir(typed, ctx))
      last = "SELECT intent FROM coding_turns ORDER BY rowid DESC LIMIT 1"
      assert stored(ctx, last) == [["external"]]
      rests(ctx)
    end

    test "starts a turn once the agent has run there again, and one more at most", ctx do
      fails(ctx, ctx.answer)
      later = running(ctx, ctx.apples)
      works(ctx, later)
      settled(ctx, later)
      assert %{message_id: again, standing: :idle} = next(ctx, ctx.apples)
      fails(ctx, again)
      rests(ctx)
    end

    test "holds up no message that comes behind it", ctx do
      fails(ctx, ctx.answer)
      r = running(ctx, ctx.ropes)
      %{message_id: id} = send!(ctx, r, ctx.apples, "Mind the rope.")
      assert %{message_id: ^id, standing: :idle} = next(ctx, ctx.apples)
      assert message(ctx, :due) == {:ok, [ctx.apples]}
      reader = running(ctx, ctx.apples, id)
      {:ok, _} = message(ctx, {:read, id, reader.turn_id})
      works(ctx, reader)
      assert %{kind: "answer", text: "It is.", standing: :running} = next(ctx, ctx.apples)
    end

    test "ends as its session is archived or forgotten", ctx do
      fails(ctx, ctx.answer)
      revision = open(ctx, ctx.apples).revision
      filed = %{"task_id" => ctx.apples, "expected_rev" => revision, "archived" => true}
      catalog(ctx, {:update, ctx.source, filed})
      assert message(ctx, :due) == {:ok, [ctx.apples]}
      assert %{kind: "answer", archived: true} = next(ctx, ctx.apples)
      forgotten = {:forget, ctx.source, ctx.apples, open(ctx, ctx.apples).revision}
      catalog(ctx, forgotten)
      assert stored(ctx, "SELECT * FROM coding_messages WHERE state='waiting'") == []
    end

    test "is a notice as well", ctx do
      {:ok, _} = message(ctx, {:close, ctx.answer})
      r = running(ctx, ctx.apples)
      %{message_id: id} = send!(ctx, r, ctx.boats, "And the mast?")
      {:ok, _} = message(ctx, {:return, id, "folder_changed", "That folder changed."})
      settled(ctx, r)
      %{kind: "notice", message_id: notice} = next(ctx, ctx.apples)
      assert [%{kind: "notice", state: "waiting"}] = fails(ctx, notice).messages
      rests(ctx)
      works(ctx, running(ctx, ctx.apples))
      assert %{kind: "notice", text: "Your message was not read." <> _} = next(ctx, ctx.apples)
    end
  end

  # The notice of it says to fork only a session whose harness can make a copy of it.
  for {vendor, says} <- [{"claude", "Fork it, or close it there"}, {"paper", "Close it there"}] do
    test "a turn that found its session open elsewhere is told as its harness has it: #{vendor}",
         ctx do
      r = running(ctx, ctx.apples)
      asked = for id <- [ctx.boats, ctx.ropes], do: send!(ctx, r, id, "Is it done?", reply: true)
      [{read, reader}, {_unread, other}] = for m <- asked, do: {m.message_id, reader(ctx, m)}
      {:ok, _} = message(ctx, {:read, read, reader.turn_id})
      assert stored(ctx, "UPDATE coding_threads SET vendor='#{unquote(vendor)}'") == []

      for {turn, first} <- [{reader, "That turn failed"}, {other, "Your message was not read."}] do
        settled(ctx, turn, "failed", %{failure: "held_elsewhere"})
        assert %{kind: "notice", text: text, message_id: notice} = next(ctx, ctx.apples)
        assert text =~ first and text =~ unquote(says)
        assert text =~ "Fork" == (unquote(vendor) == "claude")
        {:ok, _} = message(ctx, {:close, notice})
      end
    end
  end

  defp reader(ctx, sent), do: running(ctx, sent.target.task_id, sent.message_id)

  # Only the person can clear the way of an answer, which stays the first for
  # its session, so a message behind it would wait for as long as it does.
  test "what waits behind an answer that is held goes back with the same reason", ctx do
    r = running(ctx, ctx.apples)
    %{message_id: id} = send!(ctx, r, ctx.boats, "Is the hull done?", reply: true)
    reader = running(ctx, ctx.boats, id)
    {:ok, _} = message(ctx, {:read, id, reader.turn_id})
    settled(ctx, reader, "completed", %{answers: %{id => ["It is."]}})
    %{kind: "answer", message_id: answer} = next(ctx, ctx.apples)
    other = running(ctx, ctx.ropes)
    for text <- ["Mind the rope.", "And the knot."], do: send!(ctx, other, ctx.apples, text)
    %{message_id: elsewhere} = send!(ctx, other, ctx.boats, "Mind the rope.")

    hold = {:hold, answer, "signed_out", "Sign in there."}
    assert {:ok, points} = message(ctx, hold)
    back = %{kind: "message", state: "returned", to_task: ctx.apples}
    told = %{kind: "notice", state: "waiting", to_task: ctx.ropes}
    kinds = [:kind, :state, :to_task]
    assert Enum.map(points, &Map.take(&1, kinds)) == [back, back, told, told]
    notice = next(ctx, ctx.ropes)
    assert notice.text == "Your message was not read. Sign in there."
    assert %{message_id: ^answer, text: "It is."} = next(ctx, ctx.apples)
    assert %{message_id: ^elsewhere} = next(ctx, ctx.boats)
    why = "SELECT DISTINCT refusal FROM coding_messages WHERE to_task='#{ctx.apples}'"
    assert stored(ctx, why) == [["signed_out"]]

    # With none behind it, it is held and no more.
    assert message(ctx, hold) == {:ok, []}
    # Nor does an answer that has gone meanwhile hold up the others.
    %{message_id: late} = send!(ctx, other, ctx.apples, "Mind the knot.")
    {:ok, _} = message(ctx, {:return, answer, "archived", "It is archived."})
    assert message(ctx, hold) == {:ok, []}
    assert %{message_id: ^late} = next(ctx, ctx.apples)
  end

  test "why a message waits is what its session is at", ctx do
    r = running(ctx, ctx.apples)
    assert %{standing: :idle} = send!(ctx, r, ctx.boats, "Hello.")
    reader = running(ctx, ctx.ropes)
    assert %{standing: :running} = send!(ctx, r, ctx.ropes, "Hello.")
    # A session at work keeps no message from another in its folder.
    assert %{standing: :idle} = send!(ctx, r, ctx.boats, "Hello.")
    settled(ctx, reader)
    assert %{standing: :idle} = next(ctx, ctx.ropes)
    seen(ctx, "ropes", in_dir(%{title: "Splice the ropes", holder: "external"}, ctx))
    assert %{standing: {:waits, "external_writer"}} = next(ctx, ctx.ropes)
    # Nor does another app at work in one.
    assert %{standing: :idle} = next(ctx, ctx.boats)
  end

  # The turn that waits is the terminal's, so an answer to it lets no message in.
  test "a message waits for the terminal, not for its owner's answer there", ctx do
    r = running(ctx, ctx.apples)
    assert %{standing: :idle} = send!(ctx, r, ctx.ropes, "Hello.")
    terminal = &machine(ctx, {:turn, {:terminal, &1}})
    session = terminal.({:session, "claude", "ropes"})
    turn = terminal.({:turn, session, "native-turn"})
    card = %{decision_id: "card-1", turn_id: turn, digest: "d", request_id: "request-1"}
    terminal.({:ask, session, card})
    assert %{activity: "needs_answer", active_turn_id: ^turn} = open(ctx, ctx.ropes)
    assert %{standing: {:waits, "external_writer"}} = next(ctx, ctx.ropes)
    :claimed = terminal.({:claim, session, card, "phone", "answer-1"})
    assert %{standing: {:waits, "external_writer"}} = next(ctx, ctx.ropes)
    :ended = terminal.({:end, session, card, "resolved"})
    assert %{standing: :idle} = next(ctx, ctx.ropes)
  end

  test "one not read within a day has expired, and goes back with the reason", ctx do
    r = running(ctx, ctx.apples)
    %{message_id: id} = send!(ctx, r, ctx.boats, "Is the hull done?")
    assert %{expired: false} = next(ctx, ctx.boats)
    later(ctx, @day)
    assert %{expired: true} = next(ctx, ctx.boats)

    assert {:ok, [%{state: "returned"}, %{state: "waiting", kind: "notice"}]} =
             message(ctx, {:return, id, "expired", "It was not read within a day."})

    assert next(ctx, ctx.boats) == nil
    assert %{kind: "notice", text: text, message_id: notice} = next(ctx, ctx.apples)
    assert text =~ "It was not read within a day."
    assert [[nil]] = stored(ctx, "SELECT text FROM coding_messages WHERE message_id='#{id}'")

    # What cannot reach the sender either ends there.
    assert {:ok, [%{state: "returned", kind: "notice"}]} =
             message(ctx, {:return, notice, "archived", "It is archived."})

    assert {:ok, []} = message(ctx, :due)
  end

  test "messages are given in the order they came, also where the clock went back", ctx do
    r = running(ctx, ctx.apples)
    %{message_id: first} = send!(ctx, r, ctx.boats, "Is the hull done?")
    later(ctx, -120)
    send!(ctx, r, ctx.ropes, "Is the rope done?")
    later(ctx, 60)
    send!(ctx, r, ctx.boats, "And the mast?")
    assert %{message_id: ^first} = next(ctx, ctx.boats)
    assert message(ctx, :due) == {:ok, [ctx.boats, ctx.ropes]}
  end

  # A message asks for work that is stale by then; what answers one is not, and
  # nobody would be told that it is gone.
  test "an answer and a notice wait past the day, until their session is archived", ctx do
    r = running(ctx, ctx.apples)
    %{message_id: id} = send!(ctx, r, ctx.boats, "Is the hull done?", reply: true)
    %{message_id: lost} = send!(ctx, r, ctx.boats, "And the mast?", reply: true)
    reader = running(ctx, ctx.boats, id)
    {:ok, _} = message(ctx, {:read, id, reader.turn_id})
    settled(ctx, reader, "completed", %{answers: %{id => ["It is."]}})
    {:ok, _} = message(ctx, {:return, lost, "folder_changed", "That folder changed."})
    %{message_id: late} = send!(ctx, running(ctx, ctx.ropes), ctx.apples, "Mind the rope.")
    later(ctx, 30 * @day)

    # A message behind them goes back all the same, so its sender is told.
    assert %{message_id: ^late, kind: "message", expired: true} = next(ctx, ctx.apples)
    {:ok, _} = message(ctx, {:return, late, "expired", "It waited a day."})
    assert %{kind: "answer", text: "It is.", expired: false} = next(ctx, ctx.apples)
    answer = next(ctx, ctx.apples).message_id
    settled(ctx, r)
    asker = running(ctx, ctx.apples, answer)
    {:ok, _} = message(ctx, {:read, answer, asker.turn_id})
    assert %{kind: "notice", expired: false, archived: false} = next(ctx, ctx.apples)
    settled(ctx, asker)
    revision = open(ctx, ctx.apples).revision
    filed = %{"task_id" => ctx.apples, "expected_rev" => revision, "archived" => true}
    catalog(ctx, {:update, ctx.source, filed})
    assert %{kind: "notice", expired: false, archived: true} = next(ctx, ctx.apples)
  end

  test "a forgotten session's messages go back to their senders", ctx do
    r = running(ctx, ctx.apples)
    send!(ctx, r, ctx.boats, "Is the hull done?")
    catalog(ctx, {:forget, ctx.source, ctx.boats, open(ctx, ctx.boats).revision})

    assert %{kind: "notice", sender: %{task_id: gone, title: "Paint the boats"}, text: text} =
             next(ctx, ctx.apples)

    assert gone == ctx.boats
    assert text =~ "forgotten"
    ctx = restart!(ctx)
    assert %{kind: "notice", text: ^text} = next(ctx, ctx.apples)
  end

  # Such an engine opens a store it knows nothing of messages in, settles its
  # turns and forgets its sessions, each with the rows that refer to it, and an
  # update puts this one back.
  describe "a store that an engine without messages has used" do
    defp by_older(ctx, sql) do
      {:ok, conn} = Sqlite3.open(ctx.path)
      :ok = Sqlite3.execute(conn, "PRAGMA busy_timeout=5000; PRAGMA foreign_keys=ON; " <> sql)
      :ok = Sqlite3.close(conn)
    end

    test "gives back what its ended turns were given, and tells who waits for them", ctx do
      r = running(ctx, ctx.ropes)
      %{message_id: read} = send!(ctx, r, ctx.boats, "Is the hull done?", reply: true)
      %{message_id: handed} = send!(ctx, r, ctx.boats, "The keel is next.")
      %{message_id: first} = send!(ctx, r, ctx.apples, "Are they counted?", reply: true)
      settled(ctx, r)
      boats = running(ctx, ctx.boats)
      reads(ctx, boats, read)
      assert {:ok, :handed} = message(ctx, {:hand, handed, boats.turn_id})
      running(ctx, ctx.apples, first)

      by_older(ctx, """
      UPDATE coding_turns SET status='unknown',ended_at=unixepoch();
      UPDATE coding_requests SET phase='settled';
      """)

      TelemetryCapture.attach([[:fermix, :code, :message]], from_task: ctx.boats)
      ctx = restart!(ctx)
      assert %{message_id: ^handed, text: "The keel is next."} = next(ctx, ctx.boats)
      refute Map.has_key?(row(ctx, ctx.ropes), :waiting_for)
      assert_receive {:telemetry, _, _, %{kind: "notice", state: "waiting"}}

      told =
        "SELECT from_task,answers,text FROM coding_messages WHERE kind='notice' ORDER BY rowid"

      notices = for [from, id, text] <- stored(ctx, told), into: %{}, do: {id, {from, text}}
      assert %{^read => {by_boats, lost}, ^first => {by_apples, unread}} = notices
      assert {by_boats, by_apples} == {ctx.boats, ctx.apples}
      assert lost =~ "no answer comes"
      assert unread =~ "not read"
    end

    test "tells the senders of a session it forgot, as the session is known to them", ctx do
      r = running(ctx, ctx.apples)
      %{message_id: read} = send!(ctx, r, ctx.boats, "Is the hull done?", reply: true)
      reader = running(ctx, ctx.boats)
      reads(ctx, reader, read)
      settled(ctx, r)
      # One waits for it still, and what it has yet to be given of `ropes` ends with it.
      asker = running(ctx, ctx.apples)
      send!(ctx, asker, ctx.boats, "And the mast?")
      send!(ctx, reader, ctx.ropes, "Is the rope done?", reply: true)
      by_older(ctx, "DELETE FROM coding_tasks WHERE task_id='#{ctx.boats}';")
      ctx = restart!(ctx)

      assert {:ok, due} = message(ctx, :due)
      assert due == [ctx.apples]
      refute Map.has_key?(row(ctx, ctx.apples), :waiting_for)
      gone = ctx.boats

      assert %{kind: "notice", text: text, sender: sender} = next(ctx, ctx.apples)
      assert %{task_id: ^gone, title: "Paint the boats", agent: "claude"} = sender
      assert text =~ "was forgotten on this computer, so nothing more comes"

      # Told once, however often this engine starts after that.
      kept = stored(ctx, "SELECT message_id,kind FROM coding_messages")
      assert [[_, "notice"]] = kept
      ctx = restart!(ctx)
      assert next(ctx, ctx.apples).text == text
      assert stored(ctx, "SELECT message_id,kind FROM coding_messages") == kept
    end

    test "tells of a session it forgot that sent nothing and had yet to read its message", ctx do
      r = running(ctx, ctx.apples)
      %{message_id: id} = send!(ctx, r, ctx.boats, "The keel is next.")
      settled(ctx, r)
      running(ctx, ctx.boats, id)
      reading = "SELECT state FROM coding_messages"
      assert stored(ctx, reading) == [["reading"]]
      by_older(ctx, "DELETE FROM coding_tasks WHERE task_id='#{ctx.boats}';")
      ctx = restart!(ctx)
      assert %{kind: "notice", text: text} = next(ctx, ctx.apples)
      assert text =~ "was forgotten on this computer"
      assert stored(ctx, reading) == [["waiting"]]
    end

    test "holds nothing of a session it forgot, which no turn's end trips over", ctx do
      r = running(ctx, ctx.apples)
      %{message_id: id} = send!(ctx, r, ctx.boats, "Is the hull done?", reply: true)
      send!(ctx, r, ctx.ropes, "Is the rope done?", reply: true)
      reader = running(ctx, ctx.boats)
      reads(ctx, reader, id)
      # An answer that waits for the forgotten one has nowhere to go either.
      %{message_id: mast} = send!(ctx, r, ctx.boats, "And the mast?", reply: true)
      assert %{answered: true} = send!(ctx, reader, ctx.apples, "The hull is.")
      reads(ctx, reader, mast)
      by_older(ctx, "DELETE FROM coding_tasks WHERE task_id='#{ctx.apples}';")
      ctx = restart!(ctx)
      assert next(ctx, ctx.ropes) == nil
      assert stored(ctx, "SELECT * FROM coding_messages") == []
      ended = "SELECT ended_at IS NOT NULL FROM coding_turns WHERE turn_id='#{reader.turn_id}'"
      assert stored(ctx, ended) == [[1]]
    end
  end

  test "nothing sent under an access that ended stays, and no one is told", ctx do
    r = running(ctx, ctx.apples)
    %{message_id: id} = send!(ctx, r, ctx.boats, "Is the hull done?", reply: true)
    ask = %{to: ctx.ropes, text: "Hello.", reply: false}
    other = sender(r, %{"device" => "desktop"})
    {:ok, _} = message(ctx, {:send, ctx.source, other, ask})
    assert {:ok, [%{state: "returned"}]} = message(ctx, {:close, id})
    assert {:ok, due} = message(ctx, :due)
    assert due == [ctx.ropes]
    assert [[nil]] = stored(ctx, "SELECT text FROM coding_messages WHERE state='returned'")
    refute Map.has_key?(row(ctx, ctx.apples), :waiting_for)
  end

  defp row(ctx, id),
    do: Enum.find(catalog(ctx, {:list, ctx.source, %{}}).rows, &(&1.task_id == id))

  test "a closed message is dropped after thirty days", ctx do
    r = running(ctx, ctx.apples)
    %{message_id: id} = send!(ctx, r, ctx.boats, "Hello.")
    {:ok, _} = message(ctx, {:return, id, "archived", "It is archived."})
    later(ctx, 31 * @day)
    send!(ctx, r, ctx.ropes, "Hello.")
    kept = stored(ctx, "SELECT kind,to_task FROM coding_messages ORDER BY rowid")
    assert kept == [["notice", ctx.apples], ["message", ctx.ropes]]
  end

  describe "a session that waits for an answer" do
    test "names the ones it waits for, each a row change", ctx do
      r = running(ctx, ctx.apples)
      refute Map.has_key?(row(ctx, ctx.apples), :waiting_for)
      cursor = catalog(ctx, {:list, ctx.source, %{}}).change_cursor
      %{message_id: id} = send!(ctx, r, ctx.boats, "Is the hull done?", reply: true)
      send!(ctx, r, ctx.ropes, "Hello.")
      waits = [%{task_id: ctx.boats, title: "Paint the boats"}]
      assert row(ctx, ctx.apples).waiting_for == waits
      assert open(ctx, ctx.apples).waiting_for == waits
      page = catalog(ctx, {:changes, ctx.source, cursor, 50})
      assert [%{waiting_for: ^waits}] = page.rows

      cursor = page.change_cursor
      seen(ctx, "boats", in_dir(%{title: "Paint both boats", updated_at: now(ctx) - 9}, ctx))
      page = catalog(ctx, {:changes, ctx.source, cursor, 50})
      renamed = Enum.find(page.rows, &(&1.task_id == ctx.apples))
      assert [%{title: "Paint both boats"}] = renamed.waiting_for

      later(ctx, 120)
      reader = running(ctx, ctx.boats, id)
      {:ok, _} = message(ctx, {:read, id, reader.turn_id})
      cursor = page.change_cursor
      settled(ctx, reader, "completed", %{answers: %{id => ["It is."]}})
      page = catalog(ctx, {:changes, ctx.source, cursor, 50})
      answered = Enum.find(page.rows, &(&1.task_id == ctx.apples))
      refute Map.has_key?(answered, :waiting_for)
    end
  end

  describe "the sessions a message can reach" do
    setup ctx, do: %{turn: running(ctx, ctx.apples)}

    defp reachable(ctx, query, opts \\ []) do
      ask = %{
        query: query,
        limit: Keyword.get(opts, :limit, 20),
        labels: Keyword.get(opts, :labels, %{})
      }

      assert {:ok, found} = message(ctx, {:reachable, ctx.source, sender(ctx.turn), ask})
      {Enum.map(found.rows, & &1.title), found.more}
    end

    test "are the other ones in approved folders, newest first", ctx do
      seen(ctx, "ropes", in_dir(%{title: "Splice the ropes", updated_at: now(ctx) - 300}, ctx))
      assert {["Splice the ropes", "Paint the boats"], 0} = reachable(ctx, nil)
      assert {["Splice the ropes"], 1} = reachable(ctx, nil, limit: 1)
      catalog(ctx, {:ungrant, ctx.source, "harbour", 2})
      assert {[], 0} = reachable(ctx, nil)
    end

    test "are searched by the words of title, project, folder and branch", ctx do
      git = %{branch: "calm-water", commit: "abc1234", changed: 0, worktree: nil}
      catalog(ctx, {:git, ctx.source, ctx.boats, git})
      filed = %{"task_id" => ctx.ropes, "expected_rev" => open(ctx, ctx.ropes).revision}
      catalog(ctx, {:update, ctx.source, Map.put(filed, "project_id", "rigging")})
      labels = %{"rigging" => "Tall Ships"}
      assert {["Paint the boats"], 0} = reachable(ctx, "PAINT harbour")
      assert {["Paint the boats"], 0} = reachable(ctx, "water")
      assert {["Splice the ropes"], 0} = reachable(ctx, "tall", labels: labels)
      assert {[], 0} = reachable(ctx, "code-messages")
      assert {[], 0} = reachable(ctx, "paint anchor")
      assert {[], 0} = reachable(ctx, "50%")
    end

    test "are told to the turn that runs, and to none that is over", ctx do
      settled(ctx, ctx.turn)
      ask = %{query: nil, limit: 20, labels: %{}}
      over = message(ctx, {:reachable, ctx.source, sender(ctx.turn), ask})
      assert over == {:error, :turn_over}
    end
  end
end
