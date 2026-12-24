defmodule FermixCore.Coding.MessagesTest do
  @moduledoc """
  The messages one coding session sends another, as this computer's store
  keeps them: which session one may reach, how it is handed over once, what
  comes back when the turn that read it ends, and when its text is gone.
  """
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Workspace
  alias FermixTestSupport.SafeRm

  @day 86_400

  setup do
    home = SafeRm.make_tmp_dir!("code-messages")
    on_exit(fn -> SafeRm.rm_rf!(home) end)

    [orchard, harbour] =
      for name <- ~w(orchard harbour) do
        File.mkdir_p!(Path.join([home, name, ".git"]))
        {:ok, [dir]} = Workspace.physical_roots([Path.join(home, name)])
        dir
      end

    clock = start_supervised!({Agent, fn -> System.os_time(:second) end})
    ctx = started(%{path: MachineStore.path(home), clock: clock})

    s = %{
      home: "home1",
      owner: "owner",
      account_id: "account",
      vendor: "claude",
      generation: "binding1",
      executor_id: machine(ctx, :executor_id)
    }

    ctx = Map.merge(ctx, %{source: s, orchard: orchard, harbour: harbour})
    catalog(ctx, {:activate, s})

    for {native, title, dir} <- [
          {"apples", "Count the apples", orchard},
          {"boats", "Paint the boats", harbour},
          {"ropes", "Splice the ropes", harbour}
        ],
        do: seen(ctx, native, %{title: title, cwd: dir, root: dir, folder_id: Path.basename(dir)})

    for folder <- ~w(orchard harbour), do: catalog(ctx, {:grant, s, folder, 1})
    ids = Map.new(catalog(ctx, {:list, s, %{}}).rows, &{&1.title, &1.task_id})

    Map.merge(ctx, %{
      apples: ids["Count the apples"],
      boats: ids["Paint the boats"],
      ropes: ids["Splice the ropes"]
    })
  end

  defp started(ctx) do
    clock = fn -> Agent.get(ctx.clock, & &1) end
    child = {MachineStore, name: nil, path: ctx.path, open?: true, clock: clock, recover: true}
    Map.put(ctx, :store, start_supervised!(Supervisor.child_spec(child, id: :store)))
  end

  defp restarted(ctx) do
    :ok = stop_supervised(:store)
    started(ctx)
  end

  defp machine(ctx, op) do
    assert {:ok, result} = MachineStore.operation(op, server: ctx.store)
    result
  end

  defp catalog(ctx, op), do: machine(ctx, {:catalog, op})
  defp message(ctx, op), do: MachineStore.operation({:message, op}, server: ctx.store)
  defp later(ctx, seconds), do: Agent.update(ctx.clock, &(&1 + seconds))
  defp now(ctx), do: Agent.get(ctx.clock, & &1)

  defp seen(ctx, native, fields) do
    row = %{
      native_id: native,
      native_turn: nil,
      title: native,
      agent: "claude",
      source: "cli",
      model: "native_model",
      holder: "idle",
      quiet: false,
      updated_at: now(ctx) - 600,
      project_id: nil,
      archived: false
    }

    catalog(ctx, {:delta, ctx.source, [Map.merge(row, fields)]})
  end

  defp open(ctx, id), do: catalog(ctx, {:open, ctx.source, id})

  # A turn Fermix runs on session `id`, and the message that started it, if any.
  defp running(ctx, id, message \\ nil) do
    task = open(ctx, id)
    turn = "turn-#{System.unique_integer([:positive])}"

    claim = %{
      holder: task.thread_id,
      source: :code,
      roots: [task.root],
      cwd: task.cwd,
      generation: turn,
      actor: "phone",
      home: "home1",
      owner: "owner",
      request_id: message || turn,
      message_id: message,
      digest: turn,
      action: "continue",
      expected_rev: task.revision,
      folder_revision: 2,
      vendor_config: %{},
      profile: ctx.source.generation,
      task_id: id,
      turn_id: turn,
      agent: "claude",
      folder_id: task.folder_id,
      limit: 4
    }

    {:new, r} = machine(ctx, {:turn, {:begin, claim}})
    :dispatching = machine(ctx, {:dispatch, r.thread_id, turn, "worker", 4242})
    :running = machine(ctx, {:turn, {:transition, r, {:bound, task.native_id, nil, nil, nil}}})
    r
  end

  # The turn ends and its process is proven gone, so its folder is free again.
  defp settled(ctx, r, outcome \\ "completed", fields \\ %{}) do
    change = machine(ctx, {:turn, {:settle, Map.merge(r, fields), outcome, :release}})
    {:ok, _} = operation(ctx, {:reaped, r.thread_id, r.generation, "worker", 4242})
    change
  end

  defp operation(ctx, op), do: MachineStore.operation(op, server: ctx.store)

  defp sender(r, binding \\ %{"device" => "phone"}),
    do: %{task_id: r.task_id, turn_id: r.turn_id, binding: binding}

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
    refute Map.has_key?(settled(ctx, reader, "completed", %{answer: "It is."}), :messages)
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
    assert text =~ "The coding agent could not start."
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
    assert refused(ctx, r, ctx.boats) == :open_elsewhere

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
    revision = open(ctx, ctx.apples).revision
    :stopping = machine(ctx, {:turn, {:transition, r, {:stopping, revision}}})
    assert refused(ctx, r, ctx.boats) == :turn_over
    settled(ctx, r, "interrupted", %{failure: "owner_stop"})
    assert refused(ctx, r, ctx.boats) == :turn_over
    assert {:ok, []} = message(ctx, :due)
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
      change = settled(ctx, ctx.reader, "completed", %{answer: said})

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
      settled(ctx, ctx.reader, "completed", %{answer: String.duplicate("é", 20_000)})
      %{text: text} = next(ctx, ctx.apples)
      assert String.valid?(text)
      assert byte_size(text) <= 32_768
      assert text =~ "cut"
      assert String.starts_with?(text, "éé")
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
      settled(ctx, ctx.reader, "completed", %{answer: "Both are."})
      states = stored(ctx, "SELECT kind,state FROM coding_messages ORDER BY rowid")
      assert states == [["message", "answered"], ["message", "answered"], ["answer", "waiting"]]
    end

    test "follows a turn the engine lost as it stopped", ctx do
      ctx = restarted(ctx)
      assert %{kind: "notice", text: text} = next(ctx, ctx.apples)
      assert text =~ "Fermix was interrupted"
    end

    test "is owed no more once the session that asked is forgotten", ctx do
      catalog(ctx, {:forget, ctx.source, ctx.apples, open(ctx, ctx.apples).revision})
      refute Map.has_key?(settled(ctx, ctx.reader, "completed", %{answer: "It is."}), :messages)
      assert stored(ctx, "SELECT * FROM coding_messages") == []
    end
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
    ctx = restarted(ctx)
    assert %{message_id: ^id, text: "Is the hull done?"} = next(ctx, ctx.boats)
    assert message(ctx, {:hand, id, reader.turn_id}) == {:error, :turn_over}
  end

  test "why a message waits is what its session is at", ctx do
    r = running(ctx, ctx.apples)
    assert %{standing: :idle} = send!(ctx, r, ctx.boats, "Hello.")
    reader = running(ctx, ctx.ropes)
    assert %{standing: :running} = send!(ctx, r, ctx.ropes, "Hello.")
    assert %{standing: {:waits, "workspace_locked"}} = send!(ctx, r, ctx.boats, "Hello.")
    revision = open(ctx, ctx.ropes).revision
    :stopping = machine(ctx, {:turn, {:transition, reader, {:stopping, revision}}})
    assert %{standing: {:waits, "turn_active"}} = next(ctx, ctx.ropes)
    settled(ctx, reader)
    assert %{standing: :idle} = next(ctx, ctx.ropes)
    seen(ctx, "ropes", in_dir(%{title: "Splice the ropes", holder: "external"}, ctx))
    assert %{standing: {:waits, "external_writer"}} = next(ctx, ctx.ropes)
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

  test "a forgotten session's messages go back to their senders", ctx do
    r = running(ctx, ctx.apples)
    send!(ctx, r, ctx.boats, "Is the hull done?")
    catalog(ctx, {:forget, ctx.source, ctx.boats, open(ctx, ctx.boats).revision})

    assert %{kind: "notice", sender: %{task_id: gone, title: "Paint the boats"}, text: text} =
             next(ctx, ctx.apples)

    assert gone == ctx.boats
    assert text =~ "forgotten"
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
      settled(ctx, reader, "completed", %{answer: "It is."})
      page = catalog(ctx, {:changes, ctx.source, cursor, 50})
      answered = Enum.find(page.rows, &(&1.task_id == ctx.apples))
      refute Map.has_key?(answered, :waiting_for)
    end
  end

  describe "the sessions a message can reach" do
    defp reachable(ctx, query, opts \\ []) do
      ask = %{
        query: query,
        limit: Keyword.get(opts, :limit, 20),
        labels: Keyword.get(opts, :labels, %{})
      }

      assert {:ok, found} = message(ctx, {:reachable, ctx.source, ctx.apples, ask})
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
      {:ok, :changed} = {:ok, catalog(ctx, {:git, ctx.source, ctx.boats, git})}
      filed = %{"task_id" => ctx.ropes, "expected_rev" => open(ctx, ctx.ropes).revision}
      catalog(ctx, {:update, ctx.source, Map.put(filed, "project_id", "rigging")})
      assert {["Paint the boats"], 0} = reachable(ctx, "PAINT harbour")
      assert {["Paint the boats"], 0} = reachable(ctx, "water")

      assert {["Splice the ropes"], 0} =
               reachable(ctx, "tall", labels: %{"rigging" => "Tall Ships"})

      assert {[], 0} = reachable(ctx, "code-messages")
      assert {[], 0} = reachable(ctx, "paint anchor")
      assert {[], 0} = reachable(ctx, "50%")
    end
  end
end
