defmodule FermixCore.Memory.ConversationStoreTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.HistoryWriter
  alias FermixCore.Memory.Repo
  alias FermixCore.Memory.Scope
  alias FermixCore.Resource.Registry
  alias FermixTestSupport.ConversationDrain
  alias FermixTestSupport.TelemetryCapture

  defmodule FlakyRepo do
    use GenServer

    def start_link(opts) do
      GenServer.start_link(__MODULE__, opts)
    end

    @impl true
    def init(opts) do
      {:ok,
       %{
         test_pid: Keyword.fetch!(opts, :test_pid),
         failures_remaining: Keyword.get(opts, :failures_remaining, 0)
       }}
    end

    @impl true
    def handle_call(:enabled?, _from, state), do: {:reply, true, state}

    # It holds no stored rows; the store reads a conversation before its first
    # write to it.
    def handle_call({:get_messages, _selector, _limit}, _from, state),
      do: {:reply, {:ok, []}, state}

    def handle_call({:insert_message, attrs}, _from, state) do
      send(state.test_pid, {:insert_attempt, attrs.role, attrs.content})

      if state.failures_remaining > 0 do
        {:reply, {:error, :disk_busy},
         %{state | failures_remaining: state.failures_remaining - 1}}
      else
        {:reply, {:ok, Map.put(attrs, :id, state.failures_remaining)}, state}
      end
    end
  end

  defmodule BlockingRepo do
    use GenServer

    def start_link(opts) do
      GenServer.start_link(__MODULE__, opts)
    end

    @impl true
    def init(opts) do
      {:ok, %{test_pid: Keyword.fetch!(opts, :test_pid)}}
    end

    @impl true
    def handle_call(:enabled?, _from, state), do: {:reply, true, state}

    def handle_call({:replace_messages, selector, rows, _checkpoint}, _from, state) do
      send(state.test_pid, {:replace_started, self(), selector})

      receive do
        :continue_replace -> :ok
      end

      send(state.test_pid, {:replaced, Enum.map(rows, & &1.content)})
      {:reply, :ok, state}
    end
  end

  # Answers a read at once and holds each write, telling the test which one it
  # holds, until the test sends `:release`: a Repo busy behind other work.
  # With `refuse:`, it then answers the write with that error.
  defmodule HoldingRepo do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts) do
      {:ok,
       %{test_pid: Keyword.fetch!(opts, :test_pid), refuse: Keyword.get(opts, :refuse), held: nil}}
    end

    @impl true
    def handle_call({:get_messages, _selector, _limit}, _from, state),
      do: {:reply, {:ok, []}, state}

    def handle_call(write, from, %{held: nil} = state) do
      send(state.test_pid, {:held, elem(write, 0)})
      {:noreply, %{state | held: {write, from}}}
    end

    @impl true
    def handle_info(:release, %{held: {write, from}} = state) do
      GenServer.reply(from, answer(write, state.refuse))
      {:noreply, %{state | held: nil}}
    end

    defp answer(_write, reason) when not is_nil(reason), do: {:error, reason}
    defp answer({:insert_message, attrs}, nil), do: {:ok, Map.put(attrs, :id, 1)}
    defp answer(_history_write, nil), do: :ok
  end

  # Registered under a name, as the application's Repo is, so the store must
  # ask it whether storage is on (a pid skips the question), and never
  # answers that question: a Repo busy past every bound.
  defmodule SilentRepo do
    use GenServer

    def start_link(opts) do
      GenServer.start_link(__MODULE__, Keyword.fetch!(opts, :test_pid),
        name: Keyword.fetch!(opts, :name)
      )
    end

    @impl true
    def init(test_pid), do: {:ok, test_pid}

    @impl true
    def handle_call(:enabled?, _from, test_pid) do
      send(test_pid, {:asked, :enabled?})
      {:noreply, test_pid}
    end
  end

  @key {"telegram", "chat_123", :root}
  @key2 {"discord", "chat_456", :root}
  # SQLite work behind a loaded runner's file-server queue.
  @durable_write_wait_ms 10_000

  setup do
    name = :"conv_store_#{System.unique_integer([:positive])}"
    start_supervised!({ConversationStore, name: name, max_messages: 5, repo: nil})
    %{store: name}
  end

  defp sync(store), do: :sys.get_state(store)

  defp wait_for_message_count(repo, selector, expected, attempts \\ 1_000)

  defp wait_for_message_count(repo, selector, expected, attempts) when attempts > 0 do
    case Repo.message_count(selector, server: repo) do
      {:ok, ^expected} ->
        :ok

      _other ->
        Process.sleep(10)
        wait_for_message_count(repo, selector, expected, attempts - 1)
    end
  end

  defp wait_for_message_count(repo, selector, expected, 0) do
    flunk("timed out waiting for #{expected} persisted messages: #{inspect({repo, selector})}")
  end

  defp chat_selector(key) do
    %{
      agent_id: "main",
      channel: elem(key, 0),
      chat_id: elem(key, 1),
      thread_scope: elem(key, 2),
      kind: "chat_message"
    }
  end

  # --- add_message + get_history ---

  test "stores a message and retrieves it", %{store: store} do
    ConversationStore.add_message(@key, "user", "hello", server: store)
    sync(store)

    history = ConversationStore.get_history(@key, server: store)
    assert [%{role: "user", content: "hello", timestamp: %DateTime{}}] = history
  end

  test "returns messages in chronological order (oldest first)", %{store: store} do
    ConversationStore.add_message(@key, "user", "first", server: store)
    ConversationStore.add_message(@key, "assistant", "second", server: store)
    ConversationStore.add_message(@key, "user", "third", server: store)
    sync(store)

    history = ConversationStore.get_history(@key, server: store)
    assert ["first", "second", "third"] == Enum.map(history, & &1.content)
  end

  test "drops a content-less turn of any role instead of storing it", %{store: store} do
    ConversationStore.add_message(@key, "user", "are you there?", server: store)
    # An empty model completion...
    assert :ok = ConversationStore.add_message(@key, "assistant", "", server: store)
    assert :ok = ConversationStore.add_message(@key, "assistant", "   \n  ", server: store)
    # ...and a captionless image upload (image rides transiently, content is "").
    assert :ok = ConversationStore.add_message(@key, "user", "", server: store)
    ConversationStore.add_message(@key, "user", "still there?", server: store)
    sync(store)

    # No blank turn enters history (replayed, an empty text block 400s Anthropic
    # with "text content blocks must be non-empty"); the real turns remain.
    history = ConversationStore.get_history(@key, server: store)
    assert ["are you there?", "still there?"] == Enum.map(history, & &1.content)
  end

  test "returns empty list for unknown conversation", %{store: store} do
    assert [] == ConversationStore.get_history({"unknown", "key", :root}, server: store)
  end

  test "isolates conversations by key", %{store: store} do
    ConversationStore.add_message(@key, "user", "msg1", server: store)
    ConversationStore.add_message(@key2, "user", "msg2", server: store)
    sync(store)

    assert [%{content: "msg1"}] = ConversationStore.get_history(@key, server: store)
    assert [%{content: "msg2"}] = ConversationStore.get_history(@key2, server: store)
  end

  # --- append_stopped_marker (stopped-turn marker) ---

  test "append_stopped_marker closes an orphaned user turn with an assistant marker",
       %{store: store} do
    ConversationStore.add_message(@key, "user", "the stopped question", server: store)
    sync(store)

    assert :marked = ConversationStore.append_stopped_marker(@key, "[stopped]", server: store)
    sync(store)

    history = ConversationStore.get_history(@key, server: store)

    assert [
             %{role: "user", content: "the stopped question"},
             %{role: "assistant", content: "[stopped]"}
           ] = history
  end

  test "append_stopped_marker skips when the last message is not a user turn",
       %{store: store} do
    ConversationStore.add_message(@key, "user", "answered question", server: store)
    ConversationStore.add_message(@key, "assistant", "the answer", server: store)
    sync(store)

    assert :skipped = ConversationStore.append_stopped_marker(@key, "[stopped]", server: store)
    sync(store)

    history = ConversationStore.get_history(@key, server: store)
    assert ["answered question", "the answer"] == Enum.map(history, & &1.content)
  end

  test "append_stopped_marker skips when the conversation has no history", %{store: store} do
    assert :skipped = ConversationStore.append_stopped_marker(@key, "[stopped]", server: store)
    assert [] == ConversationStore.get_history(@key, server: store)
  end

  # --- Rolling window / compaction ---

  test "compacts messages when over max_messages limit", %{store: store} do
    for i <- 1..8 do
      ConversationStore.add_message(@key, "user", "msg_#{i}", server: store)
    end

    sync(store)

    history = ConversationStore.get_history(@key, server: store)
    assert length(history) == 5
    # Oldest dropped, newest kept
    assert "msg_4" == hd(history).content
    assert "msg_8" == List.last(history).content
  end

  test "replace_history swaps the cached conversation atomically", %{store: store} do
    ConversationStore.add_message(@key, "user", "old one", server: store)
    ConversationStore.add_message(@key, "assistant", "old two", server: store)

    assert :ok =
             ConversationStore.replace_history(
               @key,
               [
                 %{role: "system", content: "Conversation checkpoint summary:\nold one/two"},
                 %{role: "user", content: "latest question"}
               ],
               server: store
             )

    history = ConversationStore.get_history(@key, server: store)

    assert Enum.map(history, & &1.content) == [
             "Conversation checkpoint summary:\nold one/two",
             "latest question"
           ]
  end

  # The conversation's checkpoint is the one the last accepted replace
  # carried, none included: the one before it no longer leads the history.
  test "a replace that carries no checkpoint leaves the conversation none", %{store: store} do
    summary = %{role: "system", content: "Conversation checkpoint summary:\nThe 07:40 ferry."}

    :ok =
      ConversationStore.replace_history(@key, [summary],
        server: store,
        checkpoint: checkpoint_of(@key)
      )

    assert %{summary: "The owner takes the 07:40 ferry."} =
             ConversationStore.get_history_snapshot(@key, server: store).checkpoint

    :ok =
      ConversationStore.replace_history(@key, [%{role: "user", content: "A new plan."}],
        server: store
      )

    assert ConversationStore.get_history_snapshot(@key, server: store).checkpoint == nil
  end

  # --- get_history with limit ---

  test "get_history respects limit parameter", %{store: store} do
    for i <- 1..5 do
      ConversationStore.add_message(@key, "user", "msg_#{i}", server: store)
    end

    sync(store)

    history = ConversationStore.get_history(@key, 3, server: store)
    assert length(history) == 3
    # Returns the 3 most recent
    assert ["msg_3", "msg_4", "msg_5"] == Enum.map(history, & &1.content)
  end

  # --- clear ---

  test "clear removes conversation history", %{store: store} do
    ConversationStore.add_message(@key, "user", "hello", server: store)
    sync(store)

    ConversationStore.clear(@key, server: store)
    sync(store)

    assert [] == ConversationStore.get_history(@key, server: store)
  end

  test "clear does not affect other conversations", %{store: store} do
    ConversationStore.add_message(@key, "user", "msg1", server: store)
    ConversationStore.add_message(@key2, "user", "msg2", server: store)
    sync(store)

    ConversationStore.clear(@key, server: store)
    sync(store)

    assert [] == ConversationStore.get_history(@key, server: store)
    assert [%{content: "msg2"}] = ConversationStore.get_history(@key2, server: store)
  end

  # --- list_conversations ---

  test "list_conversations returns active keys", %{store: store} do
    ConversationStore.add_message(@key, "user", "hi", server: store)
    ConversationStore.add_message(@key2, "user", "hey", server: store)
    sync(store)

    keys = ConversationStore.list_conversations(server: store)
    assert Enum.sort(keys) == Enum.sort([@key, @key2])
  end

  test "list_conversations returns empty when no conversations", %{store: store} do
    assert [] == ConversationStore.list_conversations(server: store)
  end

  test "cleared conversation removed from list", %{store: store} do
    ConversationStore.add_message(@key, "user", "hi", server: store)
    sync(store)

    ConversationStore.clear(@key, server: store)
    sync(store)

    assert [] == ConversationStore.list_conversations(server: store)
  end

  # --- Telemetry ---

  test "emits telemetry on add_message", %{store: store} do
    ref =
      :telemetry_test.attach_event_handlers(self(), [
        [:fermix, :memory, :message]
      ])

    ConversationStore.add_message(@key, "user", "hello", server: store)
    sync(store)

    assert_received {[:fermix, :memory, :message], ^ref, %{count: 1},
                     %{channel: "telegram", chat_id: "chat_123"}}
  end

  test "telemetry includes synchronous write latency", %{store: store} do
    ref =
      :telemetry_test.attach_event_handlers(self(), [
        [:fermix, :memory, :message]
      ])

    ConversationStore.add_message(@key, "user", "hello", server: store)

    assert_received {[:fermix, :memory, :message], ^ref, measurements, metadata}
    assert measurements.count == 1
    assert is_integer(measurements.duration_us)
    assert measurements.duration_us >= 0
    assert measurements.durable_write_us == 0
    assert metadata.durable? == false
  end

  # A store with a Repo hands every durable step to its writer and never asks
  # whether its Repo runs: whether the engine keeps a database is decided as
  # the application builds its tree (`repo: nil` where it keeps none). A
  # store started over a Repo name nothing registers is one whose Repo is
  # away: its steps wait for it as long as the store was told
  # (`durable_repo_wait_ms`, nothing here), then fail, loudly, and the store
  # forgets the conversation, whose next read fails as its load does.
  test "a store over a Repo that is not running hands it every step, which fails loudly" do
    unique = System.unique_integer([:positive])
    repo_name = :"missing_conversation_repo_#{unique}"
    store = :"conv_store_unregistered_repo_#{unique}"
    key = {"telegram", "chat_unregistered_repo_#{unique}", :root}
    writer = start_writer()

    start_supervised!(
      {ConversationStore, name: store, max_messages: 5, repo: repo_name, writer: writer},
      id: store
    )

    TelemetryCapture.attach([[:fermix, :memory, :message]], chat_id: elem(key, 1))

    # The writer holds the first step until the second is in its queue: once a
    # step has failed, the message would find the conversation forgotten.
    :ok = :sys.suspend(writer)

    log =
      capture_log(fn ->
        :ok =
          ConversationStore.replace_history(key, [%{role: "user", content: "hello"}],
            server: store
          )

        :ok = ConversationStore.add_message(key, "assistant", "hi", server: store)
        :ok = :sys.resume(writer)
        ConversationDrain.await(store, key)
        _state = :sys.get_state(store)
        Logger.flush()
      end)

    assert_received {:telemetry, [:fermix, :memory, :message], _measurements, %{durable?: true}}

    assert log =~
             "conversation durable replace failed for telegram/#{elem(key, 1)}: its Repo was not running"

    assert log =~
             "conversation durable insert failed for telegram/#{elem(key, 1)}: its Repo was not running"

    assert log =~ "conversation telegram/#{elem(key, 1)} dropped from memory"
    assert :sys.get_state(store).conversations[key] == nil

    capture_log(fn ->
      assert {:conversation_load_failed, :repo_not_running} =
               catch_exit(ConversationStore.get_history(key, server: store))
    end)
  end

  # --- Guards ---

  test "rejects non-tuple conversation key", %{store: store} do
    assert_raise FunctionClauseError, fn ->
      apply(ConversationStore, :add_message, ["bad_key", "user", "hi", [server: store]])
    end
  end

  test "rejects non-string role", %{store: store} do
    assert_raise FunctionClauseError, fn ->
      ConversationStore.add_message(@key, :user, "hi", server: store)
    end
  end

  test "rejects non-string content", %{store: store} do
    assert_raise FunctionClauseError, fn ->
      ConversationStore.add_message(@key, "user", 123, server: store)
    end
  end

  describe "durable persistence" do
    setup do
      unique = System.unique_integer([:positive])
      db_path = Path.join(System.tmp_dir!(), "fermix-conversation-store-#{unique}.db")
      repo_name = :"conversation_repo_#{unique}"
      store_name = :"conversation_store_#{unique}"

      start_supervised!({Repo, name: repo_name, enabled: true, database_path: db_path})

      start_supervised!(%{
        id: store_name,
        start:
          {ConversationStore, :start_link, [[name: store_name, max_messages: 5, repo: repo_name]]}
      })

      on_exit(fn ->
        Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], fn path ->
          FermixTestSupport.SafeRm.rm(path)
        end)
      end)

      %{repo: repo_name, store: store_name}
    end

    test "reloads conversation history from sqlite after the store restarts", %{
      repo: repo,
      store: store
    } do
      ConversationStore.add_message(@key, "user", "hello", server: store)
      ConversationStore.add_message(@key, "assistant", "hi there", server: store)
      sync(store)
      wait_for_message_count(repo, chat_selector(@key), 2)

      assert :ok = GenServer.stop(store)

      restarted = :"conversation_store_restarted_#{System.unique_integer([:positive])}"

      start_supervised!(%{
        id: restarted,
        start: {ConversationStore, :start_link, [[name: restarted, max_messages: 5, repo: repo]]}
      })

      history = ConversationStore.get_history(@key, server: restarted)
      assert ["hello", "hi there"] == Enum.map(history, & &1.content)
    end

    test "backfills persisted history after cache eviction while keeping a rolling hot window", %{
      repo: repo,
      store: store
    } do
      for i <- 1..8 do
        ConversationStore.add_message(@key, "user", "msg_#{i}", server: store)
      end

      sync(store)
      wait_for_message_count(repo, chat_selector(@key), 8)

      :sys.replace_state(store, fn state ->
        %{state | conversations: %{}}
      end)

      history = ConversationStore.get_history(@key, 8, server: store)
      assert Enum.map(history, & &1.content) == Enum.map(1..8, &"msg_#{&1}")

      cached = :sys.get_state(store).conversations[@key]
      assert length(cached) == 5
      assert Enum.map(Enum.reverse(cached), & &1.content) == Enum.map(4..8, &"msg_#{&1}")
    end

    test "excludes checkpoint summaries from chat history backfill", %{
      repo: repo,
      store: store
    } do
      ConversationStore.add_message(@key, "user", "visible chat", server: store)
      wait_for_message_count(repo, chat_selector(@key), 1)

      assert {:ok, _checkpoint} =
               Repo.insert_message(
                 %{
                   agent_id: "main",
                   owner_id: "default",
                   channel: elem(@key, 0),
                   chat_id: elem(@key, 1),
                   thread_scope: elem(@key, 2),
                   sender: "compactor",
                   role: "system",
                   kind: "checkpoint_summary",
                   content: "hidden checkpoint"
                 },
                 server: repo
               )

      :sys.replace_state(store, fn state ->
        %{state | conversations: %{}}
      end)

      history = ConversationStore.get_history(@key, 5, server: store)
      assert Enum.map(history, & &1.content) == ["visible chat"]
    end

    test "excludes content-less turns persisted before the write guard", %{
      repo: repo,
      store: store
    } do
      ConversationStore.add_message(@key, "user", "before", server: store)
      wait_for_message_count(repo, chat_selector(@key), 1)

      # Simulate poisoned rows written by an older build (the write guard would
      # reject them today): a blank assistant completion AND a captionless image
      # user turn. On backfill both must be dropped, not replayed.
      for {sender, role} <- [{"main", "assistant"}, {"Sujeeth", "user"}] do
        assert {:ok, _blank} =
                 Repo.insert_message(
                   %{
                     agent_id: "main",
                     owner_id: "default",
                     channel: elem(@key, 0),
                     chat_id: elem(@key, 1),
                     thread_scope: elem(@key, 2),
                     sender: sender,
                     role: role,
                     kind: "chat_message",
                     content: ""
                   },
                   server: repo
                 )
      end

      ConversationStore.add_message(@key, "user", "after", server: store)
      wait_for_message_count(repo, chat_selector(@key), 4)

      :sys.replace_state(store, fn state ->
        %{state | conversations: %{}}
      end)

      history = ConversationStore.get_history(@key, 5, server: store)
      assert Enum.map(history, & &1.content) == ["before", "after"]
    end

    test "telemetry marks durable enqueue and async sqlite persistence", %{
      store: store
    } do
      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:fermix, :memory, :message],
          [:fermix, :memory, :message_persist]
        ])

      ConversationStore.add_message(@key, "user", "hello", server: store)

      assert_received {[:fermix, :memory, :message], ^ref, measurements, metadata}
      assert measurements.count == 1
      assert is_integer(measurements.duration_us)
      assert measurements.durable_write_us == 0
      assert metadata.durable? == true

      # The sqlite persist is async by design — that separation is what this test
      # exists to prove — so the wait needs a bound sized for a loaded runner, not
      # the 100ms assert_receive default (observed timing out on linux-x64 CI while
      # the same commit passed elsewhere). Same budget and same reason as the
      # durable-write-retry assertion below. assert_receive still returns the
      # instant the event arrives, and every field below is still asserted.
      assert_receive {[:fermix, :memory, :message_persist], ^ref, persist_measurements,
                      persist_metadata},
                     2_000

      assert persist_measurements.count == 1
      assert is_integer(persist_measurements.duration_us)
      assert persist_metadata.status == :ok
      assert persist_metadata.attempt == 1
    end

    test "replace_history swaps sqlite-backed chat history", %{repo: repo, store: store} do
      ConversationStore.add_message(@key, "user", "old", server: store)
      wait_for_message_count(repo, chat_selector(@key), 1)

      assert :ok =
               ConversationStore.replace_history(
                 @key,
                 [
                   %{role: "system", content: "Conversation checkpoint summary:\nold"},
                   %{role: "user", content: "new"}
                 ],
                 server: store
               )

      assert Enum.map(ConversationStore.get_history(@key, server: store), & &1.content) == [
               "Conversation checkpoint summary:\nold",
               "new"
             ]

      wait_for_message_count(repo, chat_selector(@key), 2)

      assert {:ok, rows} = Repo.get_messages(chat_selector(@key), server: repo, limit: 10)
      assert Enum.map(rows, & &1.content) == ["Conversation checkpoint summary:\nold", "new"]
    end

    # The checkpoint is written in the Repo's own process, where a value it
    # cannot write would raise and take the Repo down, and every child after
    # it. It is checked in the caller's process instead, as the write reads it.
    test "a checkpoint the Repo could not write raises in the caller, and nothing is taken",
         %{repo: repo, store: store} do
      repo_pid = Process.whereis(repo)
      replacement = [%{role: "user", content: "the 07:40 ferry"}]

      partial = %{
        message: %{
          kind: "checkpoint_summary",
          channel: elem(@key, 0),
          chat_id: elem(@key, 1),
          thread_scope: elem(@key, 2)
        },
        revision: %{}
      }

      assert_raise KeyError, fn ->
        ConversationStore.replace_history(@key, replacement, server: store, checkpoint: partial)
      end

      unencodable = put_in(checkpoint_of(@key).message.metadata, %{"from" => self()})

      assert_raise Protocol.UndefinedError, fn ->
        ConversationStore.replace_history(@key, replacement,
          server: store,
          checkpoint: unencodable
        )
      end

      assert ConversationStore.get_history(@key, server: store) == []
      assert Process.whereis(repo) == repo_pid
    end

    # A replace's messages are normalized in the store's process and written
    # in the Repo's, where a value either could not take would raise and take
    # that process down. They are checked in the caller's process instead,
    # beside the checkpoint.
    test "a message the store could not take raises in the caller, and the store lives",
         %{store: store} do
      store_pid = Process.whereis(store)

      assert_raise ArgumentError, fn ->
        ConversationStore.replace_history(@key, [%{role: "user"}], server: store)
      end

      assert ConversationStore.get_history(@key, server: store) == []
      assert Process.whereis(store) == store_pid
    end

    test "a row the Repo could not write raises in the caller, and the Repo lives",
         %{repo: repo, store: store} do
      repo_pid = Process.whereis(repo)
      replacement = [%{role: "user", content: "the 07:40 ferry"}]

      assert_raise ArgumentError, fn ->
        ConversationStore.replace_history(@key, replacement, server: store, agent_id: nil)
      end

      assert_raise Protocol.UndefinedError, fn ->
        ConversationStore.replace_history(@key, replacement,
          server: store,
          metadata: %{"from" => self()}
        )
      end

      assert ConversationStore.get_history(@key, server: store) == []
      assert Process.whereis(repo) == repo_pid
    end

    # A row's metadata is the markers its message carries, when it carries
    # any, and its thread scope is the conversation's: the Repo's process
    # writes both, so both are checked with the rest of the row.
    test "a marker or a thread scope the Repo could not write raises in the caller, and the Repo lives",
         %{repo: repo, store: store} do
      repo_pid = Process.whereis(repo)
      spoken = %{role: "user", content: "the 07:40 ferry", spoken: true, call_uuid: <<255>>}
      unscoped = {elem(@key, 0), elem(@key, 1), 1.5}

      assert_raise Jason.EncodeError, fn ->
        ConversationStore.replace_history(@key, [spoken], server: store)
      end

      assert_raise FunctionClauseError, fn ->
        ConversationStore.replace_history(unscoped, [Map.take(spoken, [:role, :content])],
          server: store
        )
      end

      assert ConversationStore.get_history(@key, server: store) == []
      assert ConversationStore.list_conversations(server: store) == []
      assert Process.whereis(repo) == repo_pid
    end

    test "replace_history returns after cache update while durable replacement runs async" do
      repo = start_supervised!({BlockingRepo, test_pid: self()})
      store = :"conversation_store_async_replace_#{System.unique_integer([:positive])}"
      writer = start_writer()

      start_supervised!(%{
        id: store,
        start:
          {ConversationStore, :start_link,
           [[name: store, max_messages: 5, repo: repo, writer: writer]]}
      })

      task =
        Task.async(fn ->
          ConversationStore.replace_history(
            @key,
            [
              %{role: "system", content: "Conversation checkpoint summary:\nold"},
              %{role: "user", content: "new"}
            ],
            server: store
          )
        end)

      assert_receive {:replace_started, ^repo, _selector}

      result_before_release = Task.yield(task, 100)

      assert Enum.map(ConversationStore.get_history(@key, server: store), & &1.content) == [
               "Conversation checkpoint summary:\nold",
               "new"
             ]

      send(repo, :continue_replace)
      _result_after_release = result_before_release || Task.await(task, 1_000)

      assert_receive {:replaced, ["Conversation checkpoint summary:\nold", "new"]}

      assert result_before_release == {:ok, :ok}
    end

    # STORE-5: a write that fails for good leaves the turn out of the
    # database, so the store drops the conversation from memory: the next read
    # is what the database holds, in this store as in the next one. The caller
    # had its answer at once, and the cache was ahead while the write was on
    # its way.
    test "a write that fails for good drops its conversation from memory", %{store: _store} do
      repo = start_supervised!({HoldingRepo, test_pid: self(), refuse: :disk_busy})
      store = start_refused_store(repo)

      log =
        capture_log(fn ->
          assert :ok =
                   ConversationStore.add_message(@key, "user", "do not block reply",
                     server: store
                   )

          assert_receive {:held, :insert_message}, @durable_write_wait_ms

          assert [%{content: "do not block reply"}] =
                   ConversationStore.get_history(@key, server: store)

          # The durable write (and its failure log) runs inside the writer's
          # task; wait for that step to end, then flush the Logger into the
          # capture handler. Deterministic where Process.sleep/1 flaked.
          send(repo, :release)
          ConversationDrain.await(store, @key)
          Logger.flush()
        end)

      assert ConversationStore.get_history(@key, server: store) == []
      assert ConversationStore.get_history(@key, server: start_refused_store(repo)) == []
      assert log =~ "conversation durable write failed after 1 attempts"
      assert log =~ "conversation telegram/chat_123 dropped from memory"
    end

    # STORE-6's rule within one store: a forgotten conversation's version never
    # comes back, so a compaction that read the history the store forgot
    # cannot write it back over what the database holds.
    test "a snapshot taken before a failed write's forgetting is refused as stale after it",
         %{store: _store} do
      repo = start_supervised!({HoldingRepo, test_pid: self(), refuse: :disk_busy})
      store = start_refused_store(repo)

      log =
        capture_log(fn ->
          :ok = ConversationStore.add_message(@key, "user", "Which pier?", server: store)
          assert_receive {:held, :insert_message}, @durable_write_wait_ms
          snapshot = ConversationStore.get_history_snapshot(@key, server: store)
          send(repo, :release)
          ConversationDrain.await(store, @key)

          assert {:error, :stale_history} =
                   ConversationStore.replace_history(@key, compacted(),
                     server: store,
                     expected_version: snapshot.version
                   )

          Logger.flush()
        end)

      assert ConversationStore.get_history(@key, server: store) == []
      assert log =~ "dropped from memory"
    end

    # A store that writes durably hands every step to its writer, which runs
    # before it: one that finds no writer running does not start, rather than
    # taking writes it would never make durable.
    test "a store with a repo and no writer running does not start", %{store: _store} do
      repo = start_supervised!({FlakyRepo, test_pid: self(), failures_remaining: 0})
      store = :"conversation_store_no_writer_#{System.unique_integer([:positive])}"
      missing_writer = :"conversation_store_missing_writer_#{System.unique_integer([:positive])}"

      assert {:error, {{:no_history_writer, ^missing_writer}, _child}} =
               start_supervised(
                 {ConversationStore,
                  name: store, max_messages: 5, repo: repo, writer: missing_writer},
                 id: store
               )

      refute_received {:insert_attempt, _role, _content}
    end

    test "retries async durable writes after transient failure", %{store: _store} do
      repo = start_supervised!({FlakyRepo, test_pid: self(), failures_remaining: 1})
      store = :"conversation_store_retry_#{System.unique_integer([:positive])}"

      start_supervised!(%{
        id: store,
        start:
          {ConversationStore, :start_link,
           [
             [
               name: store,
               max_messages: 5,
               repo: repo,
               durable_max_attempts: 2,
               durable_retry_initial_ms: 0
             ]
           ]}
      })

      log =
        capture_log(fn ->
          assert :ok = ConversationStore.add_message(@key, "assistant", "retry me", server: store)
          # The durable write + its retry are async; a generous bound (not the
          # 100ms assert_receive default) keeps the second attempt from racing CI
          # load. assert_receive still returns the instant the message arrives.
          assert_receive {:insert_attempt, "assistant", "retry me"}, 2_000
          assert_receive {:insert_attempt, "assistant", "retry me"}, 2_000
        end)

      assert log =~ "conversation durable write failed; retrying attempt 2/2"
    end

    # A Repo call that timed out still runs when the Repo reaches it, so a step
    # that timed out and retried would write twice. Each durable step waits its
    # turn instead: the test sees the deadline its Repo call carries, from a
    # trace session of its own (no VM-wide trace state), while the Repo holds
    # the answer, and the held write is the only one the Repo is ever sent.
    test "a durable step waits for a busy repo with no deadline, and writes once" do
      repo = start_supervised!({HoldingRepo, test_pid: self()})
      tasks = :"conversation_store_holding_tasks_#{System.unique_integer([:positive])}"
      writer = start_writer(tasks)
      trace_repo_calls_from(tasks)
      store = :"conversation_store_holding_#{System.unique_integer([:positive])}"

      start_supervised!(
        {ConversationStore,
         name: store,
         max_messages: 5,
         repo: repo,
         writer: writer,
         agent_id: "main",
         owner_id: "default"},
        id: store
      )

      :ok = ConversationStore.add_message(@key, "user", "the 07:40 ferry", server: store)
      assert_waits_without_deadline(repo, tasks, :insert_message)

      history = ConversationStore.get_history(@key, server: store)
      :ok = ConversationStore.replace_history(@key, history, server: store)
      assert_waits_without_deadline(repo, tasks, :replace_messages)

      :ok = ConversationStore.clear(@key, server: store)
      assert_waits_without_deadline(repo, tasks, :delete_messages)

      refute_received {:held, _write}
    end
  end

  # STORE-4: the store makes no Repo call in its own callbacks. A Repo that
  # never answers whether storage is on ends the call that waits on it, and
  # the store, and every child after it, stays up and answers the rest.
  describe "a repo that never answers whether storage is on" do
    test "ends the caller's own call, and the store answers the rest meanwhile" do
      repo = :"conversation_store_silent_repo_#{System.unique_integer([:positive])}"
      start_supervised!({SilentRepo, name: repo, test_pid: self()})
      store = :"conversation_store_silent_#{System.unique_integer([:positive])}"

      start_supervised!(
        {ConversationStore, name: store, max_messages: 5, repo: repo, writer: start_writer()},
        id: store
      )

      store_pid = Process.whereis(store)
      in_memory = [%{role: "user", content: "Is the Port Alder pier open in March?"}]
      :ok = ConversationStore.replace_history(@key2, in_memory, server: store)

      {caller, caller_ref} =
        spawn_monitor(fn ->
          ConversationStore.add_message(@key, "user", "Book me a seat.", server: store)
        end)

      assert_receive {:asked, :enabled?}, @durable_write_wait_ms

      :ok =
        ConversationStore.add_message(@key2, "assistant", "It reopens on 1 March.", server: store)

      assert contents(ConversationStore.get_history(@key2, server: store)) == [
               "Is the Port Alder pier open in March?",
               "It reopens on 1 March."
             ]

      # Two bounds of five seconds stand over that request: the caller's own
      # call to the store, and the load's question to the Repo, whose failure
      # the store hands to each caller that waits. Whichever passes first ends
      # the caller, so the test holds that one of them did, not which.
      assert_receive {:DOWN, ^caller_ref, :process, ^caller, ended}, @durable_write_wait_ms
      assert ended_on_a_bound?(ended, store, repo), inspect(ended)

      ConversationDrain.await(store, @key)
      assert Process.whereis(store) == store_pid
      assert :sys.get_state(store).conversations[@key] == nil
    end
  end

  defp ended_on_a_bound?(
         {:timeout, {GenServer, :call, [store, {:add_message, @key, _, _, _}, 5000]}},
         store,
         _repo
       ),
       do: true

  defp ended_on_a_bound?(
         {:conversation_load_failed,
          {:exit, {:timeout, {GenServer, :call, [repo, :enabled?, 5000]}}}},
         _store,
         repo
       ),
       do: true

  defp ended_on_a_bound?(_ended, _store, _repo), do: false

  # A compaction runs in its caller's process (a turn's task, a command's
  # process), which outlives a restart of the store. The version its snapshot
  # carries must be refused by the store that starts next, whatever number it
  # holds: that store cannot tell what changed since.
  describe "a snapshot taken before the store restarted" do
    setup do
      unique = System.unique_integer([:positive])
      db_path = Path.join(System.tmp_dir!(), "fermix-conversation-restart-#{unique}.db")
      repo = :"conversation_restart_repo_#{unique}"

      start_supervised!({Repo, name: repo, enabled: true, database_path: db_path}, id: repo)
      writer = start_writer()

      on_exit(fn ->
        Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
      end)

      %{repo: repo, writer: writer}
    end

    test "is refused after the restart, though the new store reached the same number", ctx do
      store = start_durable_store(ctx)
      :ok = ConversationStore.add_message(@key, "user", "Which pier is the 07:40?", server: store)
      snapshot = ConversationStore.get_history_snapshot(@key, server: store)
      ConversationDrain.await(store, @key)
      :ok = stop_store(store)

      restarted = start_durable_store(ctx)
      :ok = ConversationStore.add_message(@key, "assistant", "Pier two.", server: restarted)

      assert {:error, :stale_history} =
               ConversationStore.replace_history(@key, compacted(),
                 server: restarted,
                 expected_version: snapshot.version
               )

      ConversationDrain.await(restarted, @key)

      assert contents(ConversationStore.get_history(@key, server: restarted)) ==
               ["Which pier is the 07:40?", "Pier two."]

      assert contents(stored_chat(ctx.repo)) == ["Which pier is the 07:40?", "Pier two."]
    end

    test "is refused after the restart when taken of a loaded conversation nothing changed",
         ctx do
      seed_chat(ctx.repo, [
        {"user", "Is the Port Alder pier open in March?", ~U[2026-03-13 18:00:00Z]},
        {"assistant", "It reopens on 1 March.", ~U[2026-03-13 18:00:04Z]}
      ])

      store = start_durable_store(ctx)
      snapshot = ConversationStore.get_history_snapshot(@key, server: store)
      assert length(snapshot.messages) == 2

      :ok = ConversationStore.add_message(@key, "user", "Book me a seat.", server: store)
      ConversationDrain.await(store, @key)
      :ok = stop_store(store)

      restarted = start_durable_store(ctx)

      assert {:error, :stale_history} =
               ConversationStore.replace_history(@key, compacted(),
                 server: restarted,
                 expected_version: snapshot.version
               )

      ConversationDrain.await(restarted, @key)

      assert contents(stored_chat(ctx.repo)) == [
               "Is the Port Alder pier open in March?",
               "It reopens on 1 March.",
               "Book me a seat."
             ]
    end
  end

  defp start_durable_store(ctx) do
    name = :"conversation_restart_store_#{System.unique_integer([:positive])}"

    start_supervised!(
      {ConversationStore,
       name: name,
       max_messages: :infinity,
       repo: ctx.repo,
       writer: ctx.writer,
       agent_id: "main",
       owner_id: "default"},
      id: name
    )

    name
  end

  # The store goes down and its writer, which the test owns, runs on, as the
  # application's does.
  defp stop_store(store), do: stop_supervised!(store)

  defp compacted,
    do: [%{role: "system", content: "Conversation checkpoint summary:\nThe owner asked."}]

  defp seed_chat(repo, rows) do
    Enum.each(rows, fn {role, content, created_at} ->
      {:ok, _row} =
        Repo.insert_message(
          Map.merge(chat_selector(@key), %{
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

  defp stored_chat(repo) do
    {:ok, rows} = Repo.get_messages(chat_selector(@key), server: repo, limit: 10)
    rows
  end

  defp contents(messages), do: Enum.map(messages, & &1.content)

  # A checkpoint of `key` as a compaction makes it: its row and its revision.
  defp checkpoint_of({channel, chat_id, thread_scope}) do
    {:ok, revision} =
      Registry.revision_attrs(
        "main",
        "checkpoint",
        Scope.conversation_scope_id(channel, chat_id, thread_scope),
        "The owner takes the 07:40 ferry.",
        mutation_source: :compaction
      )

    %{
      message: %{
        agent_id: "main",
        owner_id: "default",
        channel: channel,
        chat_id: chat_id,
        thread_scope: thread_scope,
        sender: "compactor",
        role: "system",
        kind: "checkpoint_summary",
        content: "The owner takes the 07:40 ferry.",
        metadata: %{source: "agent_loop_compaction"}
      },
      revision: revision
    }
  end

  # A store over `repo` that tries each durable write once.
  defp start_refused_store(repo) do
    store = :"conversation_store_refused_#{System.unique_integer([:positive])}"

    start_supervised!(
      {ConversationStore,
       name: store,
       max_messages: 5,
       repo: repo,
       writer: start_writer(),
       durable_max_attempts: 1,
       durable_retry_initial_ms: 0},
      id: store
    )

    store
  end

  # A writer the test owns, under `tasks` for its task supervisor's name.
  defp start_writer(tasks \\ nil) do
    unique = System.unique_integer([:positive])
    name = :"conversation_store_writer_#{unique}"
    tasks = tasks || :"conversation_store_writer_tasks_#{unique}"
    start_supervised!({HistoryWriter, name: name, task_supervisor: tasks})
    name
  end

  # Every process the durable steps' supervisor starts reports its
  # `GenServer.call/3`s and its end to the test, through a session only this
  # test uses.
  defp trace_repo_calls_from(tasks) do
    session = :trace.session_create(:conversation_store_repo_calls, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)
    1 = :trace.function(session, {GenServer, :call, 3}, true, [:local])
    1 = :trace.process(session, Process.whereis(tasks), true, [:call, :procs, :set_on_spawn])
  end

  defp assert_waits_without_deadline(repo, tasks, write) do
    assert_receive {:held, ^write}, @durable_write_wait_ms

    # The step's call, not the load's read before it, which keeps its bound.
    assert_receive {:trace, step, :call, {GenServer, :call, [^repo, request, timeout]}}
                   when elem(request, 0) == write,
                   @durable_write_wait_ms

    assert timeout == :infinity
    assert step in Task.Supervisor.children(tasks)

    # The Repo still holds the write, so nothing has answered the step. The
    # step's end is read from the trace, which reports it with its reason
    # whenever it comes: a monitor placed here answers `:noproc` for a step
    # that has already ended, which says neither when nor why.
    assert {held, _from} = :sys.get_state(repo).held
    assert elem(held, 0) == write
    send(repo, :release)
    assert_receive {:trace, ^step, :exit, :normal}, @durable_write_wait_ms
  end
end
