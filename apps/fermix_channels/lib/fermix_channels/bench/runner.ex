defmodule FermixChannels.Bench.Runner do
  @moduledoc """
  Runs deterministic Fermix latency benchmark scenarios.

  A run needs what a booted engine gives a turn: the boot facts and the
  processes it calls by name. The suite's VM booted the engine and has them;
  the Mix tasks get them from `FermixChannels.Bench.Boot`.

  Every turn runs through the gateway, the queue, `MainAgent` and
  `TurnRunner`, and must end as its scenario defines (`FermixChannels.Bench.Turn`):
  its reply accepted by the channel, its terminal outcome reported, its task
  gone. A durable scenario's turn must also have both chat rows in its
  database (`FermixChannels.Bench.Durable`). A turn that ends any other way
  makes the run invalid (`FermixChannels.Bench.InvalidRun`), and so does a
  scenario whose stages or counts are not the ones its `shape` defines: no
  number from such a run is reported.

  The measured window is the measured turns and nothing else: the
  environment's start, its history seeding and its warmup end before it opens,
  and every measured turn has ended, its commit and for a durable scenario its
  rows' writes included, before it closes; the harness's own reading back of
  those rows and the environment's teardown come after. A scenario's
  `wall_time_us` and throughput are that window. The telemetry recorded is
  that window's, from the processes this run started
  (`FermixCore.Bench.Recorder`). Shared and durable scenarios add three clocks
  of their own, in microseconds from the turn's receipt: `receipt_to_reply`,
  `receipt_to_outcome` and, for a durable one, `receipt_to_rows`.

  Every stage a turn records more than once is recorded as one stage per
  operation (`turn_splits/1`): `memory_message.1` is the turn's first row
  write, its user message, and `memory_message.2` its second, the reply; a
  tool turn's agent loop records `provider_call.1` and `provider_call.2`, and
  so on. The max-iteration scenario's hundred loop iterations stay one stage
  each, which the comparison reports and never judges
  (`FermixCore.Bench.Reporter`).

  The environment's processes start while the starting process traps exits,
  so one that fails its start returns rather than exiting the caller through
  its link, and whatever started before it is stopped before the failure is
  raised. Its scratch files (a durable scenario's database) go in `tmp_dir:`.
  """

  alias FermixChannels.Bench.AdapterRunner
  alias FermixChannels.Bench.Durable
  alias FermixChannels.Bench.InvalidRun
  alias FermixChannels.Bench.ReplyChannel
  alias FermixChannels.Bench.Teardown
  alias FermixChannels.Bench.Turn
  alias FermixChannels.Gateway.Message
  alias FermixChannels.Gateway.Queue
  alias FermixCore.Agents.IterationLimits
  alias FermixCore.Agents.MainAgent
  alias FermixCore.Agents.TurnRunner
  alias FermixCore.Bench.MockProvider
  alias FermixCore.Bench.Recorder
  alias FermixCore.Bench.Reporter
  alias FermixCore.Capabilities.Capability
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Memory.Config
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Trace.TelemetryHandler, as: TraceHandler

  @default_output "bench/current.json"
  # How long a run waits for a turn's reply, or for a batch of turns to end,
  # before it fails: the bound on a turn that hangs, never a measurement. A
  # turn of the mock provider takes microseconds, but the first turn of a VM
  # that has loaded nothing yet takes seconds on a machine whose cores are all
  # busy, and at 2 s the bound failed such a run before it took one sample.
  @reply_timeout_ms 30_000
  @multi_conversation_count 100

  @events [
    {[:fermix, :channel, :parse], "channel_parse"},
    {[:fermix, :channel, :authorize], "channel_authorize"},
    {[:fermix, :channel, :render], "channel_render"},
    {[:fermix, :channel, :message], "channel_message"},
    {[:fermix, :dispatcher, :normalize], "dispatcher_normalize"},
    {[:fermix, :ingress, :authorize], "ingress_authorize"},
    {[:fermix, :command, :dispatch], "command_dispatch"},
    {[:fermix, :dispatcher, :agent_delivery], "dispatcher_agent_delivery"},
    {[:fermix, :gateway, :queue, :enqueue], "agent_mailbox"},
    {[:fermix, :agent, :prompt_context], "prompt_context"},
    {[:fermix, :agent, :history], "history_fetch"},
    {[:fermix, :agent, :loop_runtime], "main_agent_overhead"},
    {[:fermix, :capabilities, :select], "capabilities_select"},
    {[:fermix, :provider, :tool_schema], "provider_tool_schema"},
    {[:fermix, :provider, :call], "provider_call"},
    {[:fermix, :agent, :iteration], "agent_iteration"},
    {[:fermix, :tool, :exec], "tool_exec"},
    {[:fermix, :memory, :message], "memory_message"},
    {[:fermix, :agent, :message], "agent_message"},
    {[:fermix, :channel, :reply], "channel_reply"},
    {[:fermix, :idempotency, :check], "idempotency_check"},
    {[:fermix, :idempotency, :outbound_media_claim], "outbound_media_claim"}
  ]
  @clock_stages ["receipt_to_reply", "receipt_to_outcome", "receipt_to_rows"]
  # The metadata a stage's events carry that the report says it observed.
  @labels %{"provider_call" => :adapter}

  # The stages every shared turn records once, whatever its script.
  @turn_stages ~w(agent_mailbox capabilities_select channel_reply command_dispatch
                  dispatcher_agent_delivery dispatcher_normalize history_fetch
                  ingress_authorize main_agent_overhead prompt_context)
  # The stages a turn's agent loop records once per iteration, in its task.
  @loop_stages ~w(agent_iteration provider_call provider_tool_schema)
  # A turn writes two chat rows, its user message's and then its reply's, and
  # a chat's turns run one at a time.
  @memory_split %{"memory_message" => [{:nth, 2, {:by, :chat_id}}]}

  @scenario_specs %{
    "shared_text_minimal" => %{script: :text, caps: 5, samples: 1000},
    "shared_text_with_tools" => %{script: :tool_once, caps: 30, samples: 1000},
    "shared_text_long_history" => %{script: :text, caps: 30, history: 100, samples: 500},
    "shared_text_max_iter" => %{script: :repeat_tool, caps: 5, samples: 200},
    "shared_cold_start" => %{script: :text, caps: 5, samples: 50, cold?: true},
    "shared_fifo_contention" => %{
      script: :text,
      caps: 5,
      delay_ms: 10,
      samples: 500,
      contention?: true
    },
    "shared_multi_conv_throughput" => %{script: :text, caps: 5, samples: 1000, multi?: true},
    "durable_text_minimal" => %{script: :text, caps: 5, samples: 200, durable?: true},
    "durable_text_with_tools" => %{script: :tool_once, caps: 30, samples: 200, durable?: true}
  }

  @spec list_scenarios() :: [String.t()]
  def list_scenarios do
    shared = Map.keys(@scenario_specs)
    adapter = AdapterRunner.list_scenarios()
    Enum.sort(shared ++ adapter)
  end

  @doc "The bound on a turn that never replies, for the channel scenarios too."
  @spec reply_timeout_ms() :: pos_integer()
  def reply_timeout_ms, do: @reply_timeout_ms

  @spec stage_order() :: [String.t()]
  def stage_order, do: Enum.map(@events, fn {_event, stage} -> stage end) ++ @clock_stages

  @doc """
  The samples each stage records per turn of a shared turn with `script`,
  its own clocks aside: the shape a scenario's report is validated against,
  under the stage names `turn_splits/1` gives.
  """
  @spec turn_shape(:text | :tool_once | :repeat_tool) :: %{String.t() => pos_integer()}
  def turn_shape(script) do
    {iterations, tool_calls, completed?} = script_steps(script)

    @turn_stages
    |> Map.new(&{&1, 1})
    |> Map.merge(%{"memory_message.1" => 1, "memory_message.2" => 1})
    |> Map.merge(loop_shape(script, iterations))
    |> put_count("tool_exec", tool_calls)
    |> put_count("agent_message", if(completed?, do: 1, else: 0))
  end

  @doc """
  How a shared turn with `script` splits the stages it records more than once
  into one stage per operation (`FermixCore.Bench.Recorder.start/1`): its two
  chat rows by which write of the turn each is, and a tool turn's two loop
  iterations by which iteration. The max-iteration script's iterations are
  left one stage each.
  """
  @spec turn_splits(:text | :tool_once | :repeat_tool) :: map()
  def turn_splits(:tool_once),
    do: Map.merge(@memory_split, Map.new(@loop_stages, &{&1, [{:nth, 2, :process}]}))

  def turn_splits(_script), do: @memory_split

  defp loop_shape(:tool_once, 2),
    do: Map.new(for(stage <- @loop_stages, n <- [1, 2], do: {"#{stage}.#{n}", 1}))

  defp loop_shape(_script, iterations), do: Map.new(@loop_stages, &{&1, iterations})

  # `{iterations, tool calls, completed?}`: the script that calls its tool on
  # every step runs into the interactive iteration cap, executing a tool on
  # every iteration but the last, and its turn fails.
  defp script_steps(:text), do: {1, 0, true}
  defp script_steps(:tool_once), do: {2, 1, true}

  defp script_steps(:repeat_tool) do
    cap = IterationLimits.interactive()
    {cap, cap - 1, false}
  end

  defp put_count(shape, _stage, 0), do: shape
  defp put_count(shape, stage, count), do: Map.put(shape, stage, count)

  @doc """
  Runs the scenarios `opts` names (`scenarios:`, else every shared and
  durable one) and returns the report, written to `output:` unless that is
  `nil`. Raises `FermixChannels.Bench.InvalidRun` when a turn does not end as
  its scenario defines or a scenario's stages are not its shape.

  `provider:` is the provider adapter the agent calls, `MockProvider` unless a
  test hands in another; `channel:` the local reply channel
  (`FermixChannels.Bench.ReplyChannel`); `clock:` the function the measured
  window is read on, the monotonic clock in microseconds unless a test hands
  in another; `tmp_dir:` the existing directory the run makes its scratch
  files in, the system's temporary directory unless a test hands in its own.
  """
  @spec run(keyword()) :: {:ok, map()} | {:error, term()}
  def run(opts) when is_list(opts) do
    opts =
      opts
      |> Keyword.put_new(:clock, fn -> System.monotonic_time(:microsecond) end)
      |> Keyword.put_new_lazy(:tmp_dir, &System.tmp_dir!/0)

    true = is_function(Keyword.fetch!(opts, :clock), 0) and is_binary(opts[:tmp_dir])

    with {:ok, scenario_names} <- scenario_names(opts) do
      run_and_report(scenario_names, opts)
    end
  end

  defp run_and_report(scenario_names, opts) do
    scenarios = Map.new(scenario_names, fn name -> {name, run_named_scenario!(name, opts)} end)
    report = build_report(scenarios, opts)
    maybe_write_report(report, Keyword.get(opts, :output, @default_output))
  end

  defp scenario_names(opts) do
    names = Keyword.get(opts, :scenarios, default_scenarios())
    known = MapSet.new(list_scenarios())
    unknown = Enum.reject(names, &MapSet.member?(known, &1))

    case unknown do
      [] -> {:ok, names}
      _list -> {:error, {:unknown_scenarios, unknown}}
    end
  end

  defp default_scenarios, do: Map.keys(@scenario_specs)

  defp run_named_scenario!(name, opts) do
    scenario =
      case Map.fetch(@scenario_specs, name) do
        {:ok, spec} -> run_scenario!(name, spec, opts)
        :error -> AdapterRunner.run!(name, opts, recorder_opts())
      end

    validate_scenario!(name, scenario)
    scenario
  end

  defp validate_scenario!(name, scenario) do
    case Reporter.validate_scenario(name, Reporter.to_document(scenario)) do
      :ok ->
        :ok

      {:error, problems} ->
        raise InvalidRun, scenario: name, reason: :shape, detail: Enum.join(problems, "; ")
    end
  end

  @doc false
  @spec recorder_opts() :: keyword()
  def recorder_opts, do: [events: @events, labels: @labels]

  defp recorder_opts(spec), do: Keyword.put(recorder_opts(), :splits, turn_splits(spec.script))

  defp run_scenario!(name, spec, opts) do
    samples = sample_count(spec, opts)
    before_snapshot = runtime_snapshot()

    result =
      if Map.get(spec, :cold?, false),
        do: run_cold(name, spec, opts, samples),
        else: run_warm(name, spec, opts, samples)

    %{
      messages_dispatched: samples,
      messages_processed: result.processed,
      wall_time_us: result.window_us,
      throughput_messages_per_second: throughput(result.processed, result.window_us),
      setup: result.setup,
      shape: Map.merge(turn_shape(spec.script), clock_shape(spec)),
      stages: result.stages,
      provider_adapters: result.provider_adapters,
      memory: memory_delta(before_snapshot, runtime_snapshot())
    }
  end

  defp clock_shape(%{durable?: true}),
    do: %{"receipt_to_reply" => 1, "receipt_to_outcome" => 1, "receipt_to_rows" => 1}

  defp clock_shape(_spec), do: %{"receipt_to_reply" => 1, "receipt_to_outcome" => 1}

  defp run_warm(name, spec, opts, samples) do
    warmup = Keyword.get(opts, :warmup, 20)
    env = start_env!(name, spec, opts)

    try do
      setup =
        env
        |> preseed_history(spec, warmup, samples)
        |> Map.put(:environments_started, 1)

      for index <- 1..warmup//1 do
        turn = dispatch_turn!(env, spec, index, :warmup)
        settle!(env, turn)
        verify_rows!(env, [turn])
      end

      measured =
        measure(spec, fn recorder ->
          {turns, window_us} =
            timed(env.clock, fn -> run_measured(env, spec, warmup + 1, samples, recorder) end)

          # Read back after the window closed: the harness's check, not the
          # engine's work.
          verify_rows!(env, turns)
          {length(turns), window_us}
        end)

      Map.put(measured, :setup, setup)
    after
      stop_env(env)
    end
  end

  # One recorder over every measured turn; `fun` returns the turns it
  # processed and the window they took.
  defp measure(spec, fun) do
    {:ok, recorder} = Recorder.start(recorder_opts(spec))

    try do
      {processed, window_us} = fun.(recorder)

      %{
        processed: processed,
        window_us: window_us,
        stages: Recorder.summaries(recorder),
        provider_adapters: provider_adapters(recorder)
      }
    after
      Recorder.stop(recorder)
    end
  end

  defp timed(clock, fun) do
    started = clock.()
    result = fun.()
    {result, clock.() - started}
  end

  # Turns are dispatched in batches and every turn of a batch has ended before
  # the next batch goes: one at a time, a hundred conversations at once, or
  # every turn into one conversation's FIFO. Returns the turns, in order.
  defp run_measured(env, spec, first_index, samples, recorder) do
    first_index
    |> sample_range(samples)
    |> Enum.chunk_every(batch_size(spec, samples))
    |> Enum.flat_map(fn indexes ->
      turns = Enum.map(indexes, &dispatch_turn!(env, spec, &1, :sample))
      settle_all!(env, turns, recorder)
    end)
  end

  defp batch_size(%{contention?: true}, samples), do: samples
  defp batch_size(%{multi?: true}, _samples), do: @multi_conversation_count
  defp batch_size(_spec, _samples), do: 1

  defp settle_all!(env, turns, recorder) do
    Enum.each(turns, fn turn -> record_clocks(recorder, settle!(env, turn)) end)
    turns
  end

  # A cold sample starts its environment, runs one turn and stops it; the
  # window is the sum of the turns' own.
  defp run_cold(name, spec, opts, samples) do
    measured =
      measure(spec, fn recorder ->
        Enum.reduce(1..samples//1, {0, 0}, fn index, {count, window_us} ->
          {count + 1, window_us + run_cold_sample!(name, spec, opts, index, recorder)}
        end)
      end)

    Map.put(measured, :setup, %{
      environments_started: samples,
      history_conversations_seeded: 0,
      history_messages_seeded: 0
    })
  end

  defp run_cold_sample!(name, spec, opts, index, recorder) do
    env = start_env!(name, spec, opts)

    try do
      {turns, window_us} =
        timed(env.clock, fn ->
          settle_all!(env, [dispatch_turn!(env, spec, index, :sample)], recorder)
        end)

      verify_rows!(env, turns)
      window_us
    after
      stop_env(env)
    end
  end

  defp dispatch_turn!(env, spec, index, label),
    do: Turn.dispatch!(env, bench_message(spec, index, label))

  defp settle!(env, turn) do
    clocks = Turn.await!(env, turn, env.expect)
    rows(env, turn, clocks)
  end

  defp rows(%{durable: nil}, _turn, clocks), do: clocks
  defp rows(env, turn, clocks), do: Map.put(clocks, :rows_us, Durable.await_rows!(env, turn))

  defp verify_rows!(%{durable: nil}, _turns), do: :ok

  defp verify_rows!(%{expect: %{reply: {:text, reply_text}}} = env, turns),
    do: Enum.each(turns, &Durable.verify_rows!(env, &1, reply_text))

  defp record_clocks(recorder, clocks) do
    :ok = Recorder.record(recorder, "receipt_to_reply", clocks.reply_us)
    :ok = Recorder.record(recorder, "receipt_to_outcome", clocks.outcome_us)

    case clocks do
      %{rows_us: rows_us} -> Recorder.record(recorder, "receipt_to_rows", rows_us)
      _shared -> :ok
    end
  end

  defp provider_adapters(recorder) do
    recorder |> Recorder.labels() |> Map.get("provider_call", []) |> Enum.map(&to_string/1)
  end

  # Unique per dispatch: the turn's outcome comes back under this id
  # (`ReplyChannel.build_turn_result/1`).
  defp bench_message(spec, index, label) do
    chat_id = chat_id(spec, index, label)

    %Message{
      id: "bench-#{label}-#{index}-#{System.unique_integer([:positive])}",
      content: content_for(spec, index),
      sender: "bench",
      channel: "cli",
      chat_id: chat_id,
      reply_target: chat_id,
      metadata: %{}
    }
  end

  defp content_for(%{content_bytes: bytes}, index) when is_integer(bytes) and bytes > 0 do
    String.duplicate("x", bytes) <> "-#{index}"
  end

  defp content_for(_spec, index), do: "bench message #{index}"

  defp chat_id(%{contention?: true}, _index, _label), do: "shared-contention"

  defp chat_id(%{multi?: true}, index, _label),
    do: "multi-#{rem(index, @multi_conversation_count)}"

  defp chat_id(_spec, index, label), do: "#{label}-#{index}"

  # What every turn of a scenario ends with, read off its definition: the text
  # the mock provider's script ends with under the options the agent runs
  # with, and a completed turn. The script that calls its tool on every step
  # never ends with text: its turn reaches the agent loop's iteration cap
  # (`AgentLoop`'s reason, at the limit an interactive turn runs under), ends
  # with the reply a person is given for that, and fails with that reason.
  defp expectation(%{script: :repeat_tool}) do
    reason = "Maximum iterations (#{IterationLimits.interactive()}) reached"
    %{reply: {:text, TurnRunner.error_reply(reason)}, outcome: {:failed, reason}}
  end

  defp expectation(spec),
    do: %{reply: {:text, MockProvider.final_text(adapter_opts(spec))}, outcome: {:completed}}

  defp sample_range(_first_index, 0), do: []
  defp sample_range(first_index, samples), do: first_index..(first_index + samples - 1)//1

  # Every process the environment starts is linked to the caller, and starts
  # while the caller traps exits: a process whose start fails then returns its
  # failure instead of exiting the caller through the link, past any cleanup.
  # Each step that raises stops every earlier one, then the failure is raised.
  defp start_env!(name, spec, opts) do
    channel = Keyword.get(opts, :channel, ReplyChannel)
    Code.ensure_loaded!(channel)
    true = function_exported?(channel, :send_part, 1)

    env = %{
      name: name,
      unique: System.unique_integer([:positive]),
      channel: channel,
      send: fn _message, part -> channel.send_part(part) end,
      clock: Keyword.fetch!(opts, :clock),
      expect: expectation(spec),
      agent_id: Config.agent_id(),
      durable: nil,
      pids: []
    }

    trapping = Process.flag(:trap_exit, true)

    try do
      env
      |> Teardown.step!(&start_durable!(&1, spec, opts), &stop_env/1)
      |> start_processes!(spec, Keyword.get(opts, :provider, MockProvider))
    after
      Process.flag(:trap_exit, trapping)
    end
  end

  defp start_durable!(env, %{durable?: true}, opts) do
    durable = Durable.start!(env.name, env.unique, Keyword.fetch!(opts, :tmp_dir))
    %{env | durable: durable}
  end

  defp start_durable!(env, _spec, _opts), do: env

  defp start_processes!(env, spec, provider) do
    names = process_names(env)

    names
    |> process_starts(env, spec, provider)
    |> Enum.reduce(env, fn {what, start}, acc ->
      Teardown.step!(acc, &start_one!(&1, what, start), &stop_env/1)
    end)
    |> Map.merge(Map.take(names, [:conversation_store, :queue]))
  end

  # In start order. The queue closes a failed turn's user message in the store
  # it is given, so it is given the scenario's own.
  defp process_starts(names, env, spec, provider) do
    [
      {"task supervisor", fn -> Task.Supervisor.start_link(name: names.task_supervisor) end},
      {"conversation store",
       fn ->
         store = [name: names.conversation_store, agent_id: env.agent_id]
         ConversationStore.start_link(store ++ store_opts(env.durable))
       end},
      {"capability registry",
       fn -> start_registry(names.capability_registry, Map.fetch!(spec, :caps)) end},
      {"agent",
       fn ->
         MainAgent.start_link(
           name: names.agent,
           agent_id: env.agent_id,
           provider: provider,
           capability_registry: names.capability_registry,
           conversation_store: names.conversation_store,
           task_supervisor: names.task_supervisor,
           extraction_enabled: false,
           memory_repo: memory_repo(env.durable),
           adapter_opts: adapter_opts(spec)
         )
       end},
      {"queue",
       fn ->
         Queue.start_link(
           name: names.queue,
           main_agent: names.agent,
           conversation_store: names.conversation_store,
           task_supervisor: names.task_supervisor
         )
       end}
    ]
  end

  defp process_names(%{name: name, unique: unique}) do
    %{
      task_supervisor: :"#{name}_task_supervisor_#{unique}",
      conversation_store: :"#{name}_conversation_store_#{unique}",
      capability_registry: :"#{name}_capability_registry_#{unique}",
      agent: :"#{name}_main_agent_#{unique}",
      queue: :"#{name}_gateway_queue_#{unique}"
    }
  end

  defp start_one!(env, what, start) do
    case start.() do
      {:ok, pid} -> %{env | pids: [pid | env.pids]}
      other -> raise "the benchmark could not start its #{what}: #{inspect(other)}"
    end
  end

  # The registry is stopped here if registering into it fails: it is not yet
  # among the environment's processes.
  defp start_registry(name, caps) do
    with {:ok, pid} <- CapabilityRegistry.start_link(name: name) do
      try do
        register_capabilities!(name, caps)
        {:ok, pid}
      rescue
        error ->
          Teardown.stop_pid(pid)
          reraise error, __STACKTRACE__
      end
    end
  end

  defp memory_repo(nil), do: nil
  defp memory_repo(durable), do: durable.repo

  defp store_opts(nil), do: [repo: nil]
  defp store_opts(durable), do: Durable.store_opts(durable)

  defp adapter_opts(spec) do
    [
      bench_script: Map.fetch!(spec, :script),
      bench_delay_ms: Map.get(spec, :delay_ms, 0),
      model: "bench-mock"
    ]
  end

  defp register_capabilities!(registry, count) do
    1..count//1
    |> Enum.map(&capability/1)
    |> Enum.each(fn capability -> :ok = CapabilityRegistry.register(registry, capability) end)
  end

  defp capability(1), do: capability("bench_echo")
  defp capability(index) when is_integer(index), do: capability("bench_cap_#{index}")

  defp capability(name) do
    Capability.new(%{
      name: name,
      description: "Benchmark capability #{name}",
      parameters: %{type: "object", properties: %{"text" => %{type: "string"}}},
      kind: :builtin,
      executor: {FermixCore.Bench.Tools, :echo, []},
      policy_class: :read_only,
      metadata: %{category: :bench}
    })
  end

  defp preseed_history(_env, %{history: nil}, _warmup, _samples), do: empty_setup()

  defp preseed_history(_env, spec, _warmup, _samples) when not is_map_key(spec, :history),
    do: empty_setup()

  defp preseed_history(env, spec, warmup, samples) do
    history_count = Map.fetch!(spec, :history)
    keys = history_keys(spec, warmup, samples)

    Enum.each(keys, fn key ->
      preseed_conversation_history(env.conversation_store, key, history_count)
    end)

    %{
      history_conversations_seeded: length(keys),
      history_messages_seeded: length(keys) * history_count
    }
  end

  defp empty_setup do
    %{history_conversations_seeded: 0, history_messages_seeded: 0}
  end

  defp history_keys(spec, warmup, samples) do
    warmup_keys =
      1
      |> sample_range(warmup)
      |> Enum.map(fn index -> {"cli", chat_id(spec, index, :warmup), :root} end)

    sample_keys =
      (warmup + 1)
      |> sample_range(samples)
      |> Enum.map(fn index -> {"cli", chat_id(spec, index, :sample), :root} end)

    warmup_keys ++ sample_keys
  end

  defp preseed_conversation_history(store, key, history_count) do
    Enum.each(1..history_count//1, fn history_index ->
      role = if rem(history_index, 2) == 0, do: "assistant", else: "user"

      :ok =
        ConversationStore.add_message(key, role, "history #{history_index}", server: store)
    end)
  end

  # Stops whatever of the environment started, newest first. Never raises, so
  # it never replaces the failure that ended a run.
  defp stop_env(env) do
    Enum.each(env.pids, &Teardown.stop_pid/1)
    if env.durable, do: Durable.stop(env.durable)
    :ok
  end

  defp sample_count(spec, opts) do
    case Keyword.get(opts, :samples) do
      nil -> Map.fetch!(spec, :samples)
      samples when is_integer(samples) and samples > 0 -> samples
    end
  end

  defp build_report(scenarios, opts) do
    %{
      version: Reporter.version(),
      git_sha: git_sha(),
      timestamp: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      elixir: System.version(),
      otp: System.otp_release(),
      config:
        Map.merge(
          %{
            samples: Keyword.get(opts, :samples),
            warmup: Keyword.get(opts, :warmup, 20),
            output: Keyword.get(opts, :output, @default_output)
          },
          observed_config(scenarios)
        ),
      scenarios: scenarios
    }
  end

  # What the run saw rather than what it was told: the provider adapters whose
  # calls it recorded, and the handlers attached to the events it records, the
  # engine's trace writer among them when a booted engine attached it.
  defp observed_config(scenarios) do
    adapters =
      scenarios
      |> Map.values()
      |> Enum.flat_map(& &1.provider_adapters)
      |> Enum.uniq()
      |> Enum.sort()

    handlers = Enum.flat_map(@events, fn {event, _stage} -> :telemetry.list_handlers(event) end)

    %{
      provider_adapters: adapters,
      provider_mode: provider_mode(adapters),
      telemetry_handlers: handlers |> Enum.map(&handler_id(&1.id)) |> Enum.uniq() |> Enum.sort(),
      trace_writes_enabled: Enum.any?(handlers, &trace_writer?/1)
    }
  end

  defp handler_id(id) when is_binary(id), do: id
  defp handler_id(id), do: inspect(id)

  defp provider_mode([]), do: "none"
  defp provider_mode(["bench_mock"]), do: "mock"
  defp provider_mode(_adapters), do: "not_mock"

  defp trace_writer?(%{function: function, config: %{trace_server: server}}),
    do: function == (&TraceHandler.handle_event/4) and is_pid(GenServer.whereis(server))

  defp trace_writer?(_handler), do: false

  defp maybe_write_report(report, nil), do: {:ok, report}

  defp maybe_write_report(report, output) when is_binary(output) do
    with :ok <- Reporter.write_json(report, output) do
      {:ok, report}
    end
  end

  defp throughput(_processed, 0), do: 0.0

  defp throughput(processed, wall_time_us) do
    Float.round(processed * 1_000_000 / wall_time_us, 2)
  end

  defp runtime_snapshot do
    %{
      beam_total_bytes: :erlang.memory(:total),
      ets_bytes: ets_bytes(),
      process_count: :erlang.system_info(:process_count)
    }
  end

  defp memory_delta(before, after_snapshot) do
    %{
      beam_total_before_bytes: before.beam_total_bytes,
      beam_total_after_bytes: after_snapshot.beam_total_bytes,
      ets_growth_bytes: after_snapshot.ets_bytes - before.ets_bytes,
      process_count_before: before.process_count,
      process_count_after: after_snapshot.process_count
    }
  end

  defp ets_bytes do
    word_size = :erlang.system_info(:wordsize)

    :ets.all()
    |> Enum.reduce(0, fn table, total ->
      total + (:ets.info(table, :memory) || 0) * word_size
    end)
  end

  defp git_sha do
    case System.cmd("git", ["rev-parse", "--short", "HEAD"], stderr_to_stdout: true) do
      {sha, 0} -> String.trim(sha)
      _other -> "unknown"
    end
  end
end
