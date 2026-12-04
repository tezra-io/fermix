defmodule FermixCore.Memory.ConversationStoreLoadTest do
  @moduledoc """
  The store's in-memory entry for a conversation is either absent or that
  conversation's whole history up to the store's own bound, never a fragment
  (M106 §5.8, stage S2a): a message written outside any turn, into a
  conversation nobody has read since the store started, must land after the
  stored history and not in place of it.

  Each case keeps ONE store process across the write and the read, with the
  stored rows in the database before the conversation is first touched: a
  fresh store per step would re-create the very state under test.
  """

  use ExUnit.Case, async: true

  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.HistoryWriter
  alias FermixCore.Memory.Repo
  alias FermixCore.Providers.Anthropic.Messages
  alias FermixTestSupport.ConversationDrain

  @key {"telegram", "harbour-chat", :root}
  @other_key {"telegram", "pier-office", :root}
  @check_in "A check-in: did the Port Alder ferry work out on Saturday?"
  @follow_up "And the return ferry on Sunday evening?"
  @summary "Conversation checkpoint summary:\nThe owner is taking the 07:40 Saturday ferry."

  # Invented, with absolute timestamps so the stored order is fixed.
  @stored [
    {"user", "When does the ferry leave Port Alder on Saturday?", ~U[2026-03-14 09:00:00Z]},
    {"assistant", "The first Saturday ferry leaves Port Alder at 07:40.",
     ~U[2026-03-14 09:00:05Z]},
    {"user", "Remind me the evening before.", ~U[2026-03-14 09:01:00Z]}
  ]

  # The rows a compaction made before the split kept only newer turns could
  # leave: a turn it kept, stamped before the summary, which took the stamp of
  # the last turn it summarized.
  @left_behind [
    {"user", "Is the Port Alder pier open in March?", ~U[2026-03-13 18:00:00Z]},
    {"system", @summary, ~U[2026-03-13 18:00:30Z]},
    {"assistant", "It reopens on 1 March.", ~U[2026-03-13 18:01:00Z]}
  ]

  # SQLite work behind a loaded runner's file-server queue.
  @durable_write_wait_ms 10_000

  # The checkpoint row the compaction that wrote `@summary` wrote beside it.
  @checkpoint_row %{
    kind: "checkpoint_summary",
    role: "system",
    content: "The owner is taking the 07:40 Saturday ferry.",
    created_at: ~U[2026-03-14 08:59:00Z],
    metadata: nil
  }

  # A repo whose durable delete never lands: it answers a read with the rows it
  # was given and holds every delete unanswered, so a test can read and write
  # the store while a clear's delete has not reached the database.
  defmodule UndeletedRepo do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts) do
      {:ok, %{test_pid: Keyword.fetch!(opts, :test_pid), rows: Keyword.fetch!(opts, :rows)}}
    end

    @impl true
    def handle_call(:enabled?, _from, state), do: {:reply, true, state}

    def handle_call({:get_messages, _selector, limit}, _from, state) do
      {:reply, {:ok, Enum.take(state.rows, -limit)}, state}
    end

    def handle_call({:delete_messages, _selector}, _from, state) do
      send(state.test_pid, :delete_held)
      {:noreply, state}
    end

    def handle_call({:insert_message, attrs}, _from, state) do
      {:reply, {:ok, Map.put(attrs, :id, length(state.rows) + 1)}, state}
    end
  end

  # A repo that answers a load from the rows it holds, by kind, and keeps every
  # call it took, in order, for the test to read back.
  defmodule CountingRepo do
    use GenServer

    def start_link(opts) do
      GenServer.start_link(__MODULE__, Keyword.fetch!(opts, :rows),
        name: Keyword.fetch!(opts, :name)
      )
    end

    def calls(repo), do: GenServer.call(repo, :calls)

    @impl true
    def init(rows), do: {:ok, %{rows: rows, calls: []}}

    @impl true
    def handle_call(:calls, _from, state), do: {:reply, Enum.reverse(state.calls), state}

    def handle_call(request, _from, state) do
      {:reply, answer(request, state.rows), %{state | calls: [request | state.calls]}}
    end

    defp answer(:enabled?, _rows), do: true

    defp answer({:get_messages, %{kind: kind}, limit}, rows),
      do: {:ok, rows |> Enum.filter(&(&1.kind == kind)) |> Enum.take(-limit)}
  end

  # Answers a load from the rows it holds, as `CountingRepo` does, but holds
  # the first read of chat rows until the test sends `:release`, telling the
  # test it holds it. With `fail:`, it answers that read, and every chat read
  # after it, with that error. It takes every write.
  defmodule HeldLoadRepo do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts) do
      {:ok,
       %{
         test_pid: Keyword.fetch!(opts, :test_pid),
         rows: Keyword.fetch!(opts, :rows),
         fail: Keyword.get(opts, :fail),
         held: :not_yet
       }}
    end

    @impl true
    def handle_call(:enabled?, _from, state), do: {:reply, true, state}

    def handle_call({:get_messages, %{kind: "chat_message"}, _limit} = read, from, state)
        when state.held == :not_yet do
      send(state.test_pid, :load_held)
      {:noreply, %{state | held: {read, from}}}
    end

    def handle_call({:get_messages, _selector, _limit} = read, _from, state),
      do: {:reply, answer(read, state), state}

    def handle_call({:insert_message, attrs}, _from, state),
      do: {:reply, {:ok, Map.put(attrs, :id, 1)}, state}

    def handle_call({:delete_messages, _selector}, _from, state), do: {:reply, :ok, state}

    def handle_call({:replace_messages, _selector, _rows, _checkpoint}, _from, state),
      do: {:reply, :ok, state}

    @impl true
    def handle_info(:release, %{held: {read, from}} = state) do
      GenServer.reply(from, answer(read, state))
      {:noreply, %{state | held: :released}}
    end

    defp answer({:get_messages, %{kind: "chat_message"}, _limit}, %{fail: reason})
         when not is_nil(reason),
         do: {:error, reason}

    defp answer({:get_messages, %{kind: kind}, limit}, state),
      do: {:ok, state.rows |> Enum.filter(&(&1.kind == kind)) |> Enum.take(-limit)}
  end

  describe "a conversation nobody has read since the store started" do
    setup :start_durable_repo

    test "a message added out of turn lands after the stored history", ctx do
      seed(ctx.repo, @stored)
      store = start_store(ctx, max_messages: :infinity)

      :ok = ConversationStore.add_message(@key, "assistant", @check_in, server: store)

      assert contents(ConversationStore.get_history(@key, server: store)) ==
               stored_contents(@stored) ++ [@check_in]
    end

    test "under the store's message bound, the newest stored rows stay in front of it", ctx do
      earlier = [
        {"user", "Is the Port Alder pier open in March?", ~U[2026-03-13 18:00:00Z]},
        {"assistant", "It reopens on 1 March.", ~U[2026-03-13 18:00:04Z]}
      ]

      seed(ctx.repo, earlier ++ @stored)
      store = start_store(ctx, max_messages: 3)

      :ok = ConversationStore.add_message(@key, "assistant", @check_in, server: store)

      assert contents(ConversationStore.get_history(@key, server: store)) ==
               Enum.drop(stored_contents(@stored), 1) ++ [@check_in]
    end

    test "a later replace_history keeps the rows the add never loaded", ctx do
      seed(ctx.repo, @stored)
      store = start_store(ctx, max_messages: :infinity)

      :ok = ConversationStore.add_message(@key, "assistant", @check_in, server: store)
      ConversationDrain.await(store, @key)

      # What auto-compaction does: read the history, then replace it with what
      # it made of that read. Written back unchanged, nothing may be lost.
      history = ConversationStore.get_history(@key, server: store)
      :ok = ConversationStore.replace_history(@key, history, server: store)
      ConversationDrain.await(store, @key)

      assert durable_contents(ctx.repo) == stored_contents(@stored) ++ [@check_in]
    end

    test "a read with a small limit caches the whole window, not the slice", ctx do
      seed(ctx.repo, @stored)
      store = start_store(ctx, max_messages: :infinity)

      assert contents(ConversationStore.get_history(@key, 1, server: store)) ==
               Enum.take(stored_contents(@stored), -1)

      assert contents(ConversationStore.get_history(@key, server: store)) ==
               stored_contents(@stored)

      :ok = ConversationStore.add_message(@key, "assistant", @check_in, server: store)

      assert contents(ConversationStore.get_history(@key, server: store)) ==
               stored_contents(@stored) ++ [@check_in]
    end

    test "the stopped-turn marker closes a stored orphaned user turn", ctx do
      seed(ctx.repo, @stored)
      store = start_store(ctx, max_messages: :infinity)

      assert :marked = ConversationStore.append_stopped_marker(@key, "[stopped]", server: store)

      assert contents(ConversationStore.get_history(@key, server: store)) ==
               stored_contents(@stored) ++ ["[stopped]"]
    end

    test "the stopped-turn marker skips a stored turn that already has its reply", ctx do
      answered = @stored ++ [{"assistant", "I will.", ~U[2026-03-14 09:01:04Z]}]
      seed(ctx.repo, answered)
      store = start_store(ctx, max_messages: :infinity)

      assert :skipped = ConversationStore.append_stopped_marker(@key, "[stopped]", server: store)

      assert contents(ConversationStore.get_history(@key, server: store)) ==
               stored_contents(answered)
    end
  end

  # A cold load reads the conversation's rows, and its newest checkpoint row
  # for a history that begins with a summary, the one that row stands for, or
  # for one the read cut at its bound, whose summary may be among the rows it
  # left. A history read whole that holds no summary has no checkpoint.
  describe "what a cold load reads" do
    setup :start_writer

    test "a history with no summary: its rows, and no checkpoint row", ctx do
      repo = start_counting_repo([@checkpoint_row | chat_rows(@stored)])
      store = start_store(Map.put(ctx, :repo, repo), max_messages: :infinity)

      assert ConversationStore.get_history_snapshot(@key, server: store).checkpoint == nil

      assert [:enabled?, {:get_messages, %{kind: "chat_message"}, _limit}] =
               CountingRepo.calls(repo)
    end

    test "a history that begins with a summary: its rows, then its checkpoint row", ctx do
      summary = {"system", @summary, ~U[2026-03-14 08:59:00Z]}
      repo = start_counting_repo([@checkpoint_row | chat_rows([summary | @stored])])
      store = start_store(Map.put(ctx, :repo, repo), max_messages: :infinity)

      assert ConversationStore.get_history_snapshot(@key, server: store).checkpoint ==
               %{summary: @checkpoint_row.content, tainted?: false}

      assert [
               :enabled?,
               {:get_messages, %{kind: "chat_message"}, _limit},
               {:get_messages, %{kind: "checkpoint_summary"}, 1}
             ] = CountingRepo.calls(repo)
    end

    test "a history cut at the read's bound, with no summary: its rows, then the checkpoint row",
         ctx do
      bound = length(@stored) - 1
      repo = start_counting_repo([@checkpoint_row | chat_rows(@stored)])
      store = start_store(Map.put(ctx, :repo, repo), max_messages: bound)

      snapshot = ConversationStore.get_history_snapshot(@key, server: store)

      assert contents(snapshot.messages) == stored_contents(Enum.take(@stored, -bound))
      assert snapshot.checkpoint == %{summary: @checkpoint_row.content, tainted?: false}

      assert [
               :enabled?,
               {:get_messages, %{kind: "chat_message"}, ^bound},
               {:get_messages, %{kind: "checkpoint_summary"}, 1}
             ] = CountingRepo.calls(repo)
    end

    # The rows are counted as the Repo returned them: a content-less row the
    # load drops was still one of the rows the read's bound allowed.
    test "a read is cut at its bound though one of its rows is dropped", ctx do
      blank = {"assistant", " ", ~U[2026-03-14 09:02:00Z]}
      bound = length(@stored)
      repo = start_counting_repo([@checkpoint_row | chat_rows(@stored ++ [blank])])
      store = start_store(Map.put(ctx, :repo, repo), max_messages: bound)

      snapshot = ConversationStore.get_history_snapshot(@key, server: store)

      assert contents(snapshot.messages) == stored_contents(Enum.take(@stored, -(bound - 1)))
      assert snapshot.checkpoint == %{summary: @checkpoint_row.content, tainted?: false}
    end
  end

  # A compaction made before the split kept only newer turns could keep a
  # turn stamped before its summary, so the rows reload with the summary
  # behind it: a system message that does not lead, which the Anthropic
  # adapter refuses on every turn of the conversation.
  describe "rows a compaction left with a kept turn older than its summary" do
    setup :start_durable_repo

    test "load with the summary first and the turns in their order after it", ctx do
      seed(ctx.repo, @left_behind)
      store = start_store(ctx, max_messages: :infinity)

      assert contents(ConversationStore.get_history(@key, server: store)) == [
               @summary,
               "Is the Port Alder pier open in March?",
               "It reopens on 1 March."
             ]
    end

    test "reload into a transcript the Anthropic adapter takes", ctx do
      seed(ctx.repo, @left_behind)
      store = start_store(ctx, max_messages: :infinity)
      history = ConversationStore.get_history(@key, server: store)
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:anthropic_request, Jason.decode!(body)})
        Req.Test.json(conn, anthropic_reply())
      end)

      messages =
        [%{role: "system", content: "You are the owner's agent."}] ++
          Enum.map(history, &Map.take(&1, [:role, :content])) ++
          [%{role: "user", content: "What time does it leave?"}]

      assert {:ok, _turn} = Messages.chat(messages, [], anthropic_opts())
      assert_receive {:anthropic_request, request}
      assert request_system(request) =~ @summary

      assert Enum.map(request["messages"], & &1["role"]) == ["user", "assistant", "user"]
    end
  end

  # A request for a conversation that is not in memory waits for its load,
  # which the store asks its writer for once; the store answers everything
  # else meanwhile.
  describe "requests that arrive while a conversation loads" do
    setup :start_writer

    test "are served once it has loaded, in the order they came", ctx do
      repo = start_supervised!({HeldLoadRepo, test_pid: self(), rows: chat_rows(@stored)})
      store = start_store(Map.put(ctx, :repo, repo), max_messages: :infinity)
      in_memory = [%{role: "user", content: "Which pier does the 07:40 leave from?"}]
      :ok = ConversationStore.replace_history(@other_key, in_memory, server: store)

      requests =
        Enum.map(
          [
            {:add_message, @key, "assistant", @check_in, []},
            {:get_history, @key, nil},
            {:clear, @key},
            {:add_message, @key, "user", @follow_up, []},
            {:get_history, @key, nil}
          ],
          &:gen_server.send_request(store, &1)
        )

      assert_receive :load_held, @durable_write_wait_ms

      assert contents(ConversationStore.get_history(@other_key, server: store)) ==
               ["Which pier does the 07:40 leave from?"]

      assert Enum.all?(requests, &(:gen_server.wait_response(&1, 0) == :timeout))

      send(repo, :release)

      assert Enum.map(requests, &reply!/1) == [
               :ok,
               stored_contents(@stored) ++ [@check_in],
               :ok,
               :ok,
               [@follow_up]
             ]
    end

    test "fail each caller when the load fails, and the store stays up", ctx do
      repo =
        start_supervised!(
          {HeldLoadRepo, test_pid: self(), rows: chat_rows(@stored), fail: :disk_busy}
        )

      store = start_store(Map.put(ctx, :repo, repo), max_messages: :infinity)
      store_pid = Process.whereis(store)

      callers =
        await_taken(store, fn ->
          [
            Task.async(fn -> catch_exit(ConversationStore.get_history(@key, server: store)) end),
            Task.async(fn ->
              catch_exit(ConversationStore.add_message(@key, "user", @check_in, server: store))
            end)
          ]
        end)

      assert_receive :load_held, @durable_write_wait_ms
      send(repo, :release)

      assert Enum.map(callers, &Task.await(&1, @durable_write_wait_ms)) == [
               {:conversation_load_failed, :disk_busy},
               {:conversation_load_failed, :disk_busy}
             ]

      assert Process.whereis(store) == store_pid
      assert :sys.get_state(store).conversations == %{}

      assert catch_exit(ConversationStore.get_history(@key, server: store)) ==
               {:conversation_load_failed, :disk_busy}
    end
  end

  describe "durable memory off" do
    setup :start_writer

    test "with no repo there is nothing to load", ctx do
      store = start_store(Map.put(ctx, :repo, nil), max_messages: :infinity)

      :ok = ConversationStore.add_message(@key, "assistant", @check_in, server: store)

      assert contents(ConversationStore.get_history(@key, server: store)) == [@check_in]
    end

    test "with the repo disabled there is nothing to load", ctx do
      repo = :"conversation_load_disabled_repo_#{System.unique_integer([:positive])}"
      start_supervised!({Repo, name: repo, enabled: false}, id: repo)
      store = start_store(Map.put(ctx, :repo, repo), max_messages: :infinity)

      assert :skipped = ConversationStore.append_stopped_marker(@key, "[stopped]", server: store)
      :ok = ConversationStore.add_message(@key, "assistant", @check_in, server: store)

      assert contents(ConversationStore.get_history(@key, server: store)) == [@check_in]
    end
  end

  describe "a cleared conversation" do
    setup :start_writer

    test "stays cleared while its durable delete has not landed", ctx do
      rows =
        Enum.map(@stored, fn {role, content, at} ->
          %{role: role, content: content, created_at: at, metadata: nil}
        end)

      repo = start_supervised!({UndeletedRepo, test_pid: self(), rows: rows})

      store = start_store(Map.put(ctx, :repo, repo), max_messages: :infinity)

      assert contents(ConversationStore.get_history(@key, server: store)) ==
               stored_contents(@stored)

      :ok = ConversationStore.clear(@key, server: store)
      assert_receive :delete_held, @durable_write_wait_ms

      assert ConversationStore.get_history(@key, server: store) == []

      :ok = ConversationStore.add_message(@key, "assistant", @check_in, server: store)

      assert contents(ConversationStore.get_history(@key, server: store)) == [@check_in]
    end
  end

  defp start_durable_repo(ctx) do
    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-conversation-load-#{unique}.db")
    repo = :"conversation_load_repo_#{unique}"

    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path}, id: repo)

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    {:ok, writer} = start_writer(ctx)
    {:ok, [repo: repo] ++ writer}
  end

  # The store's durable steps run in a writer the test owns, so a test can
  # wait for them to finish instead of sleeping.
  defp start_writer(_ctx) do
    unique = System.unique_integer([:positive])
    name = :"conversation_load_writer_#{unique}"
    tasks = :"conversation_load_tasks_#{unique}"
    start_supervised!({HistoryWriter, name: name, task_supervisor: tasks})
    {:ok, writer: name}
  end

  defp start_store(ctx, opts) do
    name = :"conversation_load_store_#{System.unique_integer([:positive])}"

    # The ids the stored rows carry, named here rather than read from app env.
    base = [
      name: name,
      repo: ctx.repo,
      writer: ctx.writer,
      agent_id: "main",
      owner_id: "default"
    ]

    start_supervised!({ConversationStore, base ++ opts}, id: name)

    name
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

  # Starts the callers `start` returns and waits until the store has taken
  # each one's call, which a trace session of the test's own reports
  # (`:receive` on the store), and handled it.
  defp await_taken(store, start) do
    pid = Process.whereis(store)
    session = :trace.session_create(:conversation_load_taken, self(), [])

    try do
      1 = :trace.process(session, pid, true, [:receive])
      callers = start.()

      for %Task{pid: caller} <- callers do
        assert_receive {:trace, ^pid, :receive, {:"$gen_call", {^caller, _tag}, _request}},
                       @durable_write_wait_ms
      end

      _state = :sys.get_state(pid)
      callers
    after
      :trace.session_destroy(session)
    end
  end

  defp reply!(request) do
    assert {:reply, reply} = :gen_server.receive_response(request, @durable_write_wait_ms)
    if is_list(reply), do: contents(reply), else: reply
  end

  defp start_counting_repo(rows) do
    name = :"conversation_load_counting_repo_#{System.unique_integer([:positive])}"
    start_supervised!({CountingRepo, name: name, rows: rows}, id: name)
    name
  end

  # Chat rows as the Repo returns them.
  defp chat_rows(rows) do
    Enum.map(rows, fn {role, content, created_at} ->
      %{kind: "chat_message", role: role, content: content, created_at: created_at, metadata: nil}
    end)
  end

  defp anthropic_opts do
    [
      api_key: "sk-ant-test",
      model: "claude-sonnet-4-6",
      base_url: "https://api.anthropic.com/v1",
      req_options: [plug: {Req.Test, __MODULE__}]
    ]
  end

  defp anthropic_reply do
    %{
      "id" => "msg_01",
      "model" => "claude-sonnet-4-6",
      "stop_reason" => "end_turn",
      "content" => [%{"type" => "text", "text" => "At 07:40."}],
      "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
    }
  end

  defp request_system(%{"system" => system}) when is_binary(system), do: system
  defp request_system(%{"system" => blocks}), do: Enum.map_join(blocks, "\n", & &1["text"])

  defp durable_contents(repo) do
    {:ok, rows} = Repo.get_messages(selector(), limit: 100, server: repo)
    contents(rows)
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
