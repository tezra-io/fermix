defmodule FermixCore.Memory.ConversationStoreDurableOrderTest do
  @moduledoc """
  The database ends in the state the store's calls describe, in the order they
  were made, whatever order their durable writes happen to run in: a replace
  then an add leaves the replacement and the added row after it; a clear then
  an add leaves only the added row; an add's row is never written again after a
  later replace has rewritten the history (M106 §5.8, stage S2a).

  Each case drives one ordering by injection and then reads the conversation
  from a NEW store process over the same database, the way the next start of
  the engine would. The writing store talks to the database through
  `RecordingRepo`, which tells the test each write it applied, so the test
  waits for the write it is about, never for time.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Exqlite.Sqlite3
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.HistoryWriter
  alias FermixCore.Memory.Repo
  alias FermixCore.Timeouts
  alias FermixTestSupport.ConversationDrain

  require Logger

  @key {"telegram", "harbour-chat", :root}
  @check_in "A check-in: did the Port Alder ferry work out on Saturday?"
  @follow_up "And the return ferry on Sunday evening?"
  @summary "Conversation checkpoint summary:\nThe owner is taking the Saturday ferry from Port Alder."
  @checkpoint "The owner is taking the Saturday ferry from Port Alder."
  # The one row the database refuses in the all-or-nothing case: a trigger the
  # test installs aborts its insert, as a full disk or a constraint would.
  @refused "The Port Alder ferry was cancelled for the season."

  # Invented, with absolute timestamps so the stored order is fixed.
  @stored [
    {"user", "When does the ferry leave Port Alder on Saturday?", ~U[2026-03-14 09:00:00Z]},
    {"assistant", "The first Saturday ferry leaves Port Alder at 07:40.",
     ~U[2026-03-14 09:00:05Z]},
    {"user", "Remind me the evening before.", ~U[2026-03-14 09:01:00Z]}
  ]

  # SQLite work behind a loaded runner's file-server queue.
  @durable_write_wait_ms 10_000

  # Stands in front of a real Repo. It forwards every call, tells the test each
  # write once it is applied, and, when `hold:` names a content, holds the first
  # insert of it (or, when it names `:delete_messages` or `:replace_messages`,
  # the first such write) until the test sends `:release`, so the test decides
  # where that write lands.
  defmodule RecordingRepo do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts) do
      {:ok,
       %{
         repo: Keyword.fetch!(opts, :repo),
         test_pid: Keyword.fetch!(opts, :test_pid),
         hold: Keyword.get(opts, :hold),
         held: nil
       }}
    end

    @impl true
    def handle_call(request, from, state) do
      if holds?(request, state.hold) do
        {writer, _tag} = from
        send(state.test_pid, {:held, writer})
        {:noreply, %{state | hold: nil, held: {request, from}}}
      else
        {:reply, forward(request, state), state}
      end
    end

    @impl true
    def handle_info(:release, %{held: {request, from}} = state) do
      GenServer.reply(from, forward(request, state))
      {:noreply, %{state | held: nil}}
    end

    defp holds?({:insert_message, %{content: content}}, content) when is_binary(content),
      do: true

    defp holds?(request, write) when write in [:delete_messages, :replace_messages],
      do: elem(request, 0) == write

    defp holds?(_request, _hold), do: false

    defp forward(request, state) do
      reply = GenServer.call(state.repo, request)
      report(request, state.test_pid)
      reply
    end

    defp report({:insert_message, attrs}, test_pid),
      do: send(test_pid, {:applied, :insert, attrs.content})

    defp report({:delete_messages, _selector}, test_pid),
      do: send(test_pid, {:applied, :delete, nil})

    defp report({:replace_messages, _selector, rows, _checkpoint}, test_pid),
      do: Enum.each(rows, &send(test_pid, {:applied, :insert, &1.content}))

    defp report(_read, _test_pid), do: :ok
  end

  # Stands for the children after the store in the application's tree. It
  # tells the test when it starts. Told `:hold_stop`, it also tells the test
  # when its supervisor stops it, and ends only once the test sends
  # `:stop_now`: the test decides how long a Repo that died stays away, since
  # `:rest_for_one` stops every later child before it starts the Repo again.
  defmodule HeldStop do
    use GenServer

    def start_link(test_pid), do: GenServer.start_link(__MODULE__, test_pid)

    def child_spec(test_pid) do
      %{id: __MODULE__, start: {__MODULE__, :start_link, [test_pid]}, shutdown: 15_000}
    end

    @impl true
    def init(test_pid) do
      Process.flag(:trap_exit, true)
      send(test_pid, {:after_the_store, :started, self()})
      {:ok, %{test_pid: test_pid, hold?: false}}
    end

    @impl true
    def handle_info(:hold_stop, state), do: {:noreply, %{state | hold?: true}}

    @impl true
    def terminate(_reason, %{hold?: false}), do: :ok

    def terminate(_reason, %{hold?: true, test_pid: test_pid}) do
      send(test_pid, {:after_the_store, :stopping, self()})

      receive do
        :stop_now -> :ok
      end
    end
  end

  setup do
    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-conversation-order-#{unique}.db")
    repo = :"conversation_order_repo_#{unique}"
    writer = :"conversation_order_writer_#{unique}"
    tasks = :"conversation_order_tasks_#{unique}"

    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path}, id: repo)
    start_supervised!({HistoryWriter, name: writer, task_supervisor: tasks})

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    seed(repo, @stored)
    %{repo: repo, writer: writer, tasks: tasks, db_path: db_path}
  end

  describe "a write right after a replace or a clear" do
    test "an add the store takes before the replace's durable write starts keeps the replace",
         ctx do
      store = start_store(ctx, recording_repo(ctx))

      %{messages: history, version: version} =
        ConversationStore.get_history_snapshot(@key, server: store)

      last = List.last(history)

      compacted = [
        %{role: "system", content: @summary, timestamp: ~U[2026-03-14 09:00:05Z]},
        last
      ]

      in_one_batch(store, [
        {:replace_history, @key, compacted, [server: store, expected_version: version]},
        {:add_message, @key, "assistant", @check_in, [server: store]}
      ])

      await_applied(@check_in, 1)
      assert durable_contents(ctx) == [@summary, last.content, @check_in]
      assert restarted_contents(ctx) == [@summary, last.content, @check_in]
    end

    test "an add the store takes before the clear's durable delete starts keeps the clear",
         ctx do
      store = start_store(ctx, recording_repo(ctx))
      assert length(ConversationStore.get_history(@key, server: store)) == 3

      in_one_batch(store, [
        {:clear, @key},
        {:add_message, @key, "assistant", @check_in, [server: store]}
      ])

      await_applied(@check_in, 1)
      assert durable_contents(ctx) == [@check_in]
      assert restarted_contents(ctx) == [@check_in]
    end

    test "a clear with nothing after it stays cleared after a restart", ctx do
      store = start_store(ctx, recording_repo(ctx))
      assert length(ConversationStore.get_history(@key, server: store)) == 3

      :ok = ConversationStore.clear(@key, server: store)

      assert_receive {:applied, :delete, nil}, @durable_write_wait_ms
      assert restarted_contents(ctx) == []
    end
  end

  describe "an add's write that lands late" do
    test "is never written again after a later replace rewrote the history", ctx do
      proxy =
        start_supervised!({RecordingRepo, repo: ctx.repo, test_pid: self(), hold: @check_in})

      store = start_store(ctx, proxy)

      :ok = ConversationStore.add_message(@key, "assistant", @check_in, server: store)
      assert_receive {:held, held_writer}, @durable_write_wait_ms

      # A compaction that keeps everything: the history written back as read.
      history = ConversationStore.get_history(@key, server: store)
      :ok = ConversationStore.replace_history(@key, history, server: store)

      # The worst case for the held insert: it lands after every other durable
      # write that is running now has finished.
      await_writers_except(ctx.tasks, held_writer)
      send(proxy, :release)

      # The add's insert and the replace's re-insert of the same message.
      await_applied(@check_in, 2)
      assert durable_contents(ctx) == stored_contents(@stored) ++ [@check_in]
      assert restarted_contents(ctx) == stored_contents(@stored) ++ [@check_in]
    end
  end

  # STORE-1: the queue of acknowledged writes outlives the store that took
  # them, so a store that stops with a write queued behind a running one
  # loses neither.
  describe "a store that stops with a write queued" do
    test "leaves the queued write to land after the running one", ctx do
      proxy =
        start_supervised!({RecordingRepo, repo: ctx.repo, test_pid: self(), hold: @check_in})

      store = start_store(ctx, proxy)

      :ok = ConversationStore.add_message(@key, "assistant", @check_in, server: store)
      assert_receive {:held, _held_writer}, @durable_write_wait_ms
      :ok = ConversationStore.add_message(@key, "user", @follow_up, server: store)
      :ok = stop_supervised!(store)

      _restarted = start_store(ctx, ctx.repo)
      send(proxy, :release)

      await_applied(@check_in, 1)
      await_applied(@follow_up, 1)
      assert restarted_contents(ctx) == stored_contents(@stored) ++ [@check_in, @follow_up]
    end
  end

  # STORE-2: a store's first read or write of a conversation comes after every
  # durable step an earlier store queued for it, so a write the store that
  # died had running cannot land after the next store has read or written.
  describe "a write the store that stopped had running" do
    test "an insert is in the next store's first read of the conversation", ctx do
      proxy =
        start_supervised!({RecordingRepo, repo: ctx.repo, test_pid: self(), hold: @check_in})

      store = start_store(ctx, proxy)
      :ok = ConversationStore.add_message(@key, "assistant", @check_in, server: store)
      assert_receive {:held, _held_writer}, @durable_write_wait_ms
      :ok = stop_supervised!(store)

      restarted = start_store(ctx, ctx.repo)
      read = taken_request(restarted, {:get_history, @key, nil})
      send(proxy, :release)

      assert contents(response!(read)) == stored_contents(@stored) ++ [@check_in]
      await_applied(@check_in, 1)
      assert durable_contents(ctx) == stored_contents(@stored) ++ [@check_in]
    end

    test "a clear's delete is behind the next store's first write to the conversation", ctx do
      proxy =
        start_supervised!(
          {RecordingRepo, repo: ctx.repo, test_pid: self(), hold: :delete_messages}
        )

      store = start_store(ctx, proxy)
      assert length(ConversationStore.get_history(@key, server: store)) == 3
      :ok = ConversationStore.clear(@key, server: store)
      assert_receive {:held, _held_writer}, @durable_write_wait_ms
      :ok = stop_supervised!(store)

      restarted = start_store(ctx, ctx.repo)
      add = taken_request(restarted, {:add_message, @key, "assistant", @check_in, []})
      send(proxy, :release)

      assert response!(add) == :ok
      ConversationDrain.await(restarted, @key)
      assert contents(ConversationStore.get_history(@key, server: restarted)) == [@check_in]
      assert durable_contents(ctx) == [@check_in]
    end

    test "a replace is behind the next store's first write to the conversation", ctx do
      proxy =
        start_supervised!(
          {RecordingRepo, repo: ctx.repo, test_pid: self(), hold: :replace_messages}
        )

      store = start_store(ctx, proxy)
      last = List.last(ConversationStore.get_history(@key, server: store))
      compacted = [%{role: "system", content: @summary, timestamp: last.timestamp}, last]
      :ok = ConversationStore.replace_history(@key, compacted, server: store)
      assert_receive {:held, _held_writer}, @durable_write_wait_ms
      :ok = stop_supervised!(store)

      restarted = start_store(ctx, ctx.repo)
      add = taken_request(restarted, {:add_message, @key, "assistant", @check_in, []})
      send(proxy, :release)

      assert response!(add) == :ok
      ConversationDrain.await(restarted, @key)
      compacted_contents = [@summary, last.content, @check_in]

      assert contents(ConversationStore.get_history(@key, server: restarted)) ==
               compacted_contents

      assert durable_contents(ctx) == compacted_contents
    end
  end

  # STORE-3: a clear whose delete the database refuses for good did not take.
  # The store forgets the conversation, so the earlier history is back at
  # once with the turns added after the clear behind it, as the next store
  # reads it: memory and the database agree that the clear did not take.
  describe "a clear the database refuses for good" do
    test "is visibly undone at once, in this store as in the next", ctx do
      refuse_deletes(ctx.db_path)
      store = start_store(ctx, ctx.repo)
      assert length(ConversationStore.get_history(@key, server: store)) == 3

      log =
        capture_log(fn ->
          :ok = ConversationStore.clear(@key, server: store)
          :ok = ConversationStore.add_message(@key, "assistant", @check_in, server: store)
          ConversationDrain.await(store, @key)
          Logger.flush()
        end)

      undone = stored_contents(@stored) ++ [@check_in]
      assert contents(ConversationStore.get_history(@key, server: store)) == undone
      assert restarted_contents(ctx) == undone
      assert log =~ "conversation durable delete failed after 3 attempts"
      assert log =~ "delete refused by the test"
    end
  end

  # The writer starts before the Repo and outlives it, so the writes a store
  # took can run while the Repo is away: it died, and `:rest_for_one` stops
  # every child after it before it starts it again. A Repo that is not
  # running is not a refused write: the step waits for it and then runs,
  # having spent no attempt, so what the store took lands and the next store
  # reads what the calls described.
  describe "a Repo that dies with a clear and a message waiting to be written" do
    test "is waited for: both land once it is back, as the next store reads", ctx do
      %{store: store, tasks: tasks} = start_tree(ctx)
      assert_receive {:after_the_store, :started, after_the_store}, @durable_write_wait_ms
      assert length(ConversationStore.get_history(@key, server: store)) == 3
      trace_step_calls(tasks)
      repo = ctx.repo

      capture_log(fn ->
        # The Repo is busy: the clear and the message are taken, and their
        # writes wait on it. Then it dies, and stays away for as long as
        # the child after the store takes to stop.
        :ok = :sys.suspend(repo)
        :ok = ConversationStore.clear(@key, server: store)
        :ok = ConversationStore.add_message(@key, "assistant", @check_in, server: store)
        send(after_the_store, :hold_stop)
        Process.exit(Process.whereis(repo), :kill)
        assert_receive {:after_the_store, :stopping, ^after_the_store}, @durable_write_wait_ms

        # A step asks for its Repo while it is away, and goes on waiting.
        flush_step_calls()

        assert_receive {:trace, _step, :call, {GenServer, :call, [^repo, :enabled?, _bound]}},
                       @durable_write_wait_ms

        send(after_the_store, :stop_now)
        assert_receive {:after_the_store, :started, _restarted}, @durable_write_wait_ms
        ConversationDrain.await(store, @key)
      end)

      # Both landed: the rows are the clear and the message after it. A write
      # that had failed, or run out its wait, would have left the earlier rows
      # or dropped the message, so the rows say it and no log line is read:
      # this module runs beside others, whose lines a capture also holds.
      assert contents(ConversationStore.get_history(@key, server: store)) == [@check_in]
      assert durable_contents(ctx) == [@check_in]
    end

    # The wait has a bound, the time a store is told its tree may take, which
    # a store started outside the application is not: its writes wait for no
    # Repo. One still away when the wait is spent fails the write for good,
    # which is said, and the next store reads what the database holds.
    test "kept away past the wait its writes are given, fails each of them, and says so", ctx do
      store = start_store(ctx, ctx.repo, durable_retry_initial_ms: 0)
      assert length(ConversationStore.get_history(@key, server: store)) == 3

      log =
        capture_log(fn ->
          :ok = :sys.suspend(ctx.repo)
          :ok = ConversationStore.clear(@key, server: store)
          :ok = ConversationStore.add_message(@key, "assistant", @check_in, server: store)
          :ok = stop_supervised!(store)
          :ok = stop_supervised!(ctx.repo)

          ConversationDrain.await(start_store(ctx, ctx.repo), @key)
          Logger.flush()
        end)

      start_supervised!(
        {Repo, name: ctx.repo, enabled: true, database_path: ctx.db_path},
        id: ctx.repo
      )

      assert log =~ "conversation durable delete failed for telegram/harbour-chat"
      assert log =~ "conversation durable insert failed for telegram/harbour-chat"
      assert durable_contents(ctx) == stored_contents(@stored)
      assert restarted_contents(ctx) == stored_contents(@stored)
    end
  end

  # `:rest_for_one` stops the children after a Repo that died before it
  # starts the Repo again, the store last among them, so the store still
  # answers for a moment with its Repo gone. A store with a Repo hands every
  # write to its writer, whether the Repo runs at that moment or not: what
  # it takes then waits for the Repo with the rest, and is saved.
  describe "a store whose Repo died and which the tree has not stopped yet" do
    test "takes a message whose write waits for the Repo and lands once it is back", ctx do
      %{store: store} = start_tree(ctx)
      assert_receive {:after_the_store, :started, after_the_store}, @durable_write_wait_ms
      assert length(ConversationStore.get_history(@key, server: store)) == 3

      capture_log(fn ->
        send(after_the_store, :hold_stop)
        Process.exit(Process.whereis(ctx.repo), :kill)
        assert_receive {:after_the_store, :stopping, ^after_the_store}, @durable_write_wait_ms

        # The child after the store is stopping, so the store has not been
        # stopped yet, and its Repo is not running.
        assert Process.whereis(ctx.repo) == nil
        :ok = ConversationStore.add_message(@key, "assistant", @check_in, server: store)

        send(after_the_store, :stop_now)
        assert_receive {:after_the_store, :started, _restarted}, @durable_write_wait_ms
        ConversationDrain.await(store, @key)
      end)

      assert contents(ConversationStore.get_history(@key, server: store)) ==
               stored_contents(@stored) ++ [@check_in]

      assert durable_contents(ctx) == stored_contents(@stored) ++ [@check_in]
    end
  end

  describe "what a replace and a clear leave of the stored rows" do
    test "a compaction's checkpoint row outlives the replace, and a clear removes it", ctx do
      store = start_store(ctx, ctx.repo)
      store_checkpoint(ctx.repo, @checkpoint)

      last = List.last(ConversationStore.get_history(@key, server: store))
      compacted = [%{role: "system", content: @summary, timestamp: last.timestamp}, last]
      :ok = ConversationStore.replace_history(@key, compacted, server: store)
      ConversationDrain.await(store, @key)

      assert durable_contents(ctx) == [@summary, last.content]
      assert checkpoint_contents(ctx) == [@checkpoint]

      :ok = ConversationStore.clear(@key, server: store)
      ConversationDrain.await(store, @key)

      assert durable_contents(ctx) == []
      assert checkpoint_contents(ctx) == []
    end

    test "a replace the database refuses a row of leaves every stored row as it was", ctx do
      refuse_inserts_of(ctx.db_path, @refused)
      store = start_store(ctx, ctx.repo)
      [first | _rest] = ConversationStore.get_history(@key, server: store)

      replacement = [
        %{role: "system", content: @summary, timestamp: first.timestamp},
        %{role: "assistant", content: @refused, timestamp: ~U[2026-03-14 09:02:00Z]}
      ]

      log =
        capture_log(fn ->
          :ok = ConversationStore.replace_history(@key, replacement, server: store)
          ConversationDrain.await(store, @key)
          Logger.flush()
        end)

      # The replace ran and was refused, not skipped.
      assert log =~ "conversation durable replace failed after 3 attempts"
      assert log =~ "row refused by the test"
      assert durable_contents(ctx) == stored_contents(@stored)
      assert restarted_contents(ctx) == stored_contents(@stored)
    end
  end

  defp recording_repo(ctx) do
    start_supervised!({RecordingRepo, repo: ctx.repo, test_pid: self()})
  end

  defp start_store(ctx, repo, opts \\ []) do
    name = :"conversation_order_store_#{System.unique_integer([:positive])}"

    base = [
      name: name,
      max_messages: :infinity,
      repo: repo,
      writer: ctx.writer,
      agent_id: "main",
      owner_id: "default"
    ]

    start_supervised!({ConversationStore, base ++ opts}, id: name)
    name
  end

  # The application's order under `:rest_for_one`: a writer, the Repo over the
  # test's database, a store, and a child after it. The Repo the setup
  # started gives way to the tree's.
  defp start_tree(ctx) do
    unique = System.unique_integer([:positive])
    writer = :"conversation_order_tree_writer_#{unique}"
    tasks = :"conversation_order_tree_tasks_#{unique}"
    store = :"conversation_order_tree_store_#{unique}"
    :ok = stop_supervised!(ctx.repo)

    children = [
      {HistoryWriter, name: writer, task_supervisor: tasks},
      {Repo, name: ctx.repo, enabled: true, database_path: ctx.db_path},
      {ConversationStore,
       name: store,
       max_messages: :infinity,
       repo: ctx.repo,
       writer: writer,
       agent_id: "main",
       owner_id: "default",
       durable_retry_initial_ms: 0,
       durable_repo_wait_ms: Timeouts.repo_return()},
      {HeldStop, self()}
    ]

    start_supervised!(%{
      id: :tree,
      start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]},
      type: :supervisor
    })

    %{store: store, tasks: tasks}
  end

  # Every process the writer's task supervisor starts reports its
  # `GenServer.call/3`s to the test, through a session only this test uses.
  defp trace_step_calls(tasks) do
    session = :trace.session_create(:conversation_order_step_calls, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)
    1 = :trace.function(session, {GenServer, :call, 3}, true, [:local])
    1 = :trace.process(session, Process.whereis(tasks), true, [:call, :set_on_spawn])
  end

  defp flush_step_calls do
    receive do
      {:trace, _step, :call, _call} -> flush_step_calls()
    after
      0 -> :ok
    end
  end

  # The calls reach the store in this order with nothing between them: the
  # store is held while they are queued, so no durable task it starts for the
  # first can be served before it has taken the next.
  defp in_one_batch(store, calls) do
    :ok = :sys.suspend(store)
    requests = Enum.map(calls, &:gen_server.send_request(store, &1))
    :ok = :sys.resume(store)

    Enum.each(requests, fn request ->
      assert {:reply, :ok} = :gen_server.receive_response(request, @durable_write_wait_ms)
    end)
  end

  # A request the store has taken, answered or not: the store has handled
  # every message sent to it before the test's own read of its state.
  defp taken_request(store, request) do
    request = :gen_server.send_request(store, request)
    _state = :sys.get_state(store)
    request
  end

  defp response!(request) do
    assert {:reply, reply} = :gen_server.receive_response(request, @durable_write_wait_ms)
    reply
  end

  defp await_applied(content, count) do
    Enum.each(1..count, fn _nth ->
      assert_receive {:applied, :insert, ^content}, @durable_write_wait_ms
    end)
  end

  defp await_writers_except(tasks, held_writer) do
    tasks
    |> Task.Supervisor.children()
    |> List.delete(held_writer)
    |> Enum.each(fn pid ->
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, @durable_write_wait_ms
    end)
  end

  # What the next start of the engine reads: a new store over the same database.
  defp restarted_contents(ctx) do
    store = start_store(ctx, ctx.repo)
    contents(ConversationStore.get_history(@key, server: store))
  end

  defp durable_contents(ctx) do
    {:ok, rows} = Repo.get_messages(selector(), limit: 100, server: ctx.repo)
    contents(rows)
  end

  defp checkpoint_contents(ctx) do
    checkpoints = %{selector() | kind: "checkpoint_summary"}
    {:ok, rows} = Repo.get_messages(checkpoints, limit: 100, server: ctx.repo)
    contents(rows)
  end

  # The row a compaction writes beside the history it compacted.
  defp store_checkpoint(repo, summary) do
    {:ok, _row} =
      Repo.insert_message(
        Map.merge(selector(), %{
          owner_id: "default",
          sender: "compactor",
          role: "system",
          kind: "checkpoint_summary",
          content: summary,
          created_at: ~U[2026-03-14 09:01:30Z]
        }),
        server: repo
      )
  end

  # Through a second connection to the test's own database file: from now on
  # the database aborts any insert of a row with `content`.
  defp refuse_inserts_of(db_path, content) do
    {:ok, conn} = Sqlite3.open(db_path)

    try do
      :ok =
        Sqlite3.execute(conn, """
        CREATE TRIGGER refuse_test_row BEFORE INSERT ON messages
        WHEN NEW.content = '#{content}'
        BEGIN SELECT RAISE(ABORT, 'row refused by the test'); END;
        """)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  # Through a second connection to the test's own database file: from now on
  # the database aborts every delete from `messages`.
  defp refuse_deletes(db_path) do
    {:ok, conn} = Sqlite3.open(db_path)

    try do
      :ok =
        Sqlite3.execute(conn, """
        CREATE TRIGGER refuse_test_delete BEFORE DELETE ON messages
        BEGIN SELECT RAISE(ABORT, 'delete refused by the test'); END;
        """)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  defp seed(repo, rows) do
    Enum.each(rows, fn {role, content, created_at} ->
      {:ok, _row} =
        Repo.insert_message(
          Map.merge(selector(), %{
            owner_id: "default",
            sender: role,
            role: role,
            content: content,
            created_at: created_at
          }),
          server: repo
        )
    end)
  end

  defp selector do
    {channel, chat_id, thread_scope} = @key

    %{
      agent_id: "main",
      channel: channel,
      chat_id: chat_id,
      thread_scope: thread_scope,
      kind: "chat_message"
    }
  end

  defp stored_contents(rows), do: Enum.map(rows, fn {_role, content, _at} -> content end)
  defp contents(messages), do: Enum.map(messages, & &1.content)
end
