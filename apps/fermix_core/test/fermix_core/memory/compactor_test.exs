defmodule FermixCore.Memory.CompactorTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Exqlite.Sqlite3
  alias FermixCore.Memory.Compactor
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.HistoryWriter
  alias FermixCore.Memory.Repo
  alias FermixCore.Resource.Registry
  alias FermixTestSupport.ConversationDrain

  require Logger

  # The conversation `context/1` names, and what `RecordingAdapter` answers.
  @recorded_key {"telegram", "chat-1", :root}
  @recorded_summary "direct adapter summary"
  @recorded_route_key %{
    provider: :mock,
    model: "mock-model",
    auth_mode: :api_key,
    base_url: "mock://"
  }
  # A compaction's budget under the size of `backlog(1_005)`'s turns.
  @backlog_budget 24_000
  # A budget at which one summary call takes two of `notes/1`'s turns, each
  # too large for the half of it a compaction keeps.
  @pass_budget 2_000
  # See `latch_history/0`.
  @latch_budget 1_800
  # A budget at which one summary call takes both older turns of
  # `long_turns/0`, the longer of which the compaction cannot keep.
  @long_turns_budget 4_000

  defmodule RecordingAdapter do
    @behaviour FermixCore.Providers.Adapter

    @impl true
    def chat(messages, capabilities, opts) do
      send(
        Keyword.fetch!(opts, :test_pid),
        {:recording_adapter_chat, messages, capabilities, opts}
      )

      {:ok,
       %{
         content: Keyword.get(opts, :summary, "direct adapter summary"),
         tool_calls: [],
         provider_state: %{},
         usage: %{prompt_tokens: 1, completion_tokens: 1, total_tokens: 2},
         model: Keyword.fetch!(opts, :model)
       }}
    end

    @impl true
    def continue(_provider_state, _tool_results, _opts), do: {:error, :not_used}

    @impl true
    def to_provider_tools(capabilities), do: capabilities

    @impl true
    def parse_tool_calls(_response), do: []

    @impl true
    def parse_response(response), do: response

    @impl true
    def supports_streaming?, do: false
  end

  setup do
    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-compactor-#{unique}.db")
    repo_name = :"compactor_repo_#{unique}"

    start_supervised!({Repo, name: repo_name, enabled: true, database_path: db_path})

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    %{repo: repo_name, db_path: db_path}
  end

  test "estimate_tokens is a byte-length heuristic (~4 bytes/token), no NIF" do
    # There is no tokenizer NIF (FermixNif exports only hello/0); the estimate is
    # div(byte_size + 3, 4) for both the binary and the message-list clauses.
    assert Compactor.estimate_tokens("") == 0
    assert Compactor.estimate_tokens("abcd") == 1
    assert Compactor.estimate_tokens("abcde") == 2
    assert Compactor.estimate_tokens(String.duplicate("x", 400)) == 100

    # List clause joins "role: content" with "\n" before the same heuristic.
    expected = div(byte_size("user: hi") + 3, 4)
    assert Compactor.estimate_tokens([%{role: "user", content: "hi"}]) == expected
  end

  test "passes under-budget messages through unchanged" do
    messages = [
      %{role: "system", content: "keep this system prompt"},
      %{role: "user", content: "short"}
    ]

    assert {:ok, result} =
             Compactor.compact(messages,
               enabled: true,
               token_budget: 10_000
             )

    assert result.messages == messages
    assert result.cache == nil
  end

  test "compaction summarizes through the real Anthropic adapter with no tools" do
    # §2.1 invariant test 2: memory/compaction paths call the selected
    # adapter with `capabilities: []` — the Anthropic adapter must omit
    # the tools field rather than send an empty list.
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      refute Map.has_key?(decoded, "tools")
      assert decoded["max_tokens"] == 16_384

      Req.Test.json(conn, %{
        "model" => "claude-sonnet-4-6",
        "stop_reason" => "end_turn",
        "content" => [%{"type" => "text", "text" => "anthropic summary"}],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 3}
      })
    end)

    route_key = %{
      provider: :anthropic,
      model: "claude-sonnet-4-6",
      auth_mode: :api_key,
      base_url: "https://api.anthropic.com/v1"
    }

    adapter_opts = [
      api_key: "sk-ant-test",
      model: "claude-sonnet-4-6",
      base_url: "https://api.anthropic.com/v1",
      req_options: [plug: {Req.Test, __MODULE__}]
    ]

    messages = [
      %{role: "system", content: "base prompt"},
      %{role: "user", content: String.duplicate("old user ", 80)},
      %{role: "assistant", content: String.duplicate("old assistant ", 80)},
      %{role: "user", content: "latest question"}
    ]

    assert {:ok, result} =
             Compactor.compact(messages,
               enabled: true,
               token_budget: 80,
               route: {route_key, adapter_opts},
               context: context()
             )

    assert result.cache.summary == "anthropic summary"
  end

  test "summarizes older history while preserving leading system messages" do
    stub_summaries(["summary 1"])

    messages = [
      %{role: "system", content: "base prompt must stay verbatim"},
      %{role: "user", content: long_turn("user")},
      %{role: "assistant", content: long_turn("assistant")},
      %{role: "user", content: "latest question"}
    ]

    assert {:ok, result} =
             Compactor.compact(messages,
               enabled: true,
               token_budget: @long_turns_budget,
               route: route(),
               context: context()
             )

    assert [%{role: "system", content: "base prompt must stay verbatim"} | rest] =
             result.messages

    assert Enum.any?(rest, &(&1.role == "system" and &1.content =~ "summary 1"))
    assert List.last(result.messages).content == "latest question"
    assert result.cache.summary == "summary 1"

    # The checkpoint comes back as data for the replace to commit.
    assert %{message: checkpoint, revision: revision} = result.checkpoint
    assert checkpoint.kind == "checkpoint_summary"
    assert checkpoint.content == "summary 1"

    assert revision.scope_id == "telegram:chat-1:root"
    assert revision.content == "summary 1"
    assert revision.mutation_source == "compaction"

    assert revision.provenance == %{
             "trigger" => "compaction",
             "messages_summarized" => 2,
             "token_budget" => @long_turns_budget,
             "description" => "Compacted 2 messages into checkpoint summary"
           }
  end

  # History reloads from SQLite in created_at order, and the turns a compaction
  # keeps carry their original times. An unstamped checkpoint was persisted as
  # "now" and reloaded after them, so the Anthropic adapter refused the
  # transcript (a system message that no longer led it) on every later turn.
  test "the checkpoint keeps its place when the compacted history reloads from sqlite",
       %{repo: repo} do
    stub_summaries(["summary 1"])
    key = {"telegram", "chat-reload", :root}
    store = start_store(repo, max_messages: 5)

    history = [
      %{
        role: "user",
        content: long_turn("user"),
        timestamp: ~U[2026-03-02 09:14:05.000000Z]
      },
      %{
        role: "assistant",
        content: long_turn("assistant"),
        timestamp: ~U[2026-03-02 09:15:41.000000Z]
      },
      %{role: "user", content: "latest question", timestamp: ~U[2026-03-04 18:02:17.000000Z]}
    ]

    assert {:ok, %{compacted?: true, messages: [checkpoint, latest]}} =
             Compactor.compact(history,
               enabled: true,
               token_budget: @long_turns_budget,
               route: route(),
               context: context(chat_id: "chat-reload")
             )

    assert checkpoint.timestamp == ~U[2026-03-02 09:15:41.000000Z]

    assert :ok = ConversationStore.replace_history(key, [checkpoint, latest], server: store)
    ConversationDrain.await(store, key)

    assert {:ok, rows} = Repo.get_messages(chat_selector(key), server: repo, limit: 10)
    assert Enum.map(rows, & &1.content) == [checkpoint.content, "latest question"]
  end

  # The compaction path end to end: the first compaction's summary is the
  # prior of the next one, after the first was committed the way TurnRunner and
  # `/compact` commit it, through the store's replace.
  test "a committed compaction's summary is the prior of the next compaction", %{repo: repo} do
    store = start_store(repo, max_messages: :infinity)

    history = [
      %{
        role: "user",
        content: String.duplicate("which ferry leaves Port Alder ", 30),
        timestamp: ~U[2026-03-02 09:14:05.000000Z]
      },
      %{
        role: "assistant",
        content: String.duplicate("the 07:40 from pier two ", 30),
        timestamp: ~U[2026-03-02 09:15:41.000000Z]
      },
      %{role: "user", content: "and on Sunday?", timestamp: ~U[2026-03-04 18:02:17.000000Z]}
    ]

    assert {:ok, %{compacted?: true, messages: compacted, checkpoint: checkpoint}} =
             compact_recorded(history)

    assert_received {:recording_adapter_chat, [_system, %{content: first_prompt}], [], _opts}
    refute first_prompt =~ "Prior checkpoint summary:"

    assert :ok =
             ConversationStore.replace_history(@recorded_key, compacted,
               server: store,
               checkpoint: checkpoint
             )

    ConversationDrain.await(store, @recorded_key)

    :ok =
      ConversationStore.add_message(
        @recorded_key,
        "assistant",
        String.duplicate("the Sunday boat runs late ", 30),
        server: store
      )

    :ok =
      ConversationStore.add_message(@recorded_key, "user", "book the earlier one", server: store)

    snapshot = ConversationStore.get_history_snapshot(@recorded_key, server: store)
    assert {:ok, %{compacted?: true}} = compact_snapshot(snapshot, @recorded_key)
    assert recorded_prompt() =~ "Prior checkpoint summary:\n#{@recorded_summary}"
  end

  # `/new` is not ordered behind a running turn, so a clear can land while a
  # compaction of the history from before it is summarizing. That compaction's
  # replace is stale, and its checkpoint must go nowhere: the new session's
  # first compaction would read it as its prior summary.
  test "a compaction that read the history before a clear leaves no checkpoint behind",
       %{repo: repo} do
    store = start_store(repo, max_messages: :infinity)
    add_history(store, @recorded_key)
    ConversationDrain.await(store, @recorded_key)

    snapshot = ConversationStore.get_history_snapshot(@recorded_key, server: store)
    :ok = ConversationStore.clear(@recorded_key, server: store)
    ConversationDrain.await(store, @recorded_key)

    assert {:ok, %{compacted?: true, messages: compacted} = result} =
             compact_recorded(snapshot.messages)

    assert checkpoint_contents(repo, @recorded_key) == []

    assert {:error, :stale_history} =
             ConversationStore.replace_history(@recorded_key, compacted,
               server: store,
               expected_version: snapshot.version,
               checkpoint: result.checkpoint
             )

    ConversationDrain.await(store, @recorded_key)
    assert checkpoint_contents(repo, @recorded_key) == []
  end

  # The checkpoint and the history it summarizes commit in one transaction: a
  # replace that lands leaves both, and one the database refuses leaves both
  # as they were.
  test "the replace that commits a compaction writes its checkpoint with it, or nothing",
       %{repo: repo, db_path: db_path} do
    landed = {"telegram", "chat-1", :root}
    refused = {"telegram", "chat-refused", :root}
    refuse_checkpoints_of(db_path, refused)
    store = start_store(repo, max_messages: :infinity, durable_retry_initial_ms: 0)
    Enum.each([landed, refused], &add_history(store, &1))
    Enum.each([landed, refused], &ConversationDrain.await(store, &1))
    stored = contents(ConversationStore.get_history(refused, server: store))

    compacted = commit_compaction(store, landed)
    ConversationDrain.await(store, landed)

    log =
      capture_log(fn ->
        commit_compaction(store, refused)
        ConversationDrain.await(store, refused)
        Logger.flush()
      end)

    assert contents(chat_rows(repo, landed)) == contents(compacted)
    assert checkpoint_contents(repo, landed) == [@recorded_summary]

    assert log =~ "conversation durable replace failed after 3 attempts"
    assert contents(chat_rows(repo, refused)) == stored
    assert checkpoint_contents(repo, refused) == []
  end

  # The summary takes the stamp of the last turn it summarizes, so it reloads
  # ahead of the turns kept only when every kept turn is newer than every
  # summarized one. A short turn kept from before a long summarized one would
  # reload ahead of the summary: a system message that no longer leads.
  test "the turns a compaction keeps are the newest, after every turn it summarizes" do
    history = latch_history()

    assert {:ok, %{compacted?: true, messages: [summary | kept]}} =
             Compactor.compact(history,
               enabled: true,
               token_budget: @latch_budget,
               adapter: RecordingAdapter,
               route: {@recorded_route_key, [model: "mock-model", test_pid: self()]},
               persist_checkpoints: false
             )

    assert kept == Enum.take(history, -2)
    assert summary.timestamp == Enum.at(history, 1).timestamp
  end

  # One summary call's prompt, its instructions, the prior and the messages
  # it summarizes, is held to one and a half times the compaction's budget.
  # A history whose older part fits compacts in that one call, as it always
  # has: every older turn in the prompt, the newest kept after the summary.
  test "a history whose older part one summary call can take compacts in that one call" do
    [first, second, latest] = history = notes(2)

    assert {:ok, result} = compact_notes(history)

    assert_received {:recording_adapter_chat, [system, %{role: "user", content: prompt}], [],
                     _opts}

    assert system.content =~ "You are a context summarization assistant."

    assert prompt ==
             "Summary token budget: #{div(@pass_budget, 4)}\n\nOlder messages:\n\n" <>
               rendered(first) <> "\n\n" <> rendered(second)

    assert [summary, ^latest] = result.messages
    assert summary.role == "system"
    assert summary.content =~ ~r/\AConversation checkpoint summary:\n.*\n#{@recorded_summary}\z/s
    assert summary.timestamp == second.timestamp
    assert result.compacted?
    assert result.cache == %{summary: @recorded_summary, tainted?: false}
    assert result.checkpoint.message.content == @recorded_summary
    assert result.checkpoint.revision.provenance["messages_summarized"] == 2
    assert result.more? == false
  end

  # A backlog one call cannot take: the compaction summarizes the oldest part
  # that fits and keeps everything newer than it, though what it keeps is
  # still over its budget, and says that more remains, for a next pass.
  test "a compaction whose older part one call cannot take summarizes the oldest that fit" do
    [first, second | newer] = history = notes(5)

    assert {:ok, result} = compact_notes(history)

    prompt = recorded_prompt()
    assert prompt =~ rendered(first)
    assert prompt =~ rendered(second)
    refute Enum.any?(newer, &(prompt =~ &1.content))

    assert [summary | ^newer] = result.messages
    assert summary.timestamp == second.timestamp
    assert result.checkpoint.revision.provenance["messages_summarized"] == 2
    assert result.more? == true
    assert Compactor.estimate_tokens(result.messages) > @pass_budget
  end

  # More remains while a compaction left turns its call could not take,
  # whatever the size of what it keeps: the summary is what a compacted
  # conversation carries of its past, so those turns are a next pass's to
  # summarize. A new request leaves a history within its budget as it is; a
  # forced one, as a pass that continues a request is, summarizes them.
  test "a compaction whose call left turns says more remains, and a forced one summarizes them" do
    [_first, second, third, latest] = history = notes(3)

    assert {:ok, result} = compact_notes(history)

    prompt = recorded_prompt()
    assert prompt =~ rendered(second)
    refute prompt =~ third.content
    assert [_summary, ^third, ^latest] = result.messages
    assert Compactor.estimate_tokens(result.messages) <= @pass_budget
    assert result.more? == true

    assert {:ok, %{compacted?: false}} = compact_notes(result.messages)
    refute_received {:recording_adapter_chat, _messages, _capabilities, _opts}

    prior = %{summary: @recorded_summary, tainted?: false}

    assert {:ok, %{compacted?: true, more?: false, messages: [_summary, ^latest]}} =
             compact_notes(result.messages, [summary: "the second summary"],
               force: true,
               prior: prior
             )

    continued = recorded_prompt()
    assert continued =~ "Prior checkpoint summary:\n#{@recorded_summary}"
    assert continued =~ rendered(third)
  end

  test "a force that is not true or false is refused" do
    assert_raise ArgumentError, ~r/force must be true or false/, fn ->
      compact_notes(notes(3), [], force: :yes)
    end
  end

  # The tail a compaction keeps word for word is `keep_tokens/0` on every
  # model: a budget whose half is larger keeps no more. Each exchange below is
  # a little over 2,000 tokens, so three fit and the fourth does not.
  test "a compaction keeps the newest exchanges within keep_tokens, whatever its budget" do
    history = exchanges(25, 4_000)

    assert {:ok, %{messages: [summary | kept]} = result} =
             Compactor.compact(history,
               enabled: true,
               token_budget: 40_000,
               adapter: RecordingAdapter,
               route: {@recorded_route_key, [model: "mock-model", test_pid: self()]},
               context: context()
             )

    assert kept == Enum.take(history, -6)
    assert hd(kept).role == "user"
    assert Compactor.estimate_tokens(kept) <= Compactor.keep_tokens()
    assert Compactor.estimate_tokens(Enum.take(history, -8)) > Compactor.keep_tokens()
    assert summary.content =~ @recorded_summary
    assert result.checkpoint.revision.provenance["messages_summarized"] == 44
    assert result.more? == false
  end

  # An exchange is kept whole or summarized whole. Here the newest reply fits
  # the tail and the message it answers does not fit with it: the reply is
  # summarized with its question, never kept as an answer to nothing.
  test "a reply is never kept without the message it answers" do
    at = ~U[2026-03-02 09:00:00Z]

    history = [
      %{role: "user", content: sized("An older question.", 3_200), timestamp: at},
      %{role: "assistant", content: sized("An older reply.", 1_200), timestamp: minutes(at, 1)},
      %{role: "user", content: sized("Which ferry is it?", 2_800), timestamp: minutes(at, 2)},
      %{role: "assistant", content: sized("The 07:40 one.", 2_000), timestamp: minutes(at, 3)},
      %{role: "user", content: "And the pier?", timestamp: minutes(at, 4)}
    ]

    [_older_question, _older_reply, question, reply, latest] = history

    assert {:ok, %{messages: [_summary, ^latest], more?: false}} = compact_notes(history)

    prompt = recorded_prompt()
    assert prompt =~ rendered(question)
    assert prompt =~ rendered(reply)
  end

  # The newest exchange holds the message being answered, so it is kept whole
  # though it is larger than the tail, and nothing older is kept beside it.
  test "the newest exchange is kept whole though it is larger than the tail" do
    older = exchanges(18, 4_000)
    at = ~U[2026-03-03 09:00:00Z]

    newest = [
      %{role: "user", content: sized("A long pasted report.", 40_000), timestamp: at},
      %{role: "assistant", content: sized("Read.", 4_000), timestamp: minutes(at, 1)}
    ]

    assert Compactor.estimate_tokens(newest) > Compactor.keep_tokens()

    assert {:ok, %{messages: [_summary | kept], more?: false}} =
             Compactor.compact(older ++ newest,
               enabled: true,
               token_budget: 40_000,
               adapter: RecordingAdapter,
               route: {@recorded_route_key, [model: "mock-model", test_pid: self()]},
               context: context()
             )

    assert kept == newest
  end

  # One summary call takes whole exchanges: the short question below would fit
  # the call after the two notes, and its reply would not, so both are left
  # for the next pass and the summary does not end on an unanswered question.
  test "a summary call does not end between a message and its reply" do
    [first, second, latest] = notes(2)

    question = %{
      role: "user",
      content: sized("Is the ferry running?", 800),
      timestamp: ~U[2026-03-02 10:00:00Z]
    }

    reply = %{
      role: "assistant",
      content: note_content(4),
      timestamp: ~U[2026-03-02 10:01:00Z]
    }

    assert {:ok, result} = compact_notes([first, second, question, reply, latest])

    prompt = recorded_prompt()
    assert prompt =~ rendered(second)
    refute prompt =~ question.content
    assert [_summary, ^question, ^reply, ^latest] = result.messages
    assert result.more? == true
  end

  # What a compaction does not summarize it keeps: a summary longer than it
  # was asked for leaves the history over its budget, and no kept turn is
  # dropped for it, since no summary covers one.
  test "a compaction keeps every turn it does not summarize, however long its summary" do
    older = %{role: "user", content: note_content(1), timestamp: ~U[2026-03-02 09:00:00Z]}

    recent =
      for n <- 2..4 do
        %{
          role: "assistant",
          content: "Pier note #{n}: " <> String.duplicate("calm. ", 196),
          timestamp: DateTime.add(~U[2026-03-02 09:00:00Z], n * 60, :second)
        }
      end

    long_summary = String.trim(String.duplicate("The owner sails from Port Alder. ", 180))

    assert {:ok, %{messages: [summary | kept], more?: false}} =
             compact_notes([older | recent], summary: long_summary)

    assert summary.content =~ long_summary
    assert kept == recent
  end

  test "after a compaction and a restart, the summary leads the history the store reloads",
       %{repo: repo} do
    store = start_store(repo, max_messages: :infinity)

    Enum.each(latch_history(), fn message ->
      :ok =
        ConversationStore.add_message(@recorded_key, message.role, message.content, server: store)
    end)

    ConversationDrain.await(store, @recorded_key)
    snapshot = ConversationStore.get_history_snapshot(@recorded_key, server: store)

    assert {:ok, %{compacted?: true, messages: compacted, checkpoint: checkpoint}} =
             Compactor.compact(snapshot.messages,
               enabled: true,
               token_budget: @latch_budget,
               adapter: RecordingAdapter,
               route: {@recorded_route_key, [model: "mock-model", test_pid: self()]},
               context: context()
             )

    assert :ok =
             ConversationStore.replace_history(@recorded_key, compacted,
               server: store,
               expected_version: snapshot.version,
               checkpoint: checkpoint
             )

    ConversationDrain.await(store, @recorded_key)
    restarted = start_store(repo, max_messages: :infinity)

    assert [%{role: "system"} | kept] =
             ConversationStore.get_history(@recorded_key, server: restarted)

    assert contents(kept) == contents(Enum.take(latch_history(), -2))
  end

  # A replace that fails all its attempts leaves the rows as they were, so its
  # summary is in no stored row. The store forgets the conversation and the
  # checkpoint it accepted, and reloads the turns that summary covered from
  # the rows: the next compaction reads them again, with no prior, and
  # nothing the lost summary covered is lost with it.
  test "a compaction after a replace that never landed summarizes its turns again",
       %{repo: repo, db_path: db_path} do
    store = start_store(repo, max_messages: :infinity, durable_retry_initial_ms: 0)
    add_history(store, @recorded_key)
    ConversationDrain.await(store, @recorded_key)
    stored = contents(chat_rows(repo, @recorded_key))
    refuse_checkpoints_of(db_path, @recorded_key)

    log =
      capture_log(fn ->
        commit_compaction(store, @recorded_key)
        ConversationDrain.await(store, @recorded_key)
        add_history(store, @recorded_key)
        ConversationDrain.await(store, @recorded_key)
        Logger.flush()
      end)

    snapshot = ConversationStore.get_history_snapshot(@recorded_key, server: store)

    assert log =~ "conversation durable replace failed after 3 attempts"
    assert checkpoint_contents(repo, @recorded_key) == []
    assert contents(snapshot.messages) == stored ++ stored
    assert snapshot.checkpoint == nil

    # One call takes both rounds' older turns at this budget.
    assert {:ok, %{compacted?: true}} = compact_snapshot(snapshot, @recorded_key, 900)
    refute recorded_prompt() =~ "Prior checkpoint summary:"
    second = recorded_prompt()
    refute second =~ "Prior checkpoint summary:"
    assert length(Regex.scan(~r/ user\] older turn /, second)) == 2
  end

  test "a clear between two compactions leaves the second without a prior", %{repo: repo} do
    store = start_store(repo, max_messages: :infinity)
    add_history(store, @recorded_key)
    commit_compaction(store, @recorded_key)
    :ok = ConversationStore.clear(@recorded_key, server: store)
    add_history(store, @recorded_key)
    commit_compaction(store, @recorded_key)
    ConversationDrain.await(store, @recorded_key)

    refute recorded_prompt() =~ "Prior checkpoint summary:"
    refute recorded_prompt() =~ "Prior checkpoint summary:"
  end

  test "after a restart, the next compaction's prior is the stored checkpoint", %{repo: repo} do
    store = start_store(repo, max_messages: :infinity)
    add_history(store, @recorded_key)
    commit_compaction(store, @recorded_key)
    ConversationDrain.await(store, @recorded_key)

    restarted = start_store(repo, max_messages: :infinity)
    add_history(restarted, @recorded_key)
    commit_compaction(restarted, @recorded_key)

    refute recorded_prompt() =~ "Prior checkpoint summary:"
    assert recorded_prompt() =~ "Prior checkpoint summary:\n#{@recorded_summary}"
  end

  test "a checkpoint setting that is not true or false fails before the summary is paid for" do
    assert_raise ArgumentError, ~r/checkpoint persistence/, fn ->
      Compactor.compact(latch_history(),
        enabled: true,
        token_budget: 60,
        adapter: RecordingAdapter,
        route: {@recorded_route_key, [model: "mock-model", test_pid: self()]},
        persist_checkpoints: "yes"
      )
    end

    refute_received {:recording_adapter_chat, _messages, _capabilities, _opts}
  end

  # A store's cold load reads the conversation's newest checkpoint row for a
  # history that begins with a summary, and its snapshot hands it over as the
  # prior.
  test "with several checkpoints stored, a snapshot's prior is the newest one", %{repo: repo} do
    store_checkpoint(repo, "The owner sails on Friday.", ~U[2026-03-10 08:00:00.000000Z])
    store_checkpoint(repo, "The owner now sails on Saturday.", ~U[2026-03-12 08:00:00.000000Z])
    summary = summary_message("The owner now sails on Saturday.", ~U[2026-03-02 08:59:00.000000Z])
    seed_chat(repo, @recorded_key, [summary | latch_history()])
    store = start_store(repo, max_messages: :infinity)

    snapshot = ConversationStore.get_history_snapshot(@recorded_key, server: store)
    assert {:ok, %{compacted?: true}} = compact_snapshot(snapshot, @recorded_key)

    prompt = recorded_prompt()
    assert prompt =~ "Prior checkpoint summary:\nThe owner now sails on Saturday."
    refute prompt =~ "Friday"
  end

  # A compaction stamps its summary with the last turn it covered, so the
  # summary is the oldest row of what it kept. Once the conversation has more
  # chat rows than the store keeps in memory, the summary is out of what it
  # keeps; the load still read it, so the checkpoint row is still the
  # conversation's latest, and the next compaction is made on it.
  test "a conversation grown past the store's message bound since its compaction keeps its prior",
       %{repo: repo} do
    store = start_store(repo, max_messages: :infinity)
    add_history(store, @recorded_key)
    commit_compaction(store, @recorded_key)
    refute recorded_prompt() =~ "Prior checkpoint summary:"
    later = latch_history()

    Enum.each(later, fn turn ->
      :ok = ConversationStore.add_message(@recorded_key, turn.role, turn.content, server: store)
    end)

    ConversationDrain.await(store, @recorded_key)

    restarted = start_store(repo, max_messages: length(later))
    snapshot = ConversationStore.get_history_snapshot(@recorded_key, server: restarted)

    assert contents(snapshot.messages) == contents(later)
    assert snapshot.checkpoint == %{summary: @recorded_summary, tainted?: false}
    assert {:ok, %{compacted?: true}} = compact_snapshot(snapshot, @recorded_key)
    assert recorded_prompt() =~ "Prior checkpoint summary:\n#{@recorded_summary}"
  end

  # STORE-8: after a restart a conversation's load reads every chat row it
  # holds. A load that read the newest thousand alone handed a compaction a
  # history without the rows before them, and the replace that committed the
  # compaction deleted those rows, which no summary covered.
  test "after a restart, a compaction of over a thousand turns since the last one loses none",
       %{repo: repo} do
    store_checkpoint(repo, "The owner sails on Saturday.", ~U[2026-03-01 08:00:00.000000Z])
    turns = backlog(1_005)
    prior = summary_message("The owner sails on Saturday.", ~U[2026-03-01 08:00:00.000000Z])
    seed_all(repo, @recorded_key, [prior | turns])
    store = start_store(repo, max_messages: :infinity)

    snapshot = ConversationStore.get_history_snapshot(@recorded_key, server: store)

    assert {:ok, %{compacted?: true, messages: compacted, checkpoint: checkpoint}} =
             Compactor.compact(snapshot.messages,
               enabled: true,
               token_budget: @backlog_budget,
               adapter: RecordingAdapter,
               route: {@recorded_route_key, [model: "mock-model", test_pid: self()]},
               prior: snapshot.checkpoint,
               context: context()
             )

    prompt = recorded_prompt()

    assert :ok =
             ConversationStore.replace_history(@recorded_key, compacted,
               server: store,
               expected_version: snapshot.version,
               checkpoint: checkpoint
             )

    ConversationDrain.await(store, @recorded_key)
    stored = contents(all_chat_rows(repo, @recorded_key))

    assert prompt =~ "Prior checkpoint summary:\nThe owner sails on Saturday."
    assert prompt =~ hd(turns).content
    assert Enum.reject(turns, &(prompt =~ &1.content or &1.content in stored)) == []
  end

  # A history a load read whole, with no summary in it, is not a compacted
  # one: a checkpoint row stored beside it belongs to a compaction whose
  # replace never committed, and is no prior.
  test "a whole history with no summary has no prior, whatever checkpoint row is stored",
       %{repo: repo} do
    store_checkpoint(repo, "The owner sails on Saturday.", ~U[2026-03-02 08:59:00.000000Z])
    seed_chat(repo, @recorded_key, latch_history())
    store = start_store(repo, max_messages: :infinity)

    snapshot = ConversationStore.get_history_snapshot(@recorded_key, server: store)

    assert contents(snapshot.messages) == contents(latch_history())
    assert snapshot.checkpoint == nil
  end

  test "a checkpoint row with no chat rows beside it is no prior, in a store or the next",
       %{repo: repo} do
    store_checkpoint(repo, "The owner sails on Saturday.", ~U[2026-03-02 08:59:00.000000Z])
    store = start_store(repo, max_messages: :infinity)

    assert %{messages: [], checkpoint: nil} =
             ConversationStore.get_history_snapshot(@recorded_key, server: store)

    :ok = ConversationStore.add_message(@recorded_key, "user", "And the ferry?", server: store)
    assert ConversationStore.get_history_snapshot(@recorded_key, server: store).checkpoint == nil
    ConversationDrain.await(store, @recorded_key)

    restarted = start_store(repo, max_messages: :infinity)
    snapshot = ConversationStore.get_history_snapshot(@recorded_key, server: restarted)

    assert contents(snapshot.messages) == ["And the ferry?"]
    assert snapshot.checkpoint == nil
  end

  test "summarizer is role-fenced and asks for tool attribution (M10 P2)" do
    stub_summaries(["summary 1"])

    messages = [
      %{role: "user", content: String.duplicate("old user ", 80)},
      %{role: "assistant", content: String.duplicate("old assistant ", 80)},
      %{role: "user", content: "latest question"}
    ]

    assert {:ok, _result} =
             Compactor.compact(messages,
               enabled: true,
               token_budget: 80,
               route: route(),
               context: context()
             )

    assert_received {:summary_request, body}
    system_content = body |> Jason.decode!() |> request_system_text()

    # Role fence: the summarizer must never continue the conversation.
    assert system_content =~ "Do not continue the conversation"
    assert system_content =~ "output only the summary"
    # Provenance: facts from tool results carry inline attribution.
    assert system_content =~ "[tool: <name>]"
  end

  test "checkpoint message carries the reference-only provenance note (M10 P2)" do
    stub_summaries(["summary 1"])

    messages = [
      %{role: "user", content: String.duplicate("old user ", 80)},
      %{role: "assistant", content: String.duplicate("old assistant ", 80)},
      %{role: "user", content: "latest question"}
    ]

    assert {:ok, result} =
             Compactor.compact(messages,
               enabled: true,
               token_budget: 80,
               route: route(),
               context: context()
             )

    checkpoint =
      Enum.find(result.messages, fn message ->
        message.role == "system" and
          String.starts_with?(message.content, "Conversation checkpoint summary:")
      end)

    assert checkpoint
    assert checkpoint.content =~ "Reference only"
    assert checkpoint.content =~ "latest user message wins"
    assert checkpoint.content =~ "summary 1"

    # The checkpoint row stores the RAW summary — the provenance note never
    # leaks into the prior fed to the next compaction.
    assert result.checkpoint.message.content == "summary 1"
  end

  defp request_system_text(%{"messages" => messages}) do
    messages
    |> Enum.filter(&(&1["role"] in ["system", "developer"]))
    |> Enum.map_join("\n", fn message ->
      case message["content"] do
        content when is_binary(content) -> content
        parts when is_list(parts) -> Enum.map_join(parts, "\n", &(&1["text"] || ""))
      end
    end)
  end

  defp request_system_text(%{"instructions" => instructions}) when is_binary(instructions),
    do: instructions

  test "a history-tainted older turn taints the checkpoint summary and the checkpoint row" do
    # MILESTONE_32 §13.6: the summary distilled from a tainted turn is itself
    # activity-derived — it must carry the marker so replay masks it on an
    # ungranted-remote chain, and the checkpoint row must record it so the
    # NEXT compaction's prior-block inclusion can be gated too.
    stub_summaries(["tainted summary"])

    messages = [
      %{role: "system", content: "base prompt"},
      %{
        role: "assistant",
        content: String.duplicate("you were editing the Q3 report ", 40),
        history_tainted: true
      },
      %{
        role: "assistant",
        content: String.duplicate("older response ", 40),
        history_tainted: true
      },
      %{role: "user", content: "new turn"}
    ]

    assert {:ok, result} =
             Compactor.compact(messages,
               enabled: true,
               token_budget: 80,
               route: route(),
               context: context()
             )

    summary_message =
      Enum.find(result.messages, &(&1.role == "system" and &1.content =~ "tainted summary"))

    assert summary_message.history_tainted == true
    assert result.cache.tainted? == true
    assert result.checkpoint.message.metadata.history_tainted == true
  end

  test "an untainted compaction leaves the summary and checkpoint row unmarked" do
    stub_summaries(["clean summary"])

    assert {:ok, result} =
             Compactor.compact(compactable_messages(),
               enabled: true,
               token_budget: 60,
               route: route(),
               context: context()
             )

    summary_message =
      Enum.find(result.messages, &(&1.role == "system" and &1.content =~ "clean summary"))

    refute Map.has_key?(summary_message, :history_tainted)
    assert result.cache.tainted? == false
    refute Map.has_key?(result.checkpoint.message.metadata, :history_tainted)
  end

  # A checkpoint's revision commits with the replace that commits the
  # checkpoint, so these commit through the store the way the callers do.
  test "does not create duplicate checkpoint revisions for unchanged summaries", %{repo: repo} do
    stub_summaries(["stable checkpoint", "stable checkpoint"])
    store = start_store(repo, max_messages: :infinity)

    messages = compactable_messages()

    assert {:ok, %{compacted?: true} = first} =
             Compactor.compact(messages,
               enabled: true,
               token_budget: 60,
               route: route(),
               context: context()
             )

    commit_checkpoint(store, @recorded_key, first)

    assert {:ok, %{compacted?: true} = second} =
             Compactor.compact(messages,
               enabled: true,
               token_budget: 60,
               route: route(),
               context: context()
             )

    commit_checkpoint(store, @recorded_key, second)

    assert {:ok, [revision]} =
             Registry.list_revisions("main", "checkpoint", "telegram:chat-1:root", repo: repo)

    assert revision.revision == 1
    assert revision.content == "stable checkpoint"
    assert revision.mutation_source == "compaction"
  end

  test "keeps checkpoint revision histories isolated by conversation scope", %{repo: repo} do
    stub_summaries(["chat 1 summary", "chat 2 summary"])
    store = start_store(repo, max_messages: :infinity)

    assert {:ok, %{compacted?: true} = chat_1} =
             Compactor.compact(compactable_messages(),
               enabled: true,
               token_budget: 60,
               route: route(),
               context: context(chat_id: "chat-1")
             )

    commit_checkpoint(store, {"telegram", "chat-1", :root}, chat_1)

    assert {:ok, %{compacted?: true} = chat_2} =
             Compactor.compact(compactable_messages(),
               enabled: true,
               token_budget: 60,
               route: route(),
               context: context(chat_id: "chat-2")
             )

    commit_checkpoint(store, {"telegram", "chat-2", :root}, chat_2)

    assert {:ok, [chat_1_revision]} =
             Registry.list_revisions("main", "checkpoint", "telegram:chat-1:root", repo: repo)

    assert {:ok, [chat_2_revision]} =
             Registry.list_revisions("main", "checkpoint", "telegram:chat-2:root", repo: repo)

    assert chat_1_revision.content == "chat 1 summary"
    assert chat_2_revision.content == "chat 2 summary"
    assert chat_1_revision.scope_id != chat_2_revision.scope_id
  end

  test "preserves composed prompt system messages verbatim during compaction" do
    stub_summaries(["summary 1"])

    composed_system_messages = [
      %{role: "system", content: "SOUL bootstrap"},
      %{role: "system", content: "AGENTS bootstrap"},
      %{role: "system", content: "USER memory"},
      %{role: "system", content: "AGENT memory"},
      %{role: "system", content: "## Runtime Contract\n- runtime rules"}
    ]

    messages =
      composed_system_messages ++
        [
          %{role: "user", content: String.duplicate("old user ", 80)},
          %{role: "assistant", content: String.duplicate("old assistant ", 80)},
          %{role: "user", content: "latest question"}
        ]

    assert {:ok, result} =
             Compactor.compact(messages,
               enabled: true,
               token_budget: 80,
               route: route(),
               context: context()
             )

    assert Enum.take(result.messages, length(composed_system_messages)) ==
             composed_system_messages

    assert Enum.any?(result.messages, &(&1.role == "system" and &1.content =~ "summary 1"))
    assert List.last(result.messages).content == "latest question"
  end

  test "does not duplicate injected checkpoint summaries on later compactions" do
    stub_summaries(["summary 1"])

    messages = [
      %{role: "system", content: "base prompt"},
      %{role: "user", content: String.duplicate("older turn ", 80)},
      %{role: "user", content: "new turn"}
    ]

    assert {:ok, first} =
             Compactor.compact(messages,
               enabled: true,
               token_budget: 60,
               route: route(),
               persist_checkpoints: false
             )

    second_messages =
      first.messages ++ [%{role: "assistant", content: String.duplicate("x", 240)}]

    assert {:ok, second} =
             Compactor.compact(second_messages,
               enabled: true,
               token_budget: 60,
               route: route(),
               persist_checkpoints: false,
               cache: first.cache
             )

    checkpoint_count =
      Enum.count(second.messages, fn message ->
        message.role == "system" and
          String.starts_with?(message.content, "Conversation checkpoint summary:")
      end)

    assert checkpoint_count == 1
    assert_received {:summary_request, _body}
    refute_receive {:summary_request, _body}, 100
  end

  test "a snapshot hands a stored checkpoint to the compaction as its prior", %{repo: repo} do
    stub_summaries(["summary 1"])

    {:ok, _checkpoint} =
      Repo.insert_message(
        %{
          agent_id: "main",
          owner_id: "default",
          channel: "telegram",
          chat_id: "chat-1",
          thread_scope: :root,
          sender: "compactor",
          role: "system",
          kind: "checkpoint_summary",
          content: "previous checkpoint"
        },
        server: repo
      )

    summary = summary_message("previous checkpoint", ~U[2026-03-02 08:59:00.000000Z])
    seed_chat(repo, @recorded_key, [summary | latch_history()])
    store = start_store(repo, max_messages: :infinity)
    snapshot = ConversationStore.get_history_snapshot(@recorded_key, server: store)

    assert {:ok, _result} =
             Compactor.compact(snapshot.messages,
               enabled: true,
               token_budget: 60,
               route: route(),
               prior: snapshot.checkpoint,
               context: context()
             )

    assert_received {:summary_request, body}
    assert body =~ "previous checkpoint"
  end

  test "instructs the summarizer to supersede stale info, dedup, and timestamp older turns" do
    stub_summaries(["summary 1"])

    messages = [
      %{role: "system", content: "base prompt"},
      %{
        role: "user",
        content: String.duplicate("older turn ", 80),
        timestamp: ~U[2026-05-20 09:00:00Z]
      },
      %{role: "user", content: "new turn"}
    ]

    assert {:ok, %{compacted?: true}} =
             Compactor.compact(messages,
               enabled: true,
               token_budget: 60,
               route: route(),
               context: context()
             )

    assert_received {:summary_request, body}
    # Time-aware supersession + dedup instructions reach the summarizer.
    assert body =~ "supersede"
    assert body =~ "do not repeat information"
    # Older turns are rendered with their timestamp so recency is legible.
    assert body =~ "2026-05-20 09:00"
  end

  test "routes summaries through Adapter.chat/3 with empty capabilities" do
    stub_summaries(["routed summary"])

    assert {:ok, %{compacted?: true, cache: %{summary: "routed summary"}}} =
             Compactor.compact(compactable_messages(),
               enabled: true,
               token_budget: 60,
               route: route(),
               persist_checkpoints: false
             )

    assert_received {:summary_request, body}
    decoded = Jason.decode!(body)

    assert decoded["model"] == "gpt-5.4-mini"
    assert decoded["tools"] in [nil, []]
  end

  test "can compact through an explicitly provided adapter without mutating adapter options" do
    route_key = %{
      provider: :mock,
      model: "mock-model",
      auth_mode: :api_key,
      base_url: "mock://"
    }

    assert {:ok, %{compacted?: true, cache: %{summary: "direct adapter summary"}}} =
             Compactor.compact(compactable_messages(),
               enabled: true,
               token_budget: 60,
               adapter: RecordingAdapter,
               route: {route_key, [model: "mock-model", test_pid: self()]},
               persist_checkpoints: false
             )

    assert_received {:recording_adapter_chat, _messages, [], opts}
    assert Keyword.fetch!(opts, :model) == "mock-model"
    refute Keyword.has_key?(opts, :temperature)
  end

  defp compactable_messages do
    [
      %{role: "system", content: "base prompt"},
      %{role: "user", content: String.duplicate("older turn ", 80)},
      %{role: "assistant", content: String.duplicate("older response ", 80)},
      %{role: "user", content: "new turn"}
    ]
  end

  defp stub_summaries(summaries) do
    {:ok, agent} = Agent.start_link(fn -> summaries end)
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:summary_request, body})

      summary =
        Agent.get_and_update(agent, fn
          [next | rest] -> {next, rest}
          [] -> {"summary", []}
        end)

      Req.Test.json(conn, summary_response_body(summary))
    end)
  end

  defp summary_response_body(summary) do
    %{
      "model" => "gpt-5.4-mini",
      "output" => [
        %{
          "type" => "message",
          "id" => "msg_summary",
          "content" => [%{"type" => "output_text", "text" => summary}]
        }
      ],
      "usage" => %{"input_tokens" => 9, "output_tokens" => 3}
    }
  end

  defp route do
    route_key = %{
      provider: :openai,
      model: "gpt-5.4-mini",
      auth_mode: :api_key,
      base_url: "https://api.openai.com/v1"
    }

    adapter_opts = [
      api_key: "sk-test",
      model: route_key.model,
      base_url: route_key.base_url,
      req_options: [plug: {Req.Test, __MODULE__}]
    ]

    {route_key, adapter_opts}
  end

  defp context(opts \\ []) do
    chat_id = Keyword.get(opts, :chat_id, "chat-1")
    thread_scope = Keyword.get(opts, :thread_scope, :root)

    %{
      memory_agent_id: "main",
      memory_owner_id: "default",
      conversation_key: {"telegram", chat_id, thread_scope}
    }
  end

  defp chat_selector({channel, chat_id, thread_scope}) do
    %{
      agent_id: "main",
      channel: channel,
      chat_id: chat_id,
      thread_scope: thread_scope,
      kind: "chat_message"
    }
  end

  # The store's durable writes run under a supervisor the test owns, and a
  # test waits for a conversation's with `ConversationDrain.await/2`.
  defp start_store(repo, opts) do
    unique = System.unique_integer([:positive])
    store = :"compactor_store_#{unique}"
    tasks = :"compactor_tasks_#{unique}"
    writer = :"compactor_writer_#{unique}"
    start_supervised!({HistoryWriter, name: writer, task_supervisor: tasks})

    start_supervised!(
      {ConversationStore,
       [
         name: store,
         repo: repo,
         writer: writer,
         agent_id: "main",
         owner_id: "default"
       ] ++ opts},
      id: store
    )

    store
  end

  defp compact_recorded(messages, {_channel, chat_id, _thread_scope} \\ @recorded_key) do
    Compactor.compact(messages,
      enabled: true,
      token_budget: 60,
      adapter: RecordingAdapter,
      route: {@recorded_route_key, [model: "mock-model", test_pid: self()]},
      context: context(chat_id: chat_id)
    )
  end

  # A compaction of what a snapshot holds, on the prior it hands over: what
  # TurnRunner and `/compact` compact.
  defp compact_snapshot(snapshot, {_channel, chat_id, _thread_scope}, budget \\ 60) do
    Compactor.compact(snapshot.messages,
      enabled: true,
      token_budget: budget,
      adapter: RecordingAdapter,
      route: {@recorded_route_key, [model: "mock-model", test_pid: self()]},
      prior: snapshot.checkpoint,
      context: context(chat_id: chat_id)
    )
  end

  # The prompt of the next summary the recording adapter was asked for.
  defp recorded_prompt do
    assert_received {:recording_adapter_chat, [_system, %{content: prompt}], [], _opts}
    prompt
  end

  # A short turn, a long one, then short ones: with `@latch_budget` the last
  # two fit the half the compaction keeps, the long one does not, the first
  # short one would fit after it, and one summary call takes both older ones.
  defp latch_history do
    [
      %{
        role: "user",
        content: "Is the Port Alder pier open?",
        timestamp: ~U[2026-03-02 09:00:00.000000Z]
      },
      %{
        role: "assistant",
        content: String.duplicate("The pier reopens on the first of March. ", 200),
        timestamp: ~U[2026-03-02 09:00:30.000000Z]
      },
      %{role: "user", content: "And the ferry?", timestamp: ~U[2026-03-02 09:01:00.000000Z]},
      %{
        role: "assistant",
        content: "It leaves at 07:40.",
        timestamp: ~U[2026-03-02 09:01:20.000000Z]
      }
    ]
  end

  # An older turn of some thousands of tokens.
  defp long_turn(role), do: String.duplicate("old #{role} ", 800)

  # `count` older turns of about 1,200 tokens each, a minute apart, then a
  # short newest one.
  defp notes(count) do
    older =
      for n <- 1..count do
        %{
          role: if(rem(n, 2) == 1, do: "user", else: "assistant"),
          content: note_content(n),
          timestamp: DateTime.add(~U[2026-03-02 09:00:00Z], n * 60, :second)
        }
      end

    older ++ [%{role: "user", content: "And the ferry?", timestamp: ~U[2026-03-02 12:00:00Z]}]
  end

  defp note_content(n),
    do: "Harbour note #{n}: " <> String.duplicate("the tide turns at the pier. ", 171)

  defp compact_notes(history, adapter_opts \\ [], opts \\ []) do
    Compactor.compact(
      history,
      [
        enabled: true,
        token_budget: @pass_budget,
        adapter: RecordingAdapter,
        route: {@recorded_route_key, [model: "mock-model", test_pid: self()] ++ adapter_opts},
        context: context()
      ] ++ opts
    )
  end

  # `count` exchanges, a minute apart: a user message and its reply, each of
  # `bytes` bytes.
  defp exchanges(count, bytes) do
    Enum.flat_map(1..count, fn n ->
      at = minutes(~U[2026-03-02 09:00:00Z], n * 2)

      [
        %{role: "user", content: sized("Question #{n}.", bytes), timestamp: at},
        %{role: "assistant", content: sized("Reply #{n}.", bytes), timestamp: minutes(at, 1)}
      ]
    end)
  end

  # `lead`, padded to `bytes` bytes.
  defp sized(lead, bytes), do: String.pad_trailing(lead <> " ", bytes, "tide ")

  defp minutes(at, count), do: DateTime.add(at, count * 60, :second)

  # A message as a summary prompt shows it.
  defp rendered(message) do
    "[#{Calendar.strftime(message.timestamp, "%Y-%m-%d %H:%M")} #{message.role}] " <>
      message.content
  end

  # `count` turns, each with a content no other holds, a second apart, after
  # the summary of the compaction before them.
  defp backlog(count) do
    for n <- 1..count do
      %{
        role: if(rem(n, 2) == 1, do: "user", else: "assistant"),
        content:
          "Ferry log entry #{String.pad_leading(Integer.to_string(n), 4, "0")}: " <>
            String.duplicate("calm sea, on time. ", 4),
        timestamp: DateTime.add(~U[2026-03-02 09:00:00.000000Z], n, :second)
      }
    end
  end

  # A conversation's chat rows, stored in one transaction. The write is the
  # test's own setup, with nothing to race, so it waits its turn with no
  # deadline: over a thousand rows on a busy runner outlast the Repo's
  # five-second call bound, and the test's own timeout bounds it.
  defp seed_all(repo, key, messages) do
    rows =
      Enum.map(messages, fn message ->
        Map.merge(chat_selector(key), %{
          owner_id: "default",
          sender: message.role,
          role: message.role,
          content: message.content,
          created_at: message.timestamp
        })
      end)

    :ok = Repo.replace_messages(chat_selector(key), rows, nil, server: repo, timeout: :infinity)
  end

  defp all_chat_rows(repo, key) do
    {:ok, rows} = Repo.get_messages(chat_selector(key), server: repo, limit: 5_000)
    rows
  end

  # A conversation over the recorded compaction's budget, added the way turns
  # add it.
  defp add_history(store, key) do
    :ok =
      ConversationStore.add_message(key, "user", String.duplicate("older turn ", 80),
        server: store
      )

    :ok =
      ConversationStore.add_message(key, "assistant", String.duplicate("older response ", 80),
        server: store
      )

    :ok = ConversationStore.add_message(key, "user", "new turn", server: store)
  end

  # A compaction committed the way TurnRunner and `/compact` commit it: the
  # snapshot's version and the checkpoint travel with the replace.
  defp commit_compaction(store, key) do
    snapshot = ConversationStore.get_history_snapshot(key, server: store)

    assert {:ok, %{compacted?: true, messages: compacted, checkpoint: checkpoint}} =
             compact_snapshot(snapshot, key)

    assert :ok =
             ConversationStore.replace_history(key, compacted,
               server: store,
               expected_version: snapshot.version,
               checkpoint: checkpoint
             )

    compacted
  end

  defp commit_checkpoint(store, key, %{messages: messages, checkpoint: checkpoint}) do
    assert :ok =
             ConversationStore.replace_history(key, messages,
               server: store,
               checkpoint: checkpoint
             )

    ConversationDrain.await(store, key)
  end

  # Through a second connection to the test's own database file: from now on
  # the database aborts the insert of any checkpoint row of `key`.
  defp refuse_checkpoints_of(db_path, {_channel, chat_id, _thread_scope}) do
    {:ok, conn} = Sqlite3.open(db_path)

    try do
      :ok =
        Sqlite3.execute(conn, """
        CREATE TRIGGER refuse_test_checkpoint BEFORE INSERT ON messages
        WHEN NEW.kind = 'checkpoint_summary' AND NEW.chat_id = '#{chat_id}'
        BEGIN SELECT RAISE(ABORT, 'checkpoint refused by the test'); END;
        """)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  defp chat_rows(repo, key) do
    {:ok, rows} = Repo.get_messages(chat_selector(key), server: repo, limit: 10)
    rows
  end

  defp checkpoint_contents(repo, key) do
    {:ok, rows} =
      Repo.get_messages(%{chat_selector(key) | kind: "checkpoint_summary"},
        server: repo,
        limit: 10
      )

    contents(rows)
  end

  defp contents(messages), do: Enum.map(messages, & &1.content)

  # A conversation's chat rows, stored as turns store them.
  defp seed_chat(repo, key, messages) do
    Enum.each(messages, fn message ->
      {:ok, _row} =
        Repo.insert_message(
          Map.merge(chat_selector(key), %{
            owner_id: "default",
            sender: message.role,
            role: message.role,
            content: message.content,
            created_at: message.timestamp
          }),
          server: repo
        )
    end)
  end

  # The summary a compaction puts ahead of the turns it keeps, as a load
  # finds it.
  defp summary_message(summary, timestamp) do
    %{
      role: "system",
      content: "Conversation checkpoint summary:\n" <> summary,
      timestamp: timestamp
    }
  end

  defp store_checkpoint(repo, summary, created_at) do
    {:ok, _row} =
      Repo.insert_message(
        Map.merge(checkpoint_selector(), %{
          owner_id: "default",
          sender: "compactor",
          role: "system",
          content: summary,
          created_at: created_at
        }),
        server: repo
      )
  end

  defp checkpoint_selector do
    %{
      agent_id: "main",
      channel: "telegram",
      chat_id: "chat-1",
      thread_scope: :root,
      kind: "checkpoint_summary"
    }
  end
end
