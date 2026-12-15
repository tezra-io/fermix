defmodule FermixCore.Agents.TurnRunnerCompactionPassesTest do
  @moduledoc """
  A conversation older than one summary call can take is compacted in passes:
  each pass is an ordinary compaction of a new snapshot, made on the
  checkpoint the pass before it committed, and the turn repeats it while a
  committed pass says more remains, up to `Compactor.max_passes/0`. A pass
  refused as stale, or whose summary call fails, ends the repeating; what the
  passes before it committed stays, and a later request continues.

  The route is `mock-model`, whose window is 100,000 tokens: a compaction
  runs on a history over 50,000, keeps the newest exchanges within
  `Compactor.keep_tokens/0` (here the newest note and the reply to it), and
  one summary call takes a prompt of up to 75,000, here four exchanges: eight
  of the 7,500-token notes below.
  """

  # Sets the global `:compaction` app env, so no other test may run beside it.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Agents.RuntimeContext
  alias FermixCore.Agents.TurnRunner
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Memory.Compactor
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.HistoryWriter
  alias FermixCore.Memory.Repo
  alias FermixCore.Trace
  alias FermixCore.Trace.TelemetryHandler
  alias FermixTestSupport.ConversationDrain
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.TelemetryCapture

  defmodule NoopReviewer do
    def start_background(_opts), do: :ok
  end

  defmodule MainAgentStub do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts), do: {:ok, %{test_pid: Keyword.fetch!(opts, :test_pid)}}

    @impl true
    def handle_call({:invalidate_runtime_context, _reason}, _from, state),
      do: {:reply, :ok, state}

    def handle_call({:record_auto_compaction_failure, key, _failed_at_ms}, _from, state) do
      send(state.test_pid, {:compaction_failure_recorded, key})
      {:reply, :ok, state}
    end

    @impl true
    def handle_cast({:clear_auto_compaction_failure, _key}, state), do: {:noreply, state}
    def handle_cast({:record_context_tokens, _key, _tokens}, state), do: {:noreply, state}
  end

  # Each summary call is numbered, told to the test with its prompt, and
  # answered "Summary <n>". With `fail_from:` that call and every later one
  # fail; with `clear_on:` that call clears the conversation first, as `/new`
  # does at ingress beside the turn; with `window:` any call whose prompt is
  # over it is refused as too long, as a provider refuses it. Any other call
  # is the turn's own: it tells the test the session the loop handed it, and
  # reports `prompt_tokens:` (20 unless given) as its prompt's size.
  defmodule PassesAdapter do
    @behaviour FermixCore.Providers.Adapter

    alias FermixCore.Memory.Compactor
    alias FermixCore.Memory.ConversationStore

    @impl true
    def chat(messages, _capabilities, opts) do
      test_pid = Keyword.fetch!(opts, :test_pid)
      text = Enum.map_join(messages, "\n", &Map.get(&1, :content, ""))

      cond do
        over_window?(messages, Keyword.get(opts, :window)) ->
          send(test_pid, {:refused_as_too_long, String.contains?(text, "Older messages:")})
          {:error, :context_length_exceeded}

        String.contains?(text, "Older messages:") ->
          summary_call(text, test_pid, opts)

        true ->
          send(test_pid, {:main_call, text})
          send(test_pid, {:main_call_session, Keyword.get(opts, :session_id)})
          turn("assistant after preflight", Keyword.get(opts, :prompt_tokens, 20))
      end
    end

    defp over_window?(_messages, nil), do: false
    defp over_window?(messages, window), do: Compactor.estimate_tokens(messages) > window

    defp summary_call(text, test_pid, opts) do
      calls = Keyword.fetch!(opts, :calls)
      n = :counters.get(calls, 1) + 1
      :ok = :counters.put(calls, 1, n)
      clear_on(n, Keyword.get(opts, :clear_on))
      send(test_pid, {:summary_call, n, text})

      if n >= Keyword.get(opts, :fail_from, n + 1),
        do: {:error, :provider_down},
        else: turn("Summary #{n}")
    end

    defp clear_on(n, %{call: n, store: store, key: key}),
      do: :ok = ConversationStore.clear(key, server: store)

    defp clear_on(_n, _clear), do: :ok

    defp turn(content, prompt_tokens \\ 20) do
      {:ok,
       %{
         content: content,
         tool_calls: [],
         provider_state: %{},
         usage: %{
           prompt_tokens: prompt_tokens,
           completion_tokens: 1,
           total_tokens: prompt_tokens + 1
         },
         model: "mock-model"
       }}
    end

    @impl true
    def continue(_provider_state, _tool_results, _opts), do: {:error, :unexpected_continue}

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
    previous = Application.fetch_env(:fermix_core, :compaction)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:fermix_core, :compaction, value)
        :error -> Application.delete_env(:fermix_core, :compaction)
      end
    end)

    # mock-model's window is 100_000 tokens, so 0.1 puts the trigger at 10_000.
    Application.put_env(:fermix_core, :compaction,
      enabled: true,
      threshold: 0.1,
      reasoning_effort: :medium
    )

    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-compaction-passes-#{unique}.db")
    repo = :"compaction_passes_repo_#{unique}"
    writer = :"compaction_passes_writer_#{unique}"
    store = :"compaction_passes_store_#{unique}"

    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path}, id: repo)
    start_supervised!({HistoryWriter, name: writer, task_supervisor: :"#{writer}_tasks"})

    start_supervised!(
      {ConversationStore,
       name: store,
       max_messages: :infinity,
       repo: repo,
       writer: writer,
       agent_id: "main",
       owner_id: "default"},
      id: store
    )

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    chat_id = "compaction_passes_#{unique}"
    key = {"telegram", chat_id, :root}

    TelemetryCapture.attach(
      [[:fermix, :compaction, :auto], [:fermix, :compaction, :auto_skipped]],
      conversation_key: key
    )

    main_agent = start_supervised!({MainAgentStub, test_pid: self()})
    # The summary calls are numbered across every request a test makes.
    calls = :counters.new(1, [])
    %{repo: repo, store: store, chat_id: chat_id, key: key, main_agent: main_agent, calls: calls}
  end

  test "a backlog four times what one summary call takes is compacted in four passes", ctx do
    add_notes(ctx, 1..33)

    assert :compacted = commit(ctx, "assistant reply")

    calls = summary_calls(4)
    assert Enum.map(calls, &notes_in/1) == [1..8, 9..16, 17..24, 25..32]
    assert_each_on_the_one_before(calls)
    refute_received {:summary_call, 5, _text}

    expected = ["Summary 4"] ++ note_contents(33..33) ++ ["assistant reply"]
    assert summaries_last(history(ctx)) == expected
    ConversationDrain.await(ctx.store, ctx.key)
    assert summaries_last(durable_contents(ctx)) == expected
    assert latest_checkpoint(ctx) == "Summary 4"

    assert passes_said() == [{1, true}, {2, true}, {3, true}, {4, false}]
  end

  test "at its bound a request stops with the history smaller and saved, and the next continues",
       ctx do
    add_notes(ctx, 1..41)

    log = capture_log(fn -> assert :compacted = commit(ctx, "assistant reply") end)

    first = summary_calls(4)
    assert Enum.map(first, &notes_in/1) == [1..8, 9..16, 17..24, 25..32]
    assert passes_said() == [{1, true}, {2, true}, {3, true}, {4, true}]
    assert log =~ "stopped after #{Compactor.max_passes()} passes with turns left unsummarized"

    left = ["Summary 4"] ++ note_contents(33..41) ++ ["assistant reply"]
    ConversationDrain.await(ctx.store, ctx.key)
    assert summaries_last(durable_contents(ctx)) == left
    assert latest_checkpoint(ctx) == "Summary 4"

    assert :compacted = commit(ctx, "second reply")

    [fifth] = summary_calls(1, 5)
    assert notes_in(fifth) == 33..40
    assert fifth =~ "Prior checkpoint summary:\nSummary 4"
    assert passes_said() == [{1, false}]

    assert summaries_last(history(ctx)) ==
             ["Summary 5"] ++ note_contents(41..41) ++ ["assistant reply", "second reply"]
  end

  # The fourth pass leaves one older exchange with the newest note and the
  # reply, which fit the budget together. The request says turns were left;
  # the next one finds a history within its budget and leaves it as it is,
  # until the conversation is over the budget again.
  test "turns a request's last pass leaves within the budget stay until it is over it again",
       ctx do
    add_notes(ctx, 1..35)

    log = capture_log(fn -> assert :compacted = commit(ctx, "assistant reply") end)

    assert Enum.map(summary_calls(4), &notes_in/1) == [1..8, 9..16, 17..24, 25..32]
    assert passes_said() == [{1, true}, {2, true}, {3, true}, {4, true}]
    assert log =~ "with turns left unsummarized"

    left = ["Summary 4"] ++ note_contents(33..35) ++ ["assistant reply"]
    assert summaries_last(history(ctx)) == left

    assert :ok = commit(ctx, "second reply")

    refute_received {:summary_call, 5, _text}
    assert passes_said() == []
    assert summaries_last(history(ctx)) == left ++ ["second reply"]
  end

  # A pass after the first is forced: what the first left for it is within
  # the budget here, and it is summarized all the same, so one request ends
  # with the summary and the newest exchange.
  test "a second pass summarizes what the first left, though it fits the budget", ctx do
    add_notes(ctx, 1..13)

    assert :compacted = commit(ctx, "assistant reply")

    calls = summary_calls(2)
    assert Enum.map(calls, &notes_in/1) == [1..8, 9..12]
    assert_each_on_the_one_before(calls)
    assert passes_said() == [{1, true}, {2, false}]

    assert summaries_last(history(ctx)) ==
             ["Summary 2"] ++ note_contents(13..13) ++ ["assistant reply"]
  end

  test "a /new between two passes ends the request, and the conversation stays cleared", ctx do
    add_notes(ctx, 1..39)
    clear = %{call: 2, store: ctx.store, key: ctx.key}

    log =
      capture_log(fn ->
        assert :compacted = commit(ctx, "assistant reply", clear_on: clear)
      end)

    assert [_first, _second] = summary_calls(2)
    refute_received {:summary_call, 3, _text}
    assert passes_said() == [{1, true}]

    assert_receive {:telemetry, [:fermix, :compaction, :auto_skipped], _,
                    %{reason: :stale_history}}

    assert log =~ "auto-compaction was not committed"

    assert ConversationStore.get_history(ctx.key, server: ctx.store) == []
    ConversationDrain.await(ctx.store, ctx.key)
    assert durable_contents(ctx) == []
    assert latest_checkpoint(ctx) == nil
  end

  test "a summary call that fails on the third pass keeps the two passes before it", ctx do
    add_notes(ctx, 1..39)

    capture_log(fn -> assert :compacted = commit(ctx, "assistant reply", fail_from: 3) end)

    assert [first, second, third] = summary_calls(3)
    assert Enum.map([first, second, third], &notes_in/1) == [1..8, 9..16, 17..24]
    assert passes_said() == [{1, true}, {2, true}]

    assert_receive {:telemetry, [:fermix, :compaction, :auto_skipped], _,
                    %{reason: :provider_down}}

    assert_receive {:compaction_failure_recorded, key} when key == ctx.key

    kept = ["Summary 2"] ++ note_contents(17..39) ++ ["assistant reply"]
    assert summaries_last(history(ctx)) == kept
    ConversationDrain.await(ctx.store, ctx.key)
    assert summaries_last(durable_contents(ctx)) == kept
    assert latest_checkpoint(ctx) == "Summary 2"
  end

  # A conversation that grew on a larger window, whose turn now runs on a
  # model with a 100,000-token one: no summary call of the whole backlog
  # would be taken, nor the turn's own over it. In passes, each summary call
  # fits, and so does the turn.
  test "a conversation switched to a model with a smaller window runs its next turn", ctx do
    add_notes(ctx, 1..39)
    registry = :"compaction_passes_registry_#{System.unique_integer([:positive])}"
    start_supervised!({CapabilityRegistry, name: registry}, id: registry)
    test_pid = self()
    deliver = fn {:text, text} -> send(test_pid, {:delivered, text}) end

    assert {:ok, "assistant after preflight", _context_tokens} =
             TurnRunner.run(
               message(ctx.chat_id, "Which pier for the 07:40?"),
               run_state(ctx, registry),
               deliver
             )

    assert length(summary_calls(4)) == 4
    refute_received {:refused_as_too_long, _summary?}
    assert_receive {:main_call, main_text}
    refute main_text =~ "Harbour note 1:"
    assert main_text =~ "Summary 4"

    assert_receive {:delivered, "Trimmed older conversation history" <> _rest}
    refute_received {:delivered, "Trimmed older conversation history" <> _again}
  end

  # A turn's compaction is told under the turn's own session, the one the
  # loop hands its provider calls: the commit after the reply has it from
  # what the run answered, so it neither mints another nor reads it back.
  test "a pass after the reply carries the session of the turn's provider calls", ctx do
    add_notes(ctx, 1..9)
    state = turn_state(ctx, start_registry(), prompt_tokens: 50_000)
    msg = message(ctx.chat_id, "Which pier for the 07:40?")

    assert {:ok, reply, ran} = TurnRunner.run(msg, state, fn _part -> :ok end)
    assert_receive {:main_call_session, "main-" <> _ = session_id}
    assert [{:auto_skipped, preflight}] = compaction_events()
    assert preflight.reason == :no_prior_measurement
    assert preflight.session_id == session_id
    assert preflight.phase == :preflight

    assert :compacted = TurnRunner.commit(msg, state, reply, ran)

    assert [_ | _] = after_reply = compaction_events()

    assert Enum.all?(
             after_reply,
             &match?({:auto, %{session_id: ^session_id, phase: :post_delivery}}, &1)
           )

    refute Enum.any?(after_reply, fn {_kind, metadata} ->
             Map.has_key?(metadata, :parent_session)
           end)
  end

  test "a pass before the main call carries the session of the turn's provider calls", ctx do
    add_notes(ctx, 1..9)
    state = ctx |> turn_state(start_registry(), []) |> Map.put(:last_context_tokens, 50_000)

    assert {:ok, _reply, _ran} =
             TurnRunner.run(message(ctx.chat_id, "Which pier?"), state, fn _part -> :ok end)

    assert_receive {:main_call_session, "main-" <> _ = session_id}
    assert [_ | _] = before_reply = compaction_events()

    assert Enum.all?(
             before_reply,
             &match?({:auto, %{session_id: ^session_id, phase: :preflight}}, &1)
           )
  end

  test "the trace stream has a row for each, under the turn's session", ctx do
    {dir, server} = start_trace()
    add_notes(ctx, 1..9)
    state = turn_state(ctx, start_registry(), prompt_tokens: 50_000)
    msg = message(ctx.chat_id, "Which pier for the 07:40?")

    assert {:ok, reply, ran} = TurnRunner.run(msg, state, fn _part -> :ok end)
    assert :compacted = TurnRunner.commit(msg, state, reply, ran)
    assert_receive {:main_call_session, session_id}
    :sys.get_state(server)

    assert [skip | [_ | _] = passes] = compaction_rows(dir, ctx.key)
    assert skip["event"] == "conversation_compaction_skipped"
    assert skip["agent"] == "main"
    assert skip["session_id"] == session_id
    assert skip["reason"] == "no_prior_measurement"
    assert skip["phase"] == "preflight"

    for row <- passes do
      assert row["event"] == "conversation_compaction"
      assert row["agent"] == "main"
      assert row["session_id"] == session_id
      assert row["trigger"] == "auto"
      assert row["phase"] == "post_delivery"
      assert row["provider"] == "mock"
      assert row["model"] == "mock-model"
      assert row["max_passes"] == Compactor.max_passes()
      assert is_boolean(row["more?"])
      assert row["before_tokens"] > row["after_tokens"]
      assert is_integer(row["duration_us"])
    end

    for row <- [skip | passes] do
      assert {row["channel"], row["chat_id"]} == {"telegram", ctx.chat_id}
    end

    assert Enum.map(passes, & &1["pass"]) == Enum.to_list(1..length(passes))
  end

  # Notes of 30,000 bytes, about 7,500 tokens each, added the way turns add
  # them.
  defp add_notes(ctx, range) do
    Enum.each(range, fn n ->
      role = if rem(n, 2) == 1, do: "user", else: "assistant"
      :ok = ConversationStore.add_message(ctx.key, role, note(n), server: ctx.store)
    end)
  end

  defp note(n), do: "Harbour note #{n}: " <> String.duplicate("pier ", 6_000)
  defp note_contents(range), do: Enum.map(range, &note/1)

  defp commit(ctx, reply, adapter_opts \\ []) do
    TurnRunner.commit(
      message(ctx.chat_id, "latest question"),
      commit_state(ctx, adapter_opts),
      reply,
      ran(50_000)
    )
  end

  # What `run/5` hands its commit, for a test that commits a turn it did not run.
  defp ran(context_tokens), do: %{context_tokens: context_tokens, session_id: "main-41"}

  # The summary calls numbered `from` onward, `count` of them, in order.
  defp summary_calls(count, from \\ 1) do
    for n <- from..(from + count - 1)//1 do
      assert_receive {:summary_call, ^n, text}
      text
    end
  end

  # The notes a summary call's prompt holds, as a range.
  defp notes_in(text) do
    [first | _rest] =
      numbers =
      for [_all, n] <- Regex.scan(~r/Harbour note (\d+):/, text), do: String.to_integer(n)

    assert numbers == Enum.to_list(first..List.last(numbers))
    first..List.last(numbers)
  end

  # Each call after the first is made on the summary the one before it wrote.
  defp assert_each_on_the_one_before([first | later]) do
    refute first =~ "Prior checkpoint summary:"

    later
    |> Enum.with_index(1)
    |> Enum.each(fn {text, n} -> assert text =~ "Prior checkpoint summary:\nSummary #{n}\n" end)
  end

  # Each pass's committed compaction, as its telemetry tells it.
  defp passes_said do
    receive_passes([])
  end

  defp receive_passes(passes) do
    receive do
      {:telemetry, [:fermix, :compaction, :auto], _measurements, metadata} ->
        assert metadata.max_passes == Compactor.max_passes()
        receive_passes([{metadata.pass, metadata.more?} | passes])
    after
      0 -> Enum.reverse(passes)
    end
  end

  # A history's contents, a summary named by its last line.
  defp summaries_last(contents) do
    Enum.map(contents, fn content ->
      if String.starts_with?(content, "Conversation checkpoint summary:"),
        do: content |> String.split("\n") |> List.last(),
        else: content
    end)
  end

  defp history(ctx),
    do: Enum.map(ConversationStore.get_history(ctx.key, server: ctx.store), & &1.content)

  defp durable_contents(ctx) do
    {:ok, rows} = Repo.get_messages(chat_selector(ctx), limit: :infinity, server: ctx.repo)
    Enum.map(rows, & &1.content)
  end

  defp latest_checkpoint(ctx) do
    case Repo.get_messages(%{chat_selector(ctx) | kind: "checkpoint_summary"},
           limit: 1,
           server: ctx.repo
         ) do
      {:ok, [row]} -> row.content
      {:ok, []} -> nil
    end
  end

  defp chat_selector(ctx) do
    {channel, chat_id, thread_scope} = ctx.key

    %{
      agent_id: "main",
      channel: channel,
      chat_id: chat_id,
      thread_scope: thread_scope,
      kind: "chat_message"
    }
  end

  defp message(chat_id, content) do
    %{
      channel: "telegram",
      chat_id: chat_id,
      sender: "user",
      content: content,
      source_trust: :operator
    }
  end

  # The compaction events the test has been sent so far, in order. Every one
  # is emitted in the test process before the call that made it returns.
  defp compaction_events, do: receive_compaction_events([])

  defp receive_compaction_events(events) do
    receive do
      {:telemetry, [:fermix, :compaction, kind], _measurements, metadata} ->
        receive_compaction_events([{kind, metadata} | events])
    after
      0 -> Enum.reverse(events)
    end
  end

  defp start_registry do
    registry = :"compaction_passes_registry_#{System.unique_integer([:positive])}"
    start_supervised!({CapabilityRegistry, name: registry}, id: registry)
    registry
  end

  # A turn that runs and then commits: what both read, the turn's state
  # having no prior measure unless the test gives one.
  defp turn_state(ctx, registry, adapter_opts) do
    ctx
    |> run_state(registry)
    |> Map.merge(commit_state(ctx, adapter_opts))
    |> Map.put(:last_context_tokens, 0)
  end

  # The real trace handler, writing to a trace directory of the test's own.
  defp start_trace do
    dir = SafeRm.make_tmp_dir!("compaction_trace")
    server = :"compaction_trace_#{System.unique_integer([:positive])}"
    prefix = "compaction-trace-#{System.unique_integer([:positive])}"
    start_supervised!({Trace, base_dir: dir, name: server})
    TelemetryHandler.attach(trace_server: server, handler_prefix: prefix)

    on_exit(fn ->
      TelemetryHandler.detach(prefix)
      SafeRm.rm_rf!(dir)
    end)

    {dir, server}
  end

  # The compaction rows of this conversation, in the order they were written.
  defp compaction_rows(dir, key) do
    [dir, "*", "agent_event.jsonl"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.flat_map(&(&1 |> File.read!() |> String.split("\n", trim: true)))
    |> Enum.map(&Jason.decode!/1)
    |> Enum.filter(&(&1["conversation_key"] == inspect(key)))
    |> Enum.filter(&String.starts_with?(&1["event"], "conversation_compaction"))
  end

  defp adapter_opts(ctx, adapter_opts) do
    [model: "mock-model", test_pid: self(), calls: ctx.calls] ++ adapter_opts
  end

  defp commit_state(ctx, adapter_opts) do
    %{
      adapter: PassesAdapter,
      adapter_opts: adapter_opts(ctx, adapter_opts),
      provider: nil,
      adapter_overrides: [],
      conversation_store: ctx.store,
      memory_agent_id: "main",
      memory_owner_id: "default",
      memory_reviewer: NoopReviewer,
      memory_repo: nil,
      task_supervisor: self(),
      main_agent_server: ctx.main_agent,
      review_interval_hours: 24,
      review_max_messages: 50,
      review_input_token_budget: 4_000,
      review_failure_backoff_ms: 60_000,
      compaction_failures: %{}
    }
  end

  defp run_state(ctx, registry) do
    %{
      adapter: PassesAdapter,
      adapter_opts: adapter_opts(ctx, window: 100_000),
      provider: nil,
      adapter_overrides: [],
      capability_registry: registry,
      conversation_store: ctx.store,
      runtime_context: runtime_context(),
      memory_agent_id: "main",
      memory_owner_id: "default",
      skill_registry: nil,
      agent_supervisor: nil,
      task_supervisor: self(),
      journal_base_dir: nil,
      memory_store: nil,
      memory_repo: nil,
      # The last turn's real peak, on the larger window it ran on.
      last_context_tokens: 300_000
    }
  end

  defp runtime_context do
    profile = %{
      trust: :operator,
      capabilities: [],
      runtime_message: %{role: "system", content: "runtime contract"},
      runtime_accounting: %{part: :runtime}
    }

    guest = %{profile | trust: :guest}

    %RuntimeContext{
      agent_id: "main",
      built_at_ms: 0,
      base_messages: [%{role: "system", content: "base prompt"}],
      stable_messages: [%{role: "system", content: "base prompt"}],
      volatile_messages: [],
      base_accounting: [],
      available_skills: [],
      operator_profile: profile,
      guest_profile: guest,
      harness_free_profiles: %{operator: profile, guest: guest}
    }
  end
end
