defmodule FermixCore.Jobs.HealRunTest do
  # M106 §5.4: a heal run tells the owner once, in their inbox, with a message
  # built by code. It resolves the inbox once, sends once under the heal's own
  # key, marks the delivery before it writes history, and backs off on a failed
  # send by the harness ladder. Every time is injected; nothing waits on time.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog, only: [with_log: 1]

  alias Exqlite.Sqlite3
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Jobs.HealCard
  alias FermixCore.Jobs.HealDecision
  alias FermixCore.Jobs.HealMessage
  alias FermixCore.Jobs.HealRun
  alias FermixCore.Jobs.Registry
  alias FermixCore.Jobs.Telemetry, as: JobTelemetry
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.HistoryWriter
  alias FermixCore.Memory.Repo
  alias FermixCore.Memory.Repo.CuesSql
  alias FermixTestSupport.ConversationDrain
  alias FermixTestSupport.HealCards
  alias FermixTestSupport.RepoFault
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.TelemetryCapture

  @created ~U[2026-11-20 06:00:00.000000Z]
  @failed_at ~U[2026-11-20 07:10:00.000000Z]
  @now ~U[2026-11-20 07:30:00.000000Z]
  @lease_s 300
  @heal_event [:fermix, :job, :heal]
  # More Repo calls than one heal run makes.
  @repo_calls 30

  # The channel seam: the inbox's destination IS a named Agent, so the one
  # send is observed without any test-only option.
  defmodule ScriptedChannel do
    @moduledoc false

    # A scripted step may be a function, run while the channel holds the send
    # (a clean run of the job settling under it): bounded well past the suite's
    # arrival default, inside the heal run's own 60 s for a send.
    @step_ms 30_000

    def send_message(destination, text, opts), do: step(destination, %{text: text, opts: opts})

    # The rail's card sender (`Cues.Proposals.send_card/3`'s seam): a card
    # takes the same script, and is recorded with its spec.
    def send_card(%{destination: destination}, %{text: text} = spec),
      do: step(destination, %{text: text, spec: spec})

    defp step(destination, call) do
      destination
      |> String.to_existing_atom()
      |> Agent.get_and_update(
        fn state ->
          {result, rest} = next(state.script)
          {result, %{state | script: rest, calls: state.calls ++ [call]}}
        end,
        @step_ms
      )
    end

    defp next([]), do: :ok
    defp next([during | tail]) when is_function(during, 0), do: {during.(), tail}
    defp next([head | tail]), do: {head, tail}
  end

  # The Fermix app's two channels (M106 §8, stage S6): the Mac chat names its
  # inbox, which IS this module's named Agent, so its send is observed as
  # every other here; the phones' channel has a phone whose pairing completed.
  @app_channel :job_heal_run_app_inbox

  defmodule AppChannel do
    @moduledoc false
    def send_message(destination, text, opts),
      do: ScriptedChannel.send_message(destination, text, opts)

    def owner_inbox, do: {:ok, "job_heal_run_app_inbox"}
  end

  defmodule PairedPhone do
    @moduledoc false
    def send_message(_destination, _text, _opts), do: :ok
    def phone_paired?, do: true
  end

  # The model a job's heal is diagnosed with (stage S3), here one that gives
  # no decision, so every run sends the message from Fermix's facts alone,
  # as this stage's sends are tested; the decisions have their own tests
  # (`HealRunDiagnosisTest`). No network.
  defmodule NoDecisionModel do
    @moduledoc false

    @behaviour FermixCore.Providers.Adapter

    @impl true
    def chat(_messages, _capabilities, _opts) do
      {:ok,
       %{
         content: "",
         tool_calls: [],
         usage: %{prompt_tokens: 1, completion_tokens: 1, total_tokens: 2},
         model: "mock",
         provider_state: %{}
       }}
    end

    @impl true
    def continue(_state, _tool_results, opts), do: chat([], [], opts)

    @impl true
    def to_provider_tools(capabilities), do: capabilities

    @impl true
    def parse_tool_calls(_response), do: []

    @impl true
    def parse_response(response), do: response

    @impl true
    def supports_streaming?, do: false
  end

  # A store that takes the history write and never answers it, so a test can
  # end the heal run between its delivered mark and its history row.
  defmodule HeldStore do
    @moduledoc false

    use GenServer

    def start_link({name, test_pid}), do: GenServer.start_link(__MODULE__, test_pid, name: name)

    @impl true
    def init(test_pid), do: {:ok, test_pid}

    @impl true
    def handle_call({:add_message, _key, _role, _content, _opts} = request, from, test_pid) do
      send(test_pid, {:history_write, from, request})
      {:noreply, test_pid}
    end
  end

  # The store under a name whose every lookup the test answers, so a test can
  # move the heal between two of the heal run's steps, then let the run go on
  # (`let_on/1`). A caller looks the name up before its call's time starts, so
  # what the test does meanwhile, however slowly, spends none of that time.
  defmodule AskedRepo do
    @moduledoc false

    def name(repo), do: {:via, __MODULE__, {repo, self()}}

    def let_on({pid, ref}), do: send(pid, {ref, :go})

    def whereis_name({repo, test_pid}) do
      ref = make_ref()
      send(test_pid, {:repo_asked, {self(), ref}})

      receive do
        {^ref, :go} -> GenServer.whereis(repo)
      end
    end
  end

  setup do
    unique = System.unique_integer([:positive])
    dir = SafeRm.make_tmp_dir!("job-heal-run")
    db_path = Path.join(dir, "memory.db")
    repo = :"job_heal_run_repo_#{unique}"
    store = :"job_heal_run_store_#{unique}"
    tasks = :"job_heal_run_tasks_#{unique}"
    channel = :"job_heal_run_channel_#{unique}"

    caps = :"job_heal_run_caps_#{unique}"

    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path})
    writer = :"job_heal_run_writer_#{unique}"
    start_supervised!({HistoryWriter, name: writer, task_supervisor: tasks})
    start_supervised!({CapabilityRegistry, name: caps})

    start_supervised!({ConversationStore, name: store, repo: repo, writer: writer})

    on_exit(fn -> SafeRm.rm_rf!(dir) end)

    %{
      repo: repo,
      db_path: db_path,
      store: store,
      tasks: tasks,
      channel: channel,
      caps: caps,
      bootstrap: Path.join(dir, "bootstrap")
    }
  end

  describe "the one send" do
    test "resolves the inbox, sends once with the heal's key and origin, then writes history",
         ctx do
      start_channel(ctx, [:ok])
      {job, heal} = claimed_heal!(ctx)
      TelemetryCapture.attach([@heal_event], heal_id: heal.id)

      run!(ctx, heal)

      assert [%{text: text, opts: opts}] = calls(ctx)
      assert text =~ ~s(Job "#{job.name}")
      assert Keyword.fetch!(opts, :proactive_key) == "job_heal:#{heal.id}"
      assert Keyword.fetch!(opts, :link_previews) == false
      assert Keyword.fetch!(opts, :origin) == %{"kind" => "job", "name" => job.name}

      assert {:ok, stored} = get_heal(ctx, heal.id)

      assert %{
               state: "waiting",
               delivery_status: "delivered",
               message: ^text,
               inbox_platform: "telegram",
               inbox_destination: destination,
               inbox_thread_scope: "root",
               lease_token: nil
             } = stored

      assert destination == Atom.to_string(ctx.channel)
      assert DateTime.compare(stored.delivered_at, @now) == :eq

      key = {"telegram", destination, :root}

      assert [%{role: "assistant", content: ^text}] =
               ConversationStore.get_history(key, server: ctx.store)

      :ok = await_durable_writes(ctx, key)

      {:ok, [row]} =
        Repo.get_messages(
          %{agent_id: "main", channel: "telegram", chat_id: destination, thread_scope: :root},
          server: ctx.repo
        )

      assert row.kind == "chat_message"
      assert row.metadata["job_heal"] == heal.id
      assert_received {:telemetry, @heal_event, _measurements, %{phase: "delivered", heal_id: _}}
    end

    test "an inbox the row holds is used as it is, never resolved again", ctx do
      start_channel(ctx, [{:error, {:transport, :timeout}}, :ok])
      {_job, heal} = claimed_heal!(ctx)
      run!(ctx, heal)

      assert {:ok, %{inbox_destination: first, message: text, state: "open"}} =
               get_heal(ctx, heal.id)

      # The owner's configured inbox moved since; the heal keeps the one it chose.
      {:ok, reclaimed} = claim(ctx, DateTime.add(@now, 30, :second))
      run!(ctx, reclaimed, inbox_opts: owners_on("signal", "elsewhere"))

      assert [%{text: ^text}, %{text: ^text}] = calls(ctx)
      assert {:ok, %{inbox_destination: ^first, state: "waiting"}} = get_heal(ctx, heal.id)
    end

    # M106 §8, D3: with a phone paired the app is the owner's inbox; the heal's
    # message is a row in its timeline and a history row in its conversation,
    # where the Mac's and the phone's turns run.
    test "with a phone paired, the message is a row in the app and kept in its conversation",
         ctx do
      app = %{ctx | channel: @app_channel}
      start_channel(app, [:ok])
      {job, heal} = claimed_heal!(ctx)

      run!(ctx, heal, inbox_opts: app_inbox_opts())

      assert [%{text: text, opts: opts}] = calls(app)
      assert text =~ ~s(Job "#{job.name}")
      assert Keyword.fetch!(opts, :proactive_key) == "job_heal:#{heal.id}"
      assert Keyword.fetch!(opts, :origin) == %{"kind" => "job", "name" => job.name}

      assert {:ok, %{inbox_platform: "companion", inbox_destination: destination}} =
               get_heal(ctx, heal.id)

      assert destination == Atom.to_string(@app_channel)

      assert [%{role: "assistant", content: ^text}] =
               ConversationStore.get_history({"companion", destination, :root}, server: ctx.store)
    end

    test "an inbox stored as a DM is kept after a phone is paired", ctx do
      start_channel(ctx, [{:error, {:transport, :timeout}}, :ok])
      {_job, heal} = claimed_heal!(ctx)
      run!(ctx, heal)

      assert {:ok, %{inbox_platform: "telegram", state: "open"}} = get_heal(ctx, heal.id)

      {:ok, reclaimed} = claim(ctx, DateTime.add(@now, 30, :second))
      run!(ctx, reclaimed, inbox_opts: app_inbox_opts())

      assert [%{text: text}, %{text: text}] = calls(ctx)
      assert {:ok, %{inbox_platform: "telegram", state: "waiting"}} = get_heal(ctx, heal.id)
    end

    test "an inbox not keyed as a turn is gets the message and no history row", ctx do
      start_channel(ctx, [:ok])
      {_job, heal} = claimed_heal!(ctx)
      destination = Atom.to_string(ctx.channel)

      inbox_opts = [
        jobs_config: [
          default_delivery_target: %{"channel" => "slack", "channel_id" => destination}
        ],
        configured_owners: %{"slack" => destination}
      ]

      run!(ctx, heal, inbox_opts: inbox_opts)

      assert [%{text: _text}] = calls(ctx)
      assert {:ok, %{inbox_platform: "slack", state: "waiting"}} = get_heal(ctx, heal.id)
      assert [] = ConversationStore.get_history({"slack", destination, :root}, server: ctx.store)
    end

    test "with no inbox the delivery is a dead letter, logged, and nothing is sent", ctx do
      start_channel(ctx, [])
      {_job, heal} = claimed_heal!(ctx)

      {_result, log} =
        with_log(fn -> run!(ctx, heal, inbox_opts: [jobs_config: [], configured_owners: %{}]) end)

      assert log =~ heal.id
      assert calls(ctx) == []

      assert {:ok,
              %{delivery_status: "dead_letter", state: "waiting", last_delivery_error: error}} =
               get_heal(ctx, heal.id)

      assert error =~ "no_delivery_target"
    end

    # A message that never reached a send is this run's warning; the
    # delivery_failed step's own line would say it twice. This module is async
    # and the suite's level is :warning, so the absent line is proved through
    # the builder fed the event this run emitted.
    test "a message never sent is one line in the log, the run's warning", ctx do
      start_channel(ctx, [])
      {_job, heal} = claimed_heal!(ctx)
      TelemetryCapture.attach([@heal_event], heal_id: heal.id)
      gone = %{heal | lease_token: "lease_#{heal.id}_taken_by_a_later_pass"}

      {_result, log} = with_log(fn -> run!(ctx, gone) end)

      assert [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ heal.id))
      assert line =~ "Job heal #{heal.id}: its message was not sent (:lease_lost)"
      assert calls(ctx) == []

      assert_received {:telemetry, @heal_event, _measurements,
                       %{phase: "delivery_failed", dead_letter: false} = unsent}

      refute Map.has_key?(unsent, :attempts)
      assert JobTelemetry.heal_line("delivery_failed", unsent) == nil
    end

    # HEAL-3: an end before the send counts against the heal, except where
    # another run or a close now holds it.
    # A removed job takes its heal with it: the run's read of the job finds
    # none, and there is no row left to count on.
    test "a run whose job was removed before its send counts nothing, and says why", ctx do
      start_channel(ctx, [])
      {job, heal} = claimed_heal!(ctx)
      destination = Atom.to_string(ctx.channel)

      heal = %{
        heal
        | inbox_platform: "telegram",
          inbox_destination: destination,
          inbox_thread_scope: "root"
      }

      :ok = Repo.delete_scheduled_job_if_idle(job.id, server: ctx.repo)

      {_result, log} = with_log(fn -> run!(ctx, heal) end)

      assert log =~
               "Job heal #{heal.id}: its message was not sent (:not_found); its job was removed"

      refute log =~ "Job heal #{heal.id}: its delivery could not be recorded"
      assert calls(ctx) == []
    end

    # The reason a step returned is the engine log's, beside the attempt's own
    # line: the trace and the row's last error are not where an operator looks.
    test "an end before the send from an error a step returned is counted and logs that error",
         ctx do
      start_channel(ctx, [])
      {_job, heal} = claimed_heal!(ctx)
      fault = :"heal_run_repo_fault_#{System.unique_integer([:positive])}"
      start_supervised!({RepoFault, {fault, ctx.repo}})
      facts? = &match?({:job_heals, {:message_facts, _id}}, &1)
      :ok = RepoFault.arm(fault, facts?, {:error, :busy}, self())

      {_result, log} = with_log(fn -> run!(ctx, heal, repo: fault) end)

      assert_received {:repo_fault, :used, _request}
      assert log =~ "Job heal #{heal.id}: its message was not sent (:busy)"
      assert {:ok, %{state: "open", delivery_attempts: 1}} = get_heal(ctx, heal.id)
    end

    test "a run whose card's send was already concluded counts nothing", ctx do
      start_channel(ctx, [])
      destination = Atom.to_string(ctx.channel)
      origin = %{platform: "telegram", chat_id: destination, user_id: destination}
      %{heal: heal} = HealCards.waiting_card!(ctx.repo, origin, delivered: false)
      :ok = drop_card_token!(ctx, heal.id)

      {_result, log} = with_log(fn -> run!(ctx, heal) end)

      assert log =~ "Job heal #{heal.id}: its message was not sent (:card_concluded)"
      assert calls(ctx) == []
      assert {:ok, %{state: "diagnosing", delivery_attempts: 0}} = get_heal(ctx, heal.id)
    end

    # A run that ends between its mark and its history leaves a delivered
    # heal: the next pass finds nothing to send.
    test "delivered is marked before the history row, so a run ended between them never resends",
         ctx do
      start_channel(ctx, [:ok])
      held = :"held_store_#{System.unique_integer([:positive])}"
      start_supervised!({HeldStore, {held, self()}})
      {_job, heal} = claimed_heal!(ctx)

      pid = start_heal_run!(ctx, heal, conversation_store: held)
      ref = Process.monitor(pid)

      assert_receive {:history_write, _from, {:add_message, _key, "assistant", _text, _opts}}
      assert {:ok, %{delivery_status: "delivered", state: "waiting"}} = get_heal(ctx, heal.id)

      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      assert {:ok, nil} = claim(ctx, DateTime.add(@now, @lease_s * 2, :second))
      assert length(calls(ctx)) == 1
    end
  end

  # M106 §5.8, §5.9: a heal can send two messages, its first and its verdict.
  # A channel that keys a send (the app timeline, iMessage's ledger) answers a
  # repeated key as already sent, so each message has a key of its own, and
  # every retry of one message keeps that message's key.
  describe "the send key names the message" do
    test "the first message and the verdict are keyed apart; each retry keeps its own", ctx do
      start_channel(ctx, [
        {:error, {:transport, :timeout}},
        :ok,
        {:error, {:transport, :timeout}},
        :ok
      ])

      {job, heal} = claimed_heal!(ctx)
      :ok = decide_raise!(ctx, heal)
      {:ok, decided} = get_heal(ctx, heal.id)

      run!(ctx, decided)
      retry_at = DateTime.add(@now, 30, :second)
      {:ok, again} = claim(ctx, retry_at)
      run!(ctx, again, clock: fn -> retry_at end)
      assert {:ok, %{state: "watching"}} = get_heal(ctx, heal.id)

      failed_again = DateTime.add(@now, 3_600, :second)
      {:ok, {_run, _job, %{heal: {:verdict, _id}}}} = fail!(ctx, job, failed_again)
      verdict_at = DateTime.add(failed_again, 60, :second)
      {:ok, verdict} = claim(ctx, verdict_at)
      run!(ctx, verdict, clock: fn -> verdict_at end)
      verdict_retry_at = DateTime.add(verdict_at, 30, :second)
      {:ok, verdict_again} = claim(ctx, verdict_retry_at)
      run!(ctx, verdict_again, clock: fn -> verdict_retry_at end)

      keys = Enum.map(calls(ctx), &Keyword.fetch!(&1.opts, :proactive_key))
      assert [first, first, verdict_key, verdict_key] = keys
      assert first == "job_heal:" <> heal.id
      assert verdict_key == "job_heal:" <> heal.id <> ":verdict"
      assert {:ok, %{state: "closed", outcome: "still_failing"}} = get_heal(ctx, heal.id)
    end
  end

  describe "a failed send" do
    test "backs off by the ladder and resends the same text", ctx do
      start_channel(ctx, [{:error, {:transport, :timeout}}, {:error, {:http_status, 503}}, :ok])
      {_job, heal} = claimed_heal!(ctx)

      run!(ctx, heal)

      assert {:ok,
              %{state: "open", delivery_attempts: 1, next_delivery_at: next, message: text} =
                after_one} =
               get_heal(ctx, heal.id)

      assert DateTime.compare(next, DateTime.add(@now, 30, :second)) == :eq
      assert after_one.last_delivery_error =~ "timeout"
      assert after_one.delivery_status == "pending"

      assert {:ok, nil} = claim(ctx, DateTime.add(@now, 29, :second))
      second_at = DateTime.add(@now, 30, :second)
      {:ok, second} = claim(ctx, second_at)
      run!(ctx, second, clock: fn -> second_at end)

      assert {:ok, %{delivery_attempts: 2, next_delivery_at: next}} = get_heal(ctx, heal.id)
      assert DateTime.compare(next, DateTime.add(second_at, 60, :second)) == :eq

      third_at = DateTime.add(second_at, 60, :second)
      {:ok, third} = claim(ctx, third_at)
      run!(ctx, third, clock: fn -> third_at end)

      assert [%{text: ^text}, %{text: ^text}, %{text: ^text}] = calls(ctx)
      assert {:ok, %{state: "waiting", delivery_status: "delivered"}} = get_heal(ctx, heal.id)
    end

    test "a rate limit's wait is the floor", ctx do
      start_channel(ctx, [{:error, {:rate_limited, 90_000}}])
      {_job, heal} = claimed_heal!(ctx)
      run!(ctx, heal)

      assert {:ok, %{next_delivery_at: next, state: "open"}} = get_heal(ctx, heal.id)
      assert DateTime.compare(next, DateTime.add(@now, 90, :second)) == :eq
    end

    test "a dead letter on an error no wait clears, at the attempt cap and after a day", ctx do
      # The claimed row is what the run reads: a heal at its 19th attempt, or
      # one opened a day ago, as the claim would hand it over.
      for {script, as_claimed} <- [
            {[{:error, {:permanent, :invalid_destination}}], & &1},
            {[{:error, {:transport, :timeout}}], &%{&1 | delivery_attempts: 19}},
            {[{:error, {:transport, :timeout}}],
             &%{&1 | opened_at: DateTime.add(@now, -86_400, :second)}}
          ] do
        channel = :"job_heal_run_channel_#{System.unique_integer([:positive])}"
        ctx = %{ctx | channel: channel}
        start_channel(ctx, script)
        {_job, heal} = claimed_heal!(ctx)

        TelemetryCapture.attach([@heal_event], heal_id: heal.id)
        {_result, _log} = with_log(fn -> run!(ctx, as_claimed.(heal)) end)

        assert {:ok, %{delivery_status: "dead_letter", state: "waiting"}} = get_heal(ctx, heal.id)

        assert_received {:telemetry, @heal_event, _measurements,
                         %{phase: "delivery_failed", dead_letter: true}}
      end
    end
  end

  # HEAL-2: a clean run of the job closes its heal whatever the heal run is
  # doing, and a send is outside any transaction. So the run reads the heal
  # just before each send, and one that is no longer its own gets nothing
  # more: no send, no mark, no history row, no rerun, and no attempt counted.
  describe "a heal read before each send" do
    test "closed after the run's last write under its lease: nothing is sent, marked, kept " <>
           "or asked for",
         ctx do
      start_channel(ctx, [:ok])
      {job, heal} = claimed_heal!(ctx)
      heal = decide!(ctx, heal, "rerun")
      TelemetryCapture.attach([@heal_event], heal_id: heal.id)
      nobody = :"job_heal_run_no_scheduler_#{System.unique_integer([:positive])}"

      {_result, log} =
        with_log(fn ->
          repo = AskedRepo.name(ctx.repo)
          pid = start_heal_run!(ctx, heal, repo: repo, scheduler: nobody)
          ref = Process.monitor(pid)

          # The message is stored, the run's last write before a text's send.
          asked = asked_once_stored!(ctx, heal.id)
          {:ok, _settled} = HealCards.settle_ok!(ctx.repo, job, DateTime.add(@now, 60, :second))
          AskedRepo.let_on(asked)
          assert :normal = let_on_to_the_end!(ref)
        end)

      assert calls(ctx) == []

      assert {:ok,
              %{
                state: "closed",
                outcome: "healed",
                delivery_status: "pending",
                delivered_at: nil,
                delivery_attempts: 0,
                rerun_at: nil,
                rerun_outcome: nil
              }} = get_heal(ctx, heal.id)

      key = {"telegram", Atom.to_string(ctx.channel), :root}
      assert [] = ConversationStore.get_history(key, server: ctx.store)
      assert [%{phase: "delivery_failed", dead_letter: false}] = heal_events()

      assert log =~
               "Job heal #{heal.id}: its message was not sent (:lease_lost); another run or " <>
                 "a close holds the heal now, so this run counts nothing"
    end

    # A retried text makes no write under its lease before its send: the read
    # is all that stands between a heal closed since the claim and its send.
    test "a retry whose heal closed after its claim sends nothing more and counts nothing",
         ctx do
      start_channel(ctx, [{:error, {:transport, :timeout}}, :ok])
      {job, heal} = claimed_heal!(ctx)
      run!(ctx, heal)
      assert {:ok, %{state: "open", delivery_attempts: 1}} = get_heal(ctx, heal.id)

      retry_at = DateTime.add(@now, 30, :second)
      {:ok, reclaimed} = claim(ctx, retry_at)
      {:ok, _settled} = HealCards.settle_ok!(ctx.repo, job, retry_at)

      {_result, log} = with_log(fn -> run!(ctx, reclaimed, clock: fn -> retry_at end) end)

      assert [%{text: _the_first_attempt}] = calls(ctx)

      assert {:ok,
              %{
                state: "closed",
                outcome: "healed",
                delivery_status: "pending",
                delivery_attempts: 1
              }} = get_heal(ctx, heal.id)

      assert log =~ "Job heal #{heal.id}: its message was not sent (:lease_lost)"
      refute log =~ ~r/Job heal #{heal.id}: [^\n]*the attempt is counted/
    end

    test "a retry whose lease a later claim took sends nothing", ctx do
      start_channel(ctx, [{:error, {:transport, :timeout}}, :ok])
      {_job, heal} = claimed_heal!(ctx)
      run!(ctx, heal)

      retry_at = DateTime.add(@now, 30, :second)
      {:ok, stale} = claim(ctx, retry_at)
      # Its lease runs out, and a later pass takes the heal under a new token.
      {:ok, %{lease_token: token}} = claim(ctx, DateTime.add(retry_at, @lease_s, :second))
      assert token != stale.lease_token

      {_result, _log} = with_log(fn -> run!(ctx, stale, clock: fn -> retry_at end) end)

      assert [%{text: _the_first_attempt}] = calls(ctx)

      assert {:ok, %{state: "diagnosing", lease_token: ^token, delivery_attempts: 1}} =
               get_heal(ctx, heal.id)
    end

    # M106 §8: in the app the row and then the card are two sends, each with
    # its own read.
    test "in the app, a heal closed between its row and its card sends no card, and the line " <>
           "follows the row",
         ctx do
      app = %{ctx | channel: @app_channel}
      destination = Atom.to_string(@app_channel)
      origin = %{platform: "companion", chat_id: destination, user_id: "app"}
      %{job: job, heal: heal} = HealCards.waiting_card!(ctx.repo, origin, delivered: false)
      sent_at = HealCards.delivered_at()
      # The job's next run lands clean while the channel holds the row.
      during_row = clean_run_during_send(ctx, job, DateTime.add(sent_at, 60, :second))
      start_channel(app, [during_row, :ok])

      {_result, log} =
        with_log(fn ->
          run!(ctx, heal,
            inbox_opts: app_inbox_opts(),
            card_sender: &ScriptedChannel.send_card/2,
            heal_card_opts: [app_card_listener: card_listener(@app_channel)],
            clock: fn -> sent_at end
          )
        end)

      # The row went out, so the line that the job has since run follows it
      # (below); the card never does, so the app has no card to be told of.
      assert [%{text: row} = sent, %{text: line} = followed] = calls(app)
      refute Map.has_key?(sent, :spec)
      refute Map.has_key?(followed, :spec)
      assert row =~ "Answer it on its card"

      assert line =~
               ~s(Job "#{job.name}" has since run without an error, on Tuesday, March 4, 2031)

      assert String.ends_with?(line, "\nThe change Fermix proposed is closed.")
      refute_received {:card_ended, _profile, _id, _outcome, _sends}

      # Only the row went out: the history holds the row, its note left out,
      # then the line.
      {:ok, %{note: note}} = get_heal(ctx, heal.id)
      kept = HealMessage.history_copy(row, note)
      assert [%{content: ^kept}, %{content: ^line}] = history(app)

      assert {:ok,
              %{
                state: "closed",
                outcome: "healed",
                delivery_status: "pending",
                delivery_attempts: 0
              }} = get_heal(ctx, heal.id)

      # The row is the message in the app, and it went out.
      assert log =~
               "Job heal #{heal.id}: its message was sent, but its lease was lost before the " <>
                 "delivery was marked"

      refute log =~ "Job heal #{heal.id}: its message was not sent"
    end

    # A read the store could not answer is a step that returned an error
    # before the send: an attempt that did not deliver, counted as any is.
    test "a read the store could not answer ends the attempt unsent, and counts it", ctx do
      start_channel(ctx, [:ok])
      {_job, heal} = claimed_heal!(ctx)
      heal = decide!(ctx, heal, "tell")
      fault = :"heal_run_repo_fault_#{System.unique_integer([:positive])}"
      start_supervised!({RepoFault, {fault, ctx.repo}})
      :ok = RepoFault.arm(fault, &match?({:job_heals, {:get, _id}}, &1), {:error, :busy}, self())

      {_result, log} = with_log(fn -> run!(ctx, heal, repo: fault) end)

      assert_received {:repo_fault, :used, _request}
      assert calls(ctx) == []

      assert log =~
               "Job heal #{heal.id}: its message was not sent (:busy); the attempt is counted"

      assert {:ok, %{state: "open", delivery_attempts: 1}} = get_heal(ctx, heal.id)
    end
  end

  # HEAL-2, what a read cannot close: a clean run that closes the heal while
  # the channel holds the send. The owner is then told of a failure that is
  # over, so one line follows where the message went, saying what holds now.
  describe "a message a clean run overtook" do
    test "is followed by one line under its own key, both kept in history, and traced", ctx do
      {job, heal} = claimed_heal!(ctx)
      :ok = next_run!(ctx, job, ~U[2026-11-20 08:00:00.000000Z])
      heal = decide!(ctx, heal, "tell")
      TelemetryCapture.attach([@heal_event], heal_id: heal.id)
      healed_at = DateTime.add(@now, 60, :second)
      start_channel(ctx, [clean_run_during_send(ctx, job, healed_at), :ok])

      {_result, _log} = with_log(fn -> run!(ctx, heal) end)

      line =
        ~s(Job "#{job.name}" has since run without an error, on Friday, November 20, 2026 ) <>
          "at 7:31 AM WET.\nIt runs next on Friday, November 20, 2026 at 8:00 AM WET."

      assert [%{text: message}, %{text: ^line, opts: opts}] = calls(ctx)
      assert message =~ ~s(Job "#{job.name}" failed on)
      assert Keyword.fetch!(opts, :proactive_key) == "job_heal:#{heal.id}:recovered"
      assert Keyword.fetch!(opts, :link_previews) == false
      assert Keyword.fetch!(opts, :origin) == %{"kind" => "job", "name" => job.name}

      # The message's mark was refused, and it was still sent: history holds
      # what the owner holds, the message and then the line.
      assert [%{role: "assistant", content: ^message}, %{role: "assistant", content: ^line}] =
               history(ctx)

      assert [%{phase: "delivered", outcome: "healed", platform: "telegram"}] = heal_events()

      # The closed heal's row stays as the clean run left it.
      assert {:ok,
              %{
                state: "closed",
                outcome: "healed",
                delivery_status: "pending",
                delivered_at: nil
              }} = get_heal(ctx, heal.id)
    end

    test "one line per heal: no later claim takes it, and its run started again sends nothing",
         ctx do
      {job, heal} = claimed_heal!(ctx)
      heal = decide!(ctx, heal, "tell")
      start_channel(ctx, [clean_run_during_send(ctx, job, DateTime.add(@now, 60, :second)), :ok])
      {_result, _log} = with_log(fn -> run!(ctx, heal) end)
      assert [_message, %{text: line}] = calls(ctx)
      assert line =~ "has since run without an error"

      assert [%{content: message}, %{content: ^line}] = history(ctx)

      assert {:ok, nil} = claim(ctx, DateTime.add(@now, 86_400, :second))
      {_result, _log} = with_log(fn -> run!(ctx, heal) end)
      assert [_message, %{text: ^line}] = calls(ctx)
      # A closed heal is never claimed again, so its rows are written once.
      assert [%{content: ^message}, %{content: ^line}] = history(ctx)
    end

    # A concluding write finds the lease lost to a close or to a later
    # claim; only a clean run's close is followed by the line.
    test "a message whose lease a later claim took while it was on its way gets no line", ctx do
      {_job, heal} = claimed_heal!(ctx)
      heal = decide!(ctx, heal, "tell")
      TelemetryCapture.attach([@heal_event], heal_id: heal.id)
      repo = ctx.repo
      lease_out = DateTime.add(@now, @lease_s, :second)
      claim_again = {:claim, lease_out, DateTime.add(lease_out, @lease_s, :second)}

      during_send = fn ->
        {:ok, %{state: "diagnosing"}} = Repo.job_heals_call(claim_again, server: repo)
        :ok
      end

      start_channel(ctx, [during_send, :ok])
      {_result, log} = with_log(fn -> run!(ctx, heal) end)

      assert [%{text: message}] = calls(ctx)
      assert message =~ "failed on"
      assert [] = heal_events()

      assert log =~
               "Job heal #{heal.id}: its message was sent, but its lease was lost before the " <>
                 "delivery was marked"

      refute log =~ ~r/Job heal #{heal.id}: [^\n]*a clean run has since closed it/
      # The run that holds the lease now marks its own send and writes its row.
      assert [] = history(ctx)

      assert {:ok, %{state: "diagnosing", delivery_status: "pending", outcome: nil}} =
               get_heal(ctx, heal.id)
    end

    # The mark is refused because the heal's row can take no mark, not because
    # the message did not land: whatever closed the heal, history holds what
    # was sent. Only a clean run's close is followed by the line. A heal run's
    # live lease keeps every close but a clean run's out, so the others are
    # written beside the Repo, as a close writes them.
    for outcome <- ["still_failing", "skipped", "expired", "superseded"] do
      @outcome outcome
      test "closed #{outcome} while its message was on its way: the message's row, no line",
           ctx do
        {_job, heal} = claimed_heal!(ctx)
        heal = decide!(ctx, heal, "tell")
        TelemetryCapture.attach([@heal_event], heal_id: heal.id)
        closed_at = DateTime.add(@now, 60, :second)
        start_channel(ctx, [close_beside_repo(ctx, heal.id, @outcome, closed_at)])

        {_result, log} = with_log(fn -> run!(ctx, heal) end)

        assert [%{text: message}] = calls(ctx)
        assert [%{content: ^message}] = history(ctx)
        assert [] = heal_events()
        refute log =~ ~r/Job heal #{heal.id}: [^\n]*line/

        assert {:ok, %{state: "closed", outcome: @outcome, delivery_status: "pending"}} =
                 get_heal(ctx, heal.id)
      end
    end

    test "a heal whose read after the refused mark fails keeps no row and gets no line", ctx do
      {job, heal} = claimed_heal!(ctx)
      heal = decide!(ctx, heal, "tell")
      fault = :"heal_run_repo_fault_#{System.unique_integer([:positive])}"
      start_supervised!({RepoFault, {fault, ctx.repo}})
      test_pid = self()
      close = clean_run_during_send(ctx, job, DateTime.add(@now, 60, :second))

      # The clean run lands while the channel holds the send, and the next
      # read of the heal (the one after the refused mark) fails.
      during_send = fn ->
        :ok = close.()
        get? = &match?({:job_heals, {:get, _id}}, &1)
        :ok = RepoFault.arm(fault, get?, {:error, :busy}, test_pid)
      end

      start_channel(ctx, [during_send])
      {_result, log} = with_log(fn -> run!(ctx, heal, repo: fault) end)

      assert_received {:repo_fault, :used, {:job_heals, {:get, _id}}}
      assert [%{text: _message}] = calls(ctx)
      assert [] = history(ctx)

      assert log =~
               "Job heal #{heal.id}: whether its heal was closed could not be read (:busy), so " <>
                 "its message is not kept in history and no line follows"

      assert {:ok, %{state: "closed", outcome: "healed"}} = get_heal(ctx, heal.id)
    end

    # The store itself can refuse a mark, as well as a lost lease. Either
    # way the run reads the heal: one found closed keeps what was sent and,
    # closed healed, gets its line; one still open is left to a later pass.
    test "a mark the store could not take, on a heal a clean run closed: the message's row, " <>
           "then the line",
         ctx do
      {job, heal} = claimed_heal!(ctx)
      heal = decide!(ctx, heal, "tell")
      TelemetryCapture.attach([@heal_event], heal_id: heal.id)
      {fault, refuse_mark} = unmarking_repo!(ctx)
      close = clean_run_during_send(ctx, job, DateTime.add(@now, 60, :second))

      # The clean run lands while the channel holds the send, whose mark the
      # store then refuses.
      during_send = fn ->
        :ok = close.()
        refuse_mark.()
      end

      start_channel(ctx, [during_send, :ok])

      {_result, log} = with_log(fn -> run!(ctx, heal, repo: fault) end)

      assert_received {:repo_fault, :used, {:job_heals, {:delivered, _id, _token, _at}}}
      assert [%{text: message}, %{text: line, opts: opts}] = calls(ctx)
      assert line =~ "has since run without an error"
      assert Keyword.fetch!(opts, :proactive_key) == "job_heal:#{heal.id}:recovered"
      assert [%{content: ^message}, %{content: ^line}] = history(ctx)
      assert [%{phase: "delivered", outcome: "healed"}] = heal_events()

      assert log =~
               "Job heal #{heal.id}: its message was sent, but the delivery could not be " <>
                 "marked (:busy): the heal was closed, so nothing sends it again"

      refute log =~ ~r/Job heal #{heal.id}: [^\n]*a later pass may send it again/
    end

    test "a mark the store could not take, on a heal closed another way: the message's row, " <>
           "no line",
         ctx do
      {_job, heal} = claimed_heal!(ctx)
      heal = decide!(ctx, heal, "tell")
      TelemetryCapture.attach([@heal_event], heal_id: heal.id)
      {fault, refuse_mark} = unmarking_repo!(ctx)
      close = close_beside_repo(ctx, heal.id, "expired", DateTime.add(@now, 60, :second))

      during_send = fn ->
        :ok = close.()
        refuse_mark.()
      end

      start_channel(ctx, [during_send])

      {_result, log} = with_log(fn -> run!(ctx, heal, repo: fault) end)

      assert_received {:repo_fault, :used, {:job_heals, {:delivered, _id, _token, _at}}}
      assert [%{text: message}] = calls(ctx)
      assert [%{content: ^message}] = history(ctx)
      assert [] = heal_events()

      assert log =~
               "Job heal #{heal.id}: its message was sent, but the delivery could not be " <>
                 "marked (:busy): the heal was closed, so nothing sends it again"
    end

    test "a mark the store could not take on an open heal is as before: nothing kept, no " <>
           "line, and a later pass sends it again",
         ctx do
      {_job, heal} = claimed_heal!(ctx)
      heal = decide!(ctx, heal, "tell")
      TelemetryCapture.attach([@heal_event], heal_id: heal.id)
      {fault, refuse_mark} = unmarking_repo!(ctx)
      start_channel(ctx, [refuse_mark, :ok])

      {_result, log} = with_log(fn -> run!(ctx, heal, repo: fault) end)

      assert_received {:repo_fault, :used, {:job_heals, {:delivered, _id, _token, _at}}}
      assert [%{text: message}] = calls(ctx)
      assert [] = history(ctx)
      assert [] = heal_events()

      assert log =~
               "Job heal #{heal.id}: its message was sent, but the delivery could not be " <>
                 "marked (:busy), so a later pass may send it again"

      token = heal.lease_token

      assert {:ok, %{state: "diagnosing", delivery_status: "pending", lease_token: ^token}} =
               get_heal(ctx, heal.id)

      # Its lease runs out, and the pass that claims it then sends it again.
      later = DateTime.add(@now, @lease_s, :second)
      {:ok, reclaimed} = claim(ctx, later)
      run!(ctx, reclaimed, clock: fn -> later end)

      assert [%{text: ^message}, %{text: ^message}] = calls(ctx)
      assert [%{content: ^message}] = history(ctx)
      assert {:ok, %{state: "waiting", delivery_status: "delivered"}} = get_heal(ctx, heal.id)
    end

    test "a mark the store could not take, then a read it could not answer: nothing is " <>
           "kept, and the log holds whichever the heal is",
         ctx do
      {_job, heal} = claimed_heal!(ctx)
      heal = decide!(ctx, heal, "tell")
      {fault, refuse_mark} = unmarking_repo!(ctx)
      test_pid = self()

      during_send = fn ->
        :ok = refuse_mark.()
        get? = &match?({:job_heals, {:get, _id}}, &1)
        RepoFault.arm(fault, get?, {:error, :busy}, test_pid)
      end

      start_channel(ctx, [during_send])
      {_result, log} = with_log(fn -> run!(ctx, heal, repo: fault) end)

      assert_received {:repo_fault, :used, {:job_heals, {:delivered, _id, _token, _at}}}
      assert_received {:repo_fault, :used, {:job_heals, {:get, _id}}}
      assert [%{text: _message}] = calls(ctx)
      assert [] = history(ctx)

      assert log =~
               "Job heal #{heal.id}: its message was sent, but the delivery could not be " <>
                 "marked (:busy), and whether its heal was closed could not be read (:busy): " <>
                 "if it is still open a later pass may send it again, and if it was closed " <>
                 "its message is not kept in history and no line follows"

      refute log =~ ~r/Job heal #{heal.id}: [^\n]*so a later pass may send it again/
    end

    test "the line goes to the inbox the heal holds, never one resolved again", ctx do
      {job, heal} = claimed_heal!(ctx)
      retry_at = DateTime.add(@now, 30, :second)

      start_channel(ctx, [
        {:error, {:transport, :timeout}},
        clean_run_during_send(ctx, job, retry_at),
        :ok
      ])

      run!(ctx, heal)
      {:ok, reclaimed} = claim(ctx, retry_at)

      # The owner's configured inbox moved since the heal chose its own.
      {_result, _log} =
        with_log(fn ->
          run!(ctx, reclaimed,
            clock: fn -> retry_at end,
            inbox_opts: owners_on("signal", "elsewhere")
          )
        end)

      assert [%{text: message}, %{text: message}, %{text: line}] = calls(ctx)
      assert line =~ "has since run without an error"
    end

    # The heal run's own pause is written before its send, and the clean run
    # that then closes the heal leaves the job paused.
    test "says the job is paused when that is how the clean run left it", ctx do
      {job, heal} = claimed_heal!(ctx)
      run = claim_run!(ctx, job, @now)
      {:ok, _paused} = Registry.pause_job(job.id, repo: ctx.repo, scheduler: nil)
      heal = decide!(ctx, heal, "pause")
      healed_at = DateTime.add(@now, 60, :second)
      repo = ctx.repo

      during_send = fn ->
        attrs =
          Map.merge(run, %{
            status: "ok",
            completed_at: healed_at,
            updated_at: healed_at,
            final_response: "ok"
          })

        {:ok, {_run, _job, %{healed: [_heal]}}} = Repo.settle_job_run(attrs, :ok, server: repo)
        :ok
      end

      start_channel(ctx, [during_send, :ok])
      {_result, _log} = with_log(fn -> run!(ctx, heal) end)

      assert [%{text: message}, %{text: line}] = calls(ctx)
      assert message =~ "Fermix paused it; it will not run until you resume it."

      assert line ==
               ~s(Job "#{job.name}" has since run without an error, on Friday, November 20, ) <>
                 "2026 at 7:31 AM WET.\nIt is paused."
    end

    test "after a proposal's card in a chat, the line says the proposed change is closed",
         ctx do
      destination = Atom.to_string(ctx.channel)
      origin = %{platform: "telegram", chat_id: destination, user_id: destination}
      %{job: job, heal: heal} = HealCards.waiting_card!(ctx.repo, origin, delivered: false)
      :ok = next_run!(ctx, job, ~U[2031-03-04 08:00:00.000000Z])
      sent_at = HealCards.delivered_at()
      during_card = clean_run_during_send(ctx, job, DateTime.add(sent_at, 60, :second))
      start_channel(ctx, [during_card, :ok])

      {_result, _log} =
        with_log(fn ->
          run!(ctx, heal,
            card_sender: &ScriptedChannel.send_card/2,
            heal_card_opts: [app_card_listener: card_listener(ctx.channel)],
            clock: fn -> sent_at end
          )
        end)

      assert [%{spec: %{kind: :job_change} = spec}, %{text: line, opts: opts}] = calls(ctx)

      assert line ==
               ~s(Job "#{job.name}" has since run without an error, on Tuesday, March 4, 2031 ) <>
                 "at 7:31 AM WET.\nIt runs next on Tuesday, March 4, 2031 at 8:00 AM WET.\n" <>
                 "The change Fermix proposed is closed."

      assert Keyword.fetch!(opts, :proactive_key) == "job_heal:#{heal.id}:recovered"
      assert spec.proactive_key == "job_heal:#{heal.id}"

      # The card's row as a delivered card's is kept: its lines and detail,
      # the run's note left out. Then the line.
      {:ok, %{note: note}} = get_heal(ctx, heal.id)
      kept = HealMessage.history_copy(HealCard.history_text(spec), note)
      assert [%{content: ^kept}, %{content: ^line}] = history(ctx)
      refute kept =~ note
      assert kept =~ "Fermix's reading: sent to the owner with this message; it is not kept"

      # A chat's card is told nothing: the line is what tells the owner.
      refute_received {:card_ended, _profile, _id, _outcome, _sends}
      assert {:ok, %{state: "closed", outcome: "healed"}} = get_heal(ctx, heal.id)
    end

    # M106 §8: the settle tells the app a card ended when it closes the heal,
    # which here is before the card arrived, so an app would go on showing it.
    test "in the app, the card that went out is told it ended, and the line follows", ctx do
      app = %{ctx | channel: @app_channel}
      destination = Atom.to_string(@app_channel)
      origin = %{platform: "companion", chat_id: destination, user_id: "app"}
      %{job: job, heal: heal} = HealCards.waiting_card!(ctx.repo, origin, delivered: false)
      sent_at = HealCards.delivered_at()
      during_card = clean_run_during_send(ctx, job, DateTime.add(sent_at, 60, :second))
      start_channel(app, [:ok, during_card, :ok])

      {_result, _log} =
        with_log(fn ->
          run!(ctx, heal,
            inbox_opts: app_inbox_opts(),
            card_sender: &ScriptedChannel.send_card/2,
            heal_card_opts: [app_card_listener: card_listener(@app_channel)],
            clock: fn -> sent_at end
          )
        end)

      assert [%{text: row}, %{spec: %{token: token}}, %{text: line} = followed] = calls(app)
      assert row =~ "Answer it on its card"
      assert token == heal.id
      refute Map.has_key?(followed, :spec)

      assert line =~
               ~s(Job "#{job.name}" has since run without an error, on Tuesday, March 4, 2031)

      assert String.ends_with?(line, "\nThe change Fermix proposed is closed.")

      # Row and card went out: the history holds what a delivered card's
      # does (its lines and detail, the note left out), then the line.
      {:ok, %{message: message, change: change, note: note}} = get_heal(ctx, heal.id)
      shown = message |> String.split("\n") |> HealCard.card(change)
      kept = HealMessage.history_copy(HealCard.history_text(shown), note)
      assert [%{content: ^kept}, %{content: ^line}] = history(app)

      # Told once, after the card's send returned and before the line's.
      assert_received {:card_ended, ^destination, id, :expired, 2}
      assert id == heal.id
      refute_received {:card_ended, _profile, _id, _outcome, _sends}
    end

    # M106 §8: in the app the row is a confirmed send of its own. Whatever
    # stops its card, a run that then finds the heal closed keeps the row in
    # history and follows it, as when the card's read finds the lease lost.
    test "in the app, a row whose card's send failed on a heal a clean run closed is kept, " <>
           "and the line follows",
         ctx do
      %{app: app, job: job, heal: heal, sent_at: sent_at} = app_proposal!(ctx)
      TelemetryCapture.attach([@heal_event], heal_id: heal.id)
      close = clean_run_during_send(ctx, job, DateTime.add(sent_at, 60, :second))

      # The clean run lands while the channel holds the card, whose send fails.
      during_card = fn ->
        :ok = close.()
        {:error, {:transport, :timeout}}
      end

      start_channel(app, [:ok, during_card, :ok])
      {_result, log} = with_log(fn -> run_app!(ctx, heal, sent_at) end)

      assert [%{text: row}, %{spec: %{kind: :job_change}}, %{text: line} = followed] = calls(app)
      refute Map.has_key?(followed, :spec)

      assert line =~
               ~s(Job "#{job.name}" has since run without an error, on Tuesday, March 4, 2031)

      assert String.ends_with?(line, "\nThe change Fermix proposed is closed.")

      # The card did not go out, so no end is announced for it.
      refute_received {:card_ended, _profile, _id, _outcome, _sends}

      {:ok, %{note: note}} = get_heal(ctx, heal.id)
      kept = HealMessage.history_copy(row, note)
      assert [%{content: ^kept}, %{content: ^line}] = history(app)
      refute kept =~ note
      assert [%{phase: "delivered", outcome: "healed", platform: "companion"}] = heal_events()

      assert {:ok, %{state: "closed", outcome: "healed", delivery_attempts: 0}} =
               get_heal(ctx, heal.id)

      assert log =~
               "Job heal #{heal.id}: its message was sent, but its lease was lost before the " <>
                 "delivery was marked"

      refute log =~ "Job heal #{heal.id}: its delivery could not be recorded"
    end

    test "in the app, a row whose card's read the store could not answer, on a heal a clean " <>
           "run closed, is kept, and the line follows",
         ctx do
      %{app: app, job: job, heal: heal, sent_at: sent_at} = app_proposal!(ctx)
      fault = :"heal_run_repo_fault_#{System.unique_integer([:positive])}"
      start_supervised!({RepoFault, {fault, ctx.repo}})
      test_pid = self()
      close = clean_run_during_send(ctx, job, DateTime.add(sent_at, 60, :second))

      # The clean run lands while the channel holds the row, and the read
      # before the card is one the store cannot answer.
      during_row = fn ->
        :ok = close.()
        get? = &match?({:job_heals, {:get, _id}}, &1)
        :ok = RepoFault.arm(fault, get?, {:error, :busy}, test_pid)
      end

      start_channel(app, [during_row, :ok])
      {_result, log} = with_log(fn -> run_app!(ctx, heal, sent_at, repo: fault) end)

      assert_received {:repo_fault, :used, {:job_heals, {:get, _id}}}
      assert [%{text: row} = sent, %{text: line} = followed] = calls(app)
      refute Map.has_key?(sent, :spec)
      refute Map.has_key?(followed, :spec)
      assert row =~ "Answer it on its card"
      assert String.ends_with?(line, "\nThe change Fermix proposed is closed.")
      refute_received {:card_ended, _profile, _id, _outcome, _sends}

      {:ok, %{note: note}} = get_heal(ctx, heal.id)
      kept = HealMessage.history_copy(row, note)
      assert [%{content: ^kept}, %{content: ^line}] = history(app)

      assert {:ok, %{state: "closed", outcome: "healed", delivery_attempts: 0}} =
               get_heal(ctx, heal.id)

      # The row was sent and no attempt was counted, and the log says neither
      # that the message was not sent nor that an attempt was counted.
      assert log =~
               "Job heal #{heal.id}: its message was sent, but its lease was lost before the " <>
                 "delivery was marked"

      refute log =~ "Job heal #{heal.id}: its message was not sent"
      refute log =~ ~r/Job heal #{heal.id}: [^\n]*the attempt is counted/
      refute log =~ "Job heal #{heal.id}: its delivery could not be recorded"
    end

    # On a heal still the run's, a card stopped after its row is an attempt
    # that did not deliver, counted as any: the next attempt sends the card.
    test "in the app, a card's read the store could not answer on an open heal is counted, " <>
           "and the log says the row went out",
         ctx do
      %{app: app, heal: heal, sent_at: sent_at} = app_proposal!(ctx)
      fault = :"heal_run_repo_fault_#{System.unique_integer([:positive])}"
      start_supervised!({RepoFault, {fault, ctx.repo}})
      test_pid = self()
      get? = &match?({:job_heals, {:get, _id}}, &1)
      # Armed while the channel holds the row, so it is the card's read it meets.
      start_channel(app, [fn -> RepoFault.arm(fault, get?, {:error, :busy}, test_pid) end])

      {_result, log} = with_log(fn -> run_app!(ctx, heal, sent_at, repo: fault) end)

      assert_received {:repo_fault, :used, {:job_heals, {:get, _id}}}
      assert [%{text: row}] = calls(app)
      assert row =~ "Answer it on its card"
      assert [] = history(app)
      refute_received {:card_ended, _profile, _id, _outcome, _sends}
      assert {:ok, %{state: "open", delivery_attempts: 1}} = get_heal(ctx, heal.id)

      assert log =~
               "Job heal #{heal.id}: its row was sent, and its card was not (:busy); the " <>
                 "attempt is counted"

      refute log =~ "Job heal #{heal.id}: its message was not sent"
    end

    test "in the app, a card whose send failed on an open heal is counted, with nothing kept " <>
           "and no line",
         ctx do
      %{app: app, heal: heal, sent_at: sent_at} = app_proposal!(ctx)
      TelemetryCapture.attach([@heal_event], heal_id: heal.id)
      start_channel(app, [:ok, {:error, {:transport, :timeout}}])

      {_result, _log} = with_log(fn -> run_app!(ctx, heal, sent_at) end)

      assert [%{text: _row}, %{spec: %{kind: :job_change}}] = calls(app)
      assert [] = history(app)
      refute_received {:card_ended, _profile, _id, _outcome, _sends}
      assert [%{phase: "delivery_failed", dead_letter: false, attempts: 1}] = heal_events()
      assert {:ok, %{state: "open", delivery_attempts: 1}} = get_heal(ctx, heal.id)
    end

    test "a verdict overtaken gets the same line, under the line's key", ctx do
      {job, heal} = claimed_heal!(ctx)
      :ok = decide_raise!(ctx, heal)
      {:ok, decided} = get_heal(ctx, heal.id)
      failed_again = DateTime.add(@now, 3_600, :second)
      verdict_at = DateTime.add(failed_again, 60, :second)
      healed_at = DateTime.add(verdict_at, 60, :second)
      start_channel(ctx, [:ok, clean_run_during_send(ctx, job, healed_at), :ok])

      run!(ctx, decided)
      {:ok, {_run, _job, %{heal: {:verdict, _id}}}} = fail!(ctx, job, failed_again)
      {:ok, verdict} = claim(ctx, verdict_at)
      {_result, _log} = with_log(fn -> run!(ctx, verdict, clock: fn -> verdict_at end) end)

      assert [%{opts: first}, %{text: said, opts: second}, %{text: line, opts: third}] =
               calls(ctx)

      assert said =~ "is still failing after Fermix raised its time limit"
      assert line =~ ~s(Job "#{job.name}" has since run without an error, on Friday, November 20)

      assert Enum.map([first, second, third], &Keyword.fetch!(&1, :proactive_key)) == [
               "job_heal:#{heal.id}",
               "job_heal:#{heal.id}:verdict",
               "job_heal:#{heal.id}:recovered"
             ]

      assert {:ok, %{state: "closed", outcome: "healed"}} = get_heal(ctx, heal.id)
    end

    # One attempt and no ladder: the attempts a ladder counts are the closed
    # heal's.
    test "a line that could not be sent is traced and logged, and nothing sends it again",
         ctx do
      {job, heal} = claimed_heal!(ctx)
      heal = decide!(ctx, heal, "tell")
      TelemetryCapture.attach([@heal_event], heal_id: heal.id)
      healed_at = DateTime.add(@now, 60, :second)

      start_channel(ctx, [
        clean_run_during_send(ctx, job, healed_at),
        {:error, {:transport, :timeout}}
      ])

      {_result, log} = with_log(fn -> run!(ctx, heal) end)

      assert [_message, %{text: line}] = calls(ctx)
      assert line =~ "has since run without an error"

      assert [%{phase: "delivery_failed", outcome: "healed", dead_letter: false} = failed] =
               heal_events()

      refute Map.has_key?(failed, :attempts)
      assert failed.error =~ "timeout"

      assert log =~
               "Job heal #{heal.id}: a clean run has since closed it, and the line saying so " <>
                 "could not be sent"

      # The message reached the owner, the line did not: history holds the
      # message alone.
      assert [%{content: message}] = history(ctx)
      assert message =~ "failed on"

      assert {:ok, %{state: "closed", outcome: "healed", delivery_attempts: 0}} =
               get_heal(ctx, heal.id)

      assert {:ok, nil} = claim(ctx, DateTime.add(@now, 86_400, :second))
    end

    # Each kind of heal a clean run can close gets the line of what that close
    # proved (`JobHealsSql.proves?/2`): any ok run on a provider closes the
    # provider's heal; a run in which the named tool worked closes a job's heal
    # about that tool, and a plugin's.
    @healed_when "Friday, November 20, 2026 at 7:31 AM WET"

    for kind <- [:provider, :tool, :plugin] do
      @kind kind
      test "a #{kind} heal's message a clean run overtook is followed by its own line", ctx do
        %{job: job, heal: heal} = fixture = kind_heal!(ctx, @kind)
        TelemetryCapture.attach([@heal_event], heal_id: heal.id)
        healed_at = DateTime.add(@now, 60, :second)
        start_channel(ctx, [settle_clean(ctx, fixture, healed_at), :ok])

        {_result, _log} = with_log(fn -> run!(ctx, heal) end)

        assert [%{text: message}, %{text: line, opts: opts}] = calls(ctx)
        assert message =~ kind_message(@kind)
        assert line_of_kind?(@kind, line, job)
        assert Keyword.fetch!(opts, :proactive_key) == "job_heal:#{heal.id}:recovered"
        assert [%{content: ^message}, %{content: ^line}] = history(ctx)
        assert [%{phase: "delivered", outcome: "healed"}] = heal_events()
        assert {:ok, %{state: "closed", outcome: "healed"}} = get_heal(ctx, heal.id)
      end

      test "a #{kind} heal closed expired while its message was on its way gets its row, no line",
           ctx do
        %{heal: heal} = kind_heal!(ctx, @kind)
        closed_at = DateTime.add(@now, 60, :second)
        start_channel(ctx, [close_beside_repo(ctx, heal.id, "expired", closed_at)])

        {_result, _log} = with_log(fn -> run!(ctx, heal) end)

        assert [%{text: message}] = calls(ctx)
        assert [%{content: ^message}] = history(ctx)
        assert {:ok, %{state: "closed", outcome: "expired"}} = get_heal(ctx, heal.id)
      end
    end
  end

  defp start_channel(ctx, script) do
    start_supervised!(%{
      id: {:channel, ctx.channel},
      start: {Agent, :start_link, [fn -> %{script: script, calls: []} end, [name: ctx.channel]]},
      restart: :temporary
    })
  end

  defp calls(ctx), do: Agent.get(ctx.channel, & &1.calls)

  defp owners_on(platform, destination),
    do: [jobs_config: [], configured_owners: %{platform => destination}]

  # A home with a Telegram DM and a paired phone: the app comes first.
  defp app_inbox_opts,
    do: [
      jobs_config: [delivery_channels: %{"companion" => AppChannel, "mobile" => PairedPhone}],
      configured_owners: %{"telegram" => "40017"}
    ]

  # A store stand-in in front of the test's Repo, and a channel step that
  # makes it answer the run's next delivered mark `:busy`, the send itself
  # succeeding.
  defp unmarking_repo!(ctx) do
    fault = :"heal_run_repo_fault_#{System.unique_integer([:positive])}"
    start_supervised!({RepoFault, {fault, ctx.repo}})
    test_pid = self()
    mark? = &match?({:job_heals, {:delivered, _id, _token, _at}}, &1)
    {fault, fn -> RepoFault.arm(fault, mark?, {:error, :busy}, test_pid) end}
  end

  # A proposal's heal whose card is bound to the app's chat and not yet sent,
  # with the app's channel and the time its run is given.
  defp app_proposal!(ctx) do
    origin = %{platform: "companion", chat_id: Atom.to_string(@app_channel), user_id: "app"}
    fixture = HealCards.waiting_card!(ctx.repo, origin, delivered: false)
    Map.merge(fixture, %{app: %{ctx | channel: @app_channel}, sent_at: HealCards.delivered_at()})
  end

  # The run of a proposal's heal whose inbox is the app: the row through the
  # app's channel, the card through the scripted card sender.
  defp run_app!(ctx, heal, sent_at, overrides \\ []) do
    run!(
      ctx,
      heal,
      [
        inbox_opts: app_inbox_opts(),
        card_sender: &ScriptedChannel.send_card/2,
        heal_card_opts: [app_card_listener: card_listener(@app_channel)],
        clock: fn -> sent_at end
      ] ++ overrides
    )
  end

  defp run!(ctx, heal, overrides \\ []) do
    pid = start_heal_run!(ctx, heal, overrides)
    ref = Process.monitor(pid)
    # A run can end before it is watched; what it did is each test's to check.
    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 10_000
    assert reason in [:normal, :noproc], "the heal run exited #{inspect(reason)}"
    :ok
  end

  defp start_heal_run!(ctx, heal, overrides) do
    opts =
      Keyword.merge(
        [
          heal: heal,
          repo: ctx.repo,
          conversation_store: ctx.store,
          delivery_opts: [adapter: ScriptedChannel],
          inbox_opts: owners_on("telegram", Atom.to_string(ctx.channel)),
          clock: fn -> @now end,
          clock_opts: [personalization: [timezone: "Europe/Lisbon"]],
          capability_registry: ctx.caps,
          adapter: NoDecisionModel,
          bootstrap_dir: ctx.bootstrap,
          scheduler: nil
        ],
        overrides
      )

    start_supervised!({HealRun, opts}, id: {:heal_run, System.unique_integer([:positive])})
  end

  # A job of the owner's that failed once, its heal open and claimed by the
  # pass that starts this run. `failure`: its `:failure_kind`, and the
  # `:provider` it names.
  defp claimed_heal!(ctx, failure \\ []) do
    {:ok, job} =
      Registry.create_job(
        %{
          name: "Harbour tide table #{System.unique_integer([:positive])}",
          schedule: "every 1 hour",
          timezone: "UTC",
          task_prompt: "Fetch this morning's tides.",
          created_by_trust: "operator"
        },
        repo: ctx.repo,
        now: @created,
        scheduler: nil
      )

    run_attrs = %{
      id: "run_#{System.unique_integer([:positive])}",
      job_id: job.id,
      session_id: "cron_#{job.id}_1",
      trigger: "manual",
      status: "queued",
      claimed_at: @failed_at,
      delivery_status: "none",
      created_at: @failed_at,
      updated_at: @failed_at
    }

    patch = %{state: "running", updated_at: @failed_at}
    {:ok, {_job, run}} = Repo.claim_job_now(job.id, patch, run_attrs, server: ctx.repo)

    attrs =
      Map.merge(run, %{
        status: "timeout",
        error: "wall-clock timeout after 600000ms",
        failure_kind: Keyword.get(failure, :failure_kind, "time_limit"),
        completed_at: @failed_at,
        updated_at: @failed_at,
        heal_facts: %{
          failure_text: "wall-clock timeout after 600000ms",
          provider: Keyword.get(failure, :provider)
        }
      })

    {:ok, {_run, _job, %{heal: {:opened, _id}}}} =
      Repo.settle_job_run(attrs, {:failed, :other}, server: ctx.repo)

    {:ok, heal} = claim(ctx, @now)
    {job, heal}
  end

  # The heal's decision recorded as a raised limit, so its concluding write
  # has it watch the job's next run (no model; the move itself is not made).
  defp decide_raise!(ctx, heal) do
    {:ok, job} = Repo.get_scheduled_job(heal.job_id, server: ctx.repo)

    plan = %{
      decision: "raise_limit",
      note: "A longer limit gives the harbour page room.",
      read_outside: false,
      change: %{"timeout_seconds" => %{"from" => nil, "to" => 1_200}},
      change_job_version: job.updated_at,
      change_job_digest: HealDecision.job_version(job)
    }

    Repo.job_heals_call({:decided, heal.id, heal.lease_token, plan, @now}, server: ctx.repo)
  end

  # The heal's decision recorded as code records one after a look (no model),
  # so its run diagnoses nothing. Returns the row as a claim would hand it on.
  defp decide!(ctx, heal, decision) do
    plan = %{decision: decision, note: nil, read_outside: false, change: nil}

    :ok =
      Repo.job_heals_call({:decided, heal.id, heal.lease_token, plan, @now}, server: ctx.repo)

    {:ok, decided} = get_heal(ctx, heal.id)
    decided
  end

  # Lets the run make its Repo calls up to the first after its message is
  # stored, which it still waits to make.
  defp asked_once_stored!(ctx, id, steps \\ @repo_calls) when steps > 0 do
    assert_receive {:repo_asked, asked}, 10_000

    case get_heal(ctx, id) do
      {:ok, %{message: nil}} ->
        AskedRepo.let_on(asked)
        asked_once_stored!(ctx, id, steps - 1)

      {:ok, %{message: text}} when is_binary(text) ->
        asked
    end
  end

  # Lets the run make the rest of its Repo calls; how it ended.
  defp let_on_to_the_end!(ref, steps \\ @repo_calls) when steps > 0 do
    receive do
      {:repo_asked, asked} ->
        AskedRepo.let_on(asked)
        let_on_to_the_end!(ref, steps - 1)

      {:DOWN, ^ref, :process, _pid, reason} ->
        reason
    after
      10_000 -> flunk("the heal run neither ended nor asked for its Repo")
    end
  end

  # The steps of the heal's trace this test has been sent so far, in order.
  defp heal_events(acc \\ []) do
    receive do
      {:telemetry, @heal_event, _measurements, metadata} -> heal_events([metadata | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # A channel step: the job's next run lands clean, at `at`, while the channel
  # holds the send, which then succeeds.
  defp clean_run_during_send(ctx, job, at) do
    repo = ctx.repo

    fn ->
      {:ok, {_run, _job, %{healed: [_heal]}}} = HealCards.settle_ok!(repo, job, at)
      :ok
    end
  end

  # A run of `job` claimed at `at` and still running.
  defp claim_run!(ctx, job, at) do
    run_attrs = %{
      id: "run_#{System.unique_integer([:positive])}",
      job_id: job.id,
      session_id: "cron_#{job.id}_#{System.unique_integer([:positive])}",
      trigger: "schedule",
      status: "queued",
      claimed_at: at,
      delivery_status: "none",
      created_at: at,
      updated_at: at
    }

    {:ok, {_job, run}} =
      Repo.claim_job_now(job.id, %{state: "running", updated_at: at}, run_attrs, server: ctx.repo)

    run
  end

  # The job's next run, as the Scheduler's own advance would leave it.
  defp next_run!(ctx, job, at) do
    {:ok, _job, []} =
      Repo.update_scheduled_job_fields(job.id, %{next_run_at: at, updated_at: @created},
        server: ctx.repo
      )

    :ok
  end

  # The app's card listener (`Jobs.HealCard.announce_ended/3`'s seam), which
  # also says how many sends `channel` had taken when it was told.
  defp card_listener(channel) do
    test_pid = self()

    fn profile, id, outcome ->
      sends = length(Agent.get(channel, & &1.calls))
      send(test_pid, {:card_ended, profile, id, outcome, sends})
    end
  end

  # Another failed run of `job`, settled at `at`.
  defp fail!(ctx, job, at) do
    run_attrs = %{
      id: "run_#{System.unique_integer([:positive])}",
      job_id: job.id,
      session_id: "cron_#{job.id}_2",
      trigger: "schedule",
      status: "queued",
      claimed_at: at,
      delivery_status: "none",
      created_at: at,
      updated_at: at
    }

    {:ok, {_job, run}} =
      Repo.claim_job_now(job.id, %{state: "running", updated_at: at}, run_attrs, server: ctx.repo)

    attrs =
      Map.merge(run, %{
        status: "timeout",
        error: "wall-clock timeout after 600000ms",
        failure_kind: "time_limit",
        completed_at: at,
        updated_at: at,
        heal_facts: %{failure_text: "wall-clock timeout after 600000ms", provider: nil}
      })

    Repo.settle_job_run(attrs, {:failed, :other}, server: ctx.repo)
  end

  # A claimed heal of `kind`, ready to send with no look (a provider's, a
  # job's about a tool that never worked, or a plugin's), its job, and a run
  # of the job claimed now with what makes its ok settle prove the heal.
  defp kind_heal!(ctx, :provider) do
    {job, heal} = claimed_heal!(ctx, failure_kind: "provider_quota", provider: "openai")
    assert heal.subject_kind == "provider"
    proof = %{heal_facts: %{provider: "openai"}}
    %{job: job, heal: heal, run: claim_run!(ctx, job, @now), proof: proof}
  end

  defp kind_heal!(ctx, :tool), do: tool_heal!(ctx, nil)
  defp kind_heal!(ctx, :plugin), do: tool_heal!(ctx, "fernpost")

  # Three ok runs of a new job in which `tide_lookup` (a `plugin`'s, when one
  # is named) failed on every call: the third opens the heal (M106 §6). A
  # job's is decided as code decides one, so no look runs.
  defp tool_heal!(ctx, plugin) do
    job = tool_job!(ctx)

    for minutes <- [-20, -10, 0] do
      tally = tool_tally(plugin, 0, 2)
      settle_ok!(ctx, claim_run!(ctx, job, DateTime.add(@failed_at, minutes, :minute)), tally)
    end

    {:ok, heal} = claim(ctx, @now)
    heal = if plugin, do: heal, else: decide!(ctx, heal, "tell")
    proof = %{tool_tally: tool_tally(plugin, 1, 0), heal_facts: %{provider: "anthropic"}}
    %{job: job, heal: heal, run: claim_run!(ctx, job, @now), proof: proof}
  end

  defp tool_job!(ctx) do
    attrs = %{
      name: "Tide lookup #{System.unique_integer([:positive])}",
      schedule: "every 1 hour",
      timezone: "UTC",
      task_prompt: "Look up this morning's tides.",
      created_by_trust: "operator"
    }

    {:ok, job} = Registry.create_job(attrs, repo: ctx.repo, now: @created, scheduler: nil)
    job
  end

  defp tool_tally(plugin, ok, error) do
    entry = %{"name" => "tide_lookup", "ok" => ok, "error" => error, "last_error" => "offline"}
    [if(plugin, do: Map.put(entry, "plugin", plugin), else: entry)]
  end

  defp settle_ok!(ctx, run, tally) do
    done = DateTime.add(run.claimed_at, 60, :second)

    attrs =
      Map.merge(run, %{
        status: "ok",
        completed_at: done,
        updated_at: done,
        final_response: "Tides.",
        tool_tally: tally,
        heal_facts: %{provider: "anthropic"}
      })

    {:ok, _settled} = Repo.settle_job_run(attrs, :ok, server: ctx.repo)
  end

  # A channel step: the fixture's run settles ok at `at`, proving its heal,
  # while the channel holds the send, which then succeeds.
  defp settle_clean(ctx, %{run: run, proof: proof}, at) do
    repo = ctx.repo
    done = %{status: "ok", completed_at: at, updated_at: at, final_response: "ok"}

    fn ->
      attrs = run |> Map.merge(done) |> Map.merge(proof)
      {:ok, {_run, _job, %{healed: [_ | _]}}} = Repo.settle_job_run(attrs, :ok, server: repo)
      :ok
    end
  end

  defp kind_message(:provider), do: "Scheduled jobs are failing on OpenAI."
  defp kind_message(:tool), do: ~s(ran without its tool "tide_lookup" working)
  defp kind_message(:plugin), do: ~s(Scheduled jobs cannot use the plugin "fernpost")

  defp line_of_kind?(:provider, line, _job),
    do: line == "OpenAI has since answered: a job ran on it without an error, on #{@healed_when}."

  defp line_of_kind?(:tool, line, job) do
    [said, runs_next] = String.split(line, "\n")

    said ==
      ~s(Job "#{job.name}" has since run with its tool "tide_lookup" working, ) <>
        "on #{@healed_when}." and String.starts_with?(runs_next, "It runs next on ")
  end

  defp line_of_kind?(:plugin, line, _job),
    do:
      line ==
        ~s(The plugin "fernpost" has since worked: its tool "tide_lookup" worked in a job's ) <>
          "run, on #{@healed_when}."

  # The history of the conversation `ctx`'s channel stands for: the owner's
  # Telegram chat, or the app's conversation for the app's channel.
  defp history(ctx) do
    platform = if ctx.channel == @app_channel, do: "companion", else: "telegram"
    key = {platform, Atom.to_string(ctx.channel), :root}
    ConversationStore.get_history(key, server: ctx.store)
  end

  # A channel step: the heal closed with `outcome` at `at`, as `close_rows/6`
  # writes a close, while the channel holds the send, which then succeeds.
  defp close_beside_repo(ctx, heal_id, outcome, at) do
    sql =
      "UPDATE job_heals SET state = 'closed', outcome = ?, closed_at = ?, updated_at = ?, " <>
        "lease_token = NULL, lease_until = NULL, card_token = NULL WHERE id = ?"

    params = [outcome, CuesSql.stamp(at), CuesSql.stamp(at), heal_id]
    fn -> write_beside_repo!(ctx, sql, params) end
  end

  # The card's token gone while its digest and the lease stay: the row a
  # card whose send was concluded leaves. No request of the store's writes
  # it under a held lease, so it is written beside the Repo, on this test's
  # own database.
  defp drop_card_token!(ctx, heal_id),
    do: write_beside_repo!(ctx, "UPDATE job_heals SET card_token = NULL WHERE id = ?", [heal_id])

  defp write_beside_repo!(ctx, sql, params) do
    {:ok, conn} = Sqlite3.open(ctx.db_path)

    try do
      :ok = Sqlite3.execute(conn, "PRAGMA busy_timeout = 10000")
      {:ok, statement} = Sqlite3.prepare(conn, sql)
      :ok = Sqlite3.bind(statement, params)
      :done = Sqlite3.step(conn, statement)
      :ok = Sqlite3.release(conn, statement)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  defp claim(ctx, now),
    do: Repo.job_heals_call({:claim, now, DateTime.add(now, @lease_s, :second)}, server: ctx.repo)

  defp get_heal(ctx, id), do: Repo.job_heals_call({:get, id}, server: ctx.repo)

  defp await_durable_writes(ctx, key), do: ConversationDrain.await(ctx.store, key)
end
