defmodule FermixOpik.Aggregation do
  @moduledoc """
  Reassembles Fermix telemetry into Opik traces — the pure core, with no I/O.

  One Opik **trace** is one top-level run: a main agent turn, or one scheduled
  job run. Within it, every run (the turn itself, each subagent, each scheduled
  job) becomes a `general` wrapper span; every LLM call becomes an `llm` span and
  every tool call a `tool` span, parented to its run's wrapper. Runs are linked
  by Fermix's `session_id`/`parent_session`, so a subagent's work nests under the
  delegating turn.

  `apply_event/4` folds one event into the state and returns any traces that just
  closed (root run finished). `sweep/2` force-closes traces whose root never
  signalled completion, so nothing leaks. This module is deliberately pure: the
  `Aggregator` GenServer wraps it for live use, and `Mix.Tasks.Opik.Replay`
  drives the same logic over JSONL files.

  A closed trace is built once, in Opik's write shape, and every destination
  receives that same trace: Opik takes it as it is, and Arize Phoenix translates
  it (`FermixOpik.ArizePhoenix.Spans`). A new event therefore needs one update
  here, not one per destination.
  """

  alias FermixOpik.Mapper

  # Grace added to a scheduled run's max duration before the sweep force-closes
  # it: the run's watchdog fires `run_error`/timeout at the cap and closes the
  # trace through the normal path, so the duration-based sweep only acts as a
  # backstop for a run that died without signalling (e.g. daemon restart).
  @sweep_grace_ms 60_000

  # How long a closed session stays tombstoned (see `closed_sessions`). Long
  # enough to cover an async emitter that lost the race with its own turn's close
  # (channel draft-stream seals do, on a fast turn), short enough that the map
  # cannot grow without bound — the sweep prunes past this age.
  @closed_session_ttl_ms 600_000

  # The outbound-MCP lifecycle phases that can happen inside an agent turn. Every
  # other phase is boot/teardown work with no turn to nest under (see the
  # [:fermix, :mcp_client, :lifecycle] clause).
  @mcp_client_turn_phases [:security_block, :drift, :reconnect]

  # The reasons a turn's conversation compaction gives for not running at all
  # (`FermixCore.Memory.CompactionTelemetry`): under the threshold, in its
  # failure backoff, or with no earlier measure to judge by. Nearly every turn
  # gives one before its main call and one after its reply, so they stay
  # JSONL rows and become no trace. Every other reason is a pass that was
  # attempted and committed nothing or failed.
  @compaction_never_due_reasons [:under_threshold, :failure_backoff, :no_prior_measurement]

  # The cue lifecycle's metadata allowlist, mirroring the emitter's
  # (`FermixCore.Cues.Telemetry`): ids and counts pass as they are, labels as
  # strings, `content` only exists when the operator turned capture on.
  @cue_value_keys [
    :session_id,
    :parent_session,
    :source_ref,
    :cue_id,
    :delivery_id,
    :watcher_id,
    :gap_id,
    :job_id,
    :run_id,
    :filter_call_id,
    :mandate_call_id,
    :proposal_id,
    :trigger_id,
    :attempt,
    :count,
    :content
  ]
  @cue_label_keys [
    :phase,
    :component,
    :reason,
    :outcome,
    :state,
    :decision,
    :validator,
    :mandate,
    :tool,
    :provider,
    :model,
    :kind,
    :status,
    :result,
    :error_class
  ]
  @cue_measurement_keys [:count, :accept_ms, :queue_ms, :duration_ms]

  @enforce_keys [:project, :ttl_ms]
  defstruct project: nil,
            ttl_ms: 120_000,
            traces: %{},
            sessions: %{},
            # session_id => monotonic close time. A span arriving for a session
            # whose trace already SHIPPED cannot be added to it, and creating a
            # session for it would mint an empty second root for a turn that is
            # already complete (observed live: a fast turn whose `stream:open` /
            # `stream:seal` landed a second after `agent.message` closed the
            # trace, producing an input/output-less `agent:main` phantom). Such
            # spans are dropped and counted instead.
            closed_sessions: %{},
            dropped_after_close: 0

  @type closed :: %{trace: map(), spans: [map()]}
  @type at :: %{at: DateTime.t(), mono: integer()}

  @spec new(keyword()) :: %__MODULE__{}
  def new(opts) do
    %__MODULE__{
      project: Keyword.fetch!(opts, :project),
      ttl_ms: Keyword.get(opts, :ttl_ms, 120_000)
    }
  end

  @doc """
  Fold one telemetry event into the state.

  Returns `{state, closed}` where `closed` is a (possibly empty) list of traces
  whose root run just finished and are ready to ship.
  """
  @spec apply_event(%__MODULE__{}, [atom()], map(), map(), at()) :: {%__MODULE__{}, [closed()]}
  def apply_event(state, event, measurements, metadata, at)

  def apply_event(state, [:fermix, :provider, :call], meas, meta, at) do
    add_child_span(state, meta, at, &Mapper.llm_span(meta, meas, &1))
  end

  # Provider failover ([:fermix, :provider, :failover]): one point span per
  # transition, child of the turn's trace via the shared session_id.
  def apply_event(state, [:fermix, :provider, :failover], meas, meta, at) do
    add_child_span(state, meta, at, &Mapper.failover_span(meta, meas, &1))
  end

  # A confirmed access-sensitive run (`Capabilities.AccessGate`) is not a model
  # call: the daemon runs it when the owner confirms, usually after the turn that
  # parked it has shipped. It carries that turn's session_id so it pairs with the
  # held call by `access_intent`; once the turn has closed, the run ships as its
  # own self-closing trace holding its one tool span: not dropped at the
  # tombstone, and not a phantom root once the tombstone is pruned (a cue
  # proposal is often confirmed hours after its run). While the turn is still
  # open it nests like any tool span.
  def apply_event(
        state,
        [:fermix, :tool, :exec],
        meas,
        %{access_gate: "confirmed", session_id: session_id} = meta,
        at
      )
      when is_binary(session_id) and not is_map_key(state.sessions, session_id) do
    {state, [confirmed_access_trace(state, meas, meta, at)]}
  end

  def apply_event(state, [:fermix, :tool, :exec], meas, meta, at) do
    add_child_span(state, meta, at, &Mapper.tool_span(meta, meas, &1))
  end

  # One durable memory write by the background reviewer — child of the
  # reviewer's run via the shared session_id, so a reviewer-driven persist is
  # an observable span. The event carries channel/chat_id, so place_under sets
  # the reviewer trace's thread_id to the conversation (the reviewer runs after
  # the turn closed and cannot nest into it; thread_id is how it correlates).
  def apply_event(state, [:fermix, :memory, :write], meas, meta, at) do
    add_child_span(state, meta, at, &Mapper.memory_write_span(meta, meas, &1))
  end

  # The reviewer's run closer. It carries the run session_id (shared with the
  # review's provider.call/memory.write spans) plus its op-count summary, so the
  # reviewer's root trace ships here with an output/status instead of only via the
  # exporter's TTL sweep. session_id is nil on a pre-call failure → close_root
  # no-ops (no root was ever opened). The run was tagged :memory_review when its
  # first span created the session (see infer_kind).
  def apply_event(state, [:fermix, :memory, :review], meas, meta, at) do
    close_root(state, meta, at, %{
      output:
        compact(%{
          status: stringify(Map.get(meta, :status)),
          added: Map.get(meas, :ops_added),
          replaced: Map.get(meas, :ops_replaced),
          archived: Map.get(meas, :ops_archived),
          skipped: Map.get(meas, :ops_skipped),
          input_messages: Map.get(meas, :input_messages)
        }),
      status: stringify(Map.get(meta, :status)),
      thread_id: thread_id(meta),
      metadata:
        compact(%{
          conversation_key: Map.get(meta, :conversation_key),
          channel: stringify(Map.get(meta, :channel)),
          chat_id: Map.get(meta, :chat_id),
          input_tokens: Map.get(meas, :input_tokens),
          duration_us: Map.get(meas, :duration_us)
        })
    })
  end

  def apply_event(state, [:fermix, :skill, :invoke], meas, meta, at) do
    # A skill invocation is a point event; model it as a tool-like span under the
    # invoking run (parent_session), named for the skill.
    meta = Map.put(meta, :tool, "skill:#{Map.get(meta, :skill, "skill")}")
    parent = Map.get(meta, :parent_session)
    place_under(state, parent, meta, at, &Mapper.tool_span(meta, meas, &1))
  end

  # Channel-stream lifecycle ([:fermix, :channel, :stream]): open/block/rotate/
  # seal/discard become child spans of the turn's trace via the shared
  # session_id — never a root run (the stream has no parent_session of its own).
  # Interim draft :edit phases are deliberately not exported: at ~1 edit/s they
  # would flood the trace; the seal span carries total_edits/dropped_snapshots
  # instead. :block (one per sent chunk) and :rotate (one per sealed draft card,
  # a handful per turn) export too, but only while the run's session is still
  # open (see below).
  def apply_event(state, [:fermix, :channel, :stream], meas, meta, at) do
    case Map.get(meta, :phase) do
      :open ->
        # :open may be a turn's FIRST exported event, so it must be allowed to
        # create the session — `attach_if_open` (below) would drop it and lose the
        # ttfd_ms. Its old claim that the session is therefore "guaranteed open"
        # was wrong: the draft stream is its own process, and on a fast turn both
        # :open and :seal can land after `agent.message` already shipped the trace
        # (observed live). What makes that safe is the `closed_sessions` tombstone
        # in `place_under`, which drops a span for an already-shipped session
        # instead of resurrecting it as an empty root.
        add_child_span(state, meta, at, &Mapper.stream_span(meta, meas, &1))

      phase when phase in [:block, :rotate, :seal, :discard] ->
        # These phases can arrive AFTER the turn's `agent.message` already closed
        # and shipped the trace: :seal/:discard fire just as the turn completes,
        # and in block streaming a paced :block edit (~1s throttle / idle flush)
        # can land after completion too. Creating a span here via `place_under`
        # would lazily resurrect a phantom empty trace — no input/output, no
        # thread (stream telemetry carries no chat_id) — that the sweep later
        # flushes to Opik. So attach only while the run's session is still open;
        # otherwise drop (the seal span already carries the aggregate counts).
        attach_if_open(state, meta, at, &Mapper.stream_span(meta, meas, &1))

      _other ->
        {state, []}
    end
  end

  def apply_event(state, [:fermix, :agent, start], _meas, meta, at)
      when start in [:start, :task_start] do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          parent_session: Map.get(meta, :parent_session),
          kind: kind_from_role(Map.get(meta, :role)),
          name: Map.get(meta, :name),
          input: Map.get(meta, :task_summary),
          at: at.at,
          mono: at.mono
        }

        {state, _ref} = ensure_session(state, session_id, ctx)
        {state, []}
    end
  end

  def apply_event(state, [:fermix, :agent, done], meas, meta, at)
      when done in [:stop, :task_complete] do
    finish_wrapper(state, Map.get(meta, :session_id), at, %{
      iterations: Map.get(meas, :iterations),
      success: Map.get(meta, :success)
    })
  end

  def apply_event(state, [:fermix, :agent, :message], meas, meta, at) do
    close_root(state, meta, at, %{
      input: Map.get(meta, :input),
      output: Map.get(meta, :output),
      status: "ok",
      thread_id: thread_id(meta),
      metadata:
        compact(%{
          channel: stringify(Map.get(meta, :channel)),
          chat_id: Map.get(meta, :chat_id),
          sender: Map.get(meta, :sender),
          iterations: Map.get(meas, :iterations),
          total_tokens: Map.get(meas, :total_tokens),
          # A chat turn during a voice call that ended with no reply (M56 §4.4).
          silent: Map.get(meta, :silent)
        })
    })
  end

  # A failed turn is the trace a reader most needs, so it carries everything its
  # successful sibling carries — the prompt above all (the emitter attaches it
  # under the same `capture_content` gate). `error_info` is what makes it
  # filterable in Opik instead of findable only by reading the output text.
  def apply_event(state, [:fermix, :agent, :message_error], _meas, meta, at) do
    reason = stringify(Map.get(meta, :reason))

    close_root(state, meta, at, %{
      input: Map.get(meta, :input),
      output: reason,
      status: "error",
      error_info: error_info("TurnError", reason),
      thread_id: thread_id(meta),
      metadata:
        compact(%{
          channel: stringify(Map.get(meta, :channel)),
          chat_id: Map.get(meta, :chat_id),
          sender: Map.get(meta, :sender)
        })
    })
  end

  def apply_event(state, [:fermix, :job, :run_start], _meas, meta, at) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          parent_session: nil,
          kind: :scheduled,
          name: Map.get(meta, :name) || Map.get(meta, :agent),
          input: Map.get(meta, :input),
          thread_id: Map.get(meta, :job_id),
          max_duration_ms: Map.get(meta, :max_duration_ms),
          trace_metadata:
            compact(%{
              job_id: Map.get(meta, :job_id),
              run_id: Map.get(meta, :run_id),
              schedule_kind: Map.get(meta, :schedule_kind),
              schedule_expr: Map.get(meta, :schedule_expr),
              # What started the run: "schedule", "manual", "retry" (a failed
              # run's retry), "cue" (a watcher's task) or "watcher" (a watcher's
              # follow-up).
              trigger: Map.get(meta, :trigger),
              # A cue run's watcher and the delivery it held (M60 §9.6); a
              # follow-up run's watcher, the cue that set it off and its
              # trigger (M60_WATCHER_CODING_RUNS.md §8).
              watcher_id: Map.get(meta, :watcher_id),
              delivery_id: Map.get(meta, :delivery_id),
              cue_id: Map.get(meta, :cue_id),
              trigger_id: Map.get(meta, :trigger_id)
            }),
          at: at.at,
          mono: at.mono
        }

        {state, ref} = ensure_session(state, session_id, ctx)
        {adopt_opener(state, session_id, ref, ctx), []}
    end
  end

  def apply_event(state, [:fermix, :job, run], _meas, meta, at)
      when run in [:run_complete, :run_error] do
    status = if run == :run_error, do: "error", else: Map.get(meta, :status, "ok")

    close_root(state, meta, at, %{
      output: Map.get(meta, :output) || Map.get(meta, :error),
      status: status,
      metadata:
        compact(%{
          job_id: Map.get(meta, :job_id),
          run_id: Map.get(meta, :run_id),
          watcher_id: Map.get(meta, :watcher_id),
          delivery_id: Map.get(meta, :delivery_id),
          # A scheduled run's failure: whether it runs again (M106 §5.3).
          retry_disposition: Map.get(meta, :retry_disposition),
          retry_attempts: Map.get(meta, :retry_attempts),
          retry_at: Map.get(meta, :retry_at),
          # And what a heal made of it, and which heal (§5.4).
          heal: Map.get(meta, :heal),
          heal_id: Map.get(meta, :heal_id)
        })
    })
  end

  # A heal (M106 §5.4) has no run of its own: each phase (opened, joined,
  # delivered, delivery_failed, answered, closed) is a point event that becomes its own
  # self-closing trace, built inline and never tracked in state. Correlation
  # is by `heal_id`, and by `job_id` and `run_id` when a run moved it; nesting
  # under the run would resurrect a trace that has already shipped.
  def apply_event(state, [:fermix, :job, :heal], _meas, meta, at) do
    {state, [%{trace: job_heal_trace(state, meta, at), spans: []}]}
  end

  # A job's heal run (M106 §5.5) is a run kind of its own: its diagnosis drives
  # the loop under its own `heal_<job>_<ts>_<hex>` session, so it opens a ROOT
  # trace its tool and provider spans nest under. Its `parent_session`, the
  # failed run's, rides as correlation metadata only (hard-coded nil below):
  # that run's trace has shipped, and nesting would resurrect it. Bounded by
  # the run's watchdog (`max_duration_ms`), threaded by its job.
  def apply_event(state, [:fermix, :job, :heal_run_start], _meas, meta, at) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          parent_session: nil,
          kind: :job_heal_run,
          name: Map.get(meta, :agent),
          input: nil,
          thread_id: Map.get(meta, :job_id),
          max_duration_ms: Map.get(meta, :max_duration_ms),
          trace_metadata: heal_run_metadata(meta),
          at: at.at,
          mono: at.mono
        }

        {state, ref} = ensure_session(state, session_id, ctx)
        {adopt_opener(state, session_id, ref, ctx), []}
    end
  end

  # `complete` is a run whose loop finished, with or without a decision (its
  # `decision` says which, `none` for none); `error` one the watchdog stopped
  # or that failed, with its own status word and its error as the output.
  def apply_event(state, [:fermix, :job, run], _meas, meta, at)
      when run in [:heal_run_complete, :heal_run_error] do
    status = if run == :heal_run_error, do: Map.get(meta, :status, "error"), else: "ok"

    close_root(state, meta, at, %{
      output: Map.get(meta, :error),
      status: status,
      metadata: heal_run_metadata(meta)
    })
  end

  # The turn closed before its receipt could arrive. Keep one correlated
  # point per transition without opening an orphaned run in the tracker.
  def apply_event(state, [:fermix, :code, :notice], _meas, meta, at) do
    trace = %{
      id: Mapper.new_id(at.at),
      project_name: state.project,
      name: "code_notice:#{stringify(meta.phase)}",
      start_time: Mapper.iso(at.at),
      end_time: Mapper.iso(at.at),
      metadata: Map.take(meta, [:notice_id, :revision, :executor_id, :attempts])
    }

    {state, [%{trace: trace, spans: []}]}
  end

  # A message between two Code sessions can wait longer than the turn that
  # sent it runs, so each step it takes is a point of its own too.
  def apply_event(state, [:fermix, :code, :message], meas, meta, at) do
    trace = %{
      id: Mapper.new_id(at.at),
      project_name: state.project,
      name: "code_message:#{stringify(meta.state)}",
      start_time: Mapper.iso(at.at),
      end_time: Mapper.iso(at.at),
      metadata:
        meta
        |> Map.take([:message_id, :from_task, :to_task, :kind, :depth])
        |> Map.put(:waited_ms, meas.waited_ms)
    }

    {state, [%{trace: trace, spans: []}]}
  end

  # A session is asked for its recap minutes after its turn's root closed, in a
  # copy of its own: what came of it and what it cost are a point, and what it
  # said never reaches telemetry.
  def apply_event(state, [:fermix, :code, :recap], meas, meta, at) do
    trace = %{
      id: Mapper.new_id(at.at),
      project_name: state.project,
      name: "code_recap:#{stringify(meta.state)}",
      start_time: Mapper.iso(at.at),
      end_time: Mapper.iso(at.at),
      metadata:
        meta
        |> Map.take([:task_id, :vendor, :model, :attempt, :reason])
        |> Map.merge(
          Map.take(meas, [:duration_ms, :input_tokens, :cached_tokens, :output_tokens])
        )
    }

    {state, [%{trace: trace, spans: []}]}
  end

  # A terminal's approval requests are turned on or off by the owner in the
  # settings, or off by a look: no run stands around it, so it is a point.
  def apply_event(state, [:fermix, :code, :terminal_switch], _meas, meta, at) do
    trace = %{
      id: Mapper.new_id(at.at),
      project_name: state.project,
      name: "code_terminal_switch:#{stringify(meta.outcome)}",
      start_time: Mapper.iso(at.at),
      end_time: Mapper.iso(at.at),
      metadata: Map.take(meta, [:asked, :reason])
    }

    {state, [%{trace: trace, spans: []}]}
  end

  # A terminal's request can wait for hours, in a session Fermix runs no turn of,
  # so each step of one is a point, told together by its `request_id`.
  def apply_event(state, [:fermix, :code, :terminal_request], meas, meta, at) do
    trace = %{
      id: Mapper.new_id(at.at),
      project_name: state.project,
      name: "code_terminal_request:#{stringify(meta[:outcome] || meta.state)}",
      start_time: Mapper.iso(at.at),
      end_time: Mapper.iso(at.at),
      metadata:
        meta
        |> Map.take([:request_id, :vendor, :task_id, :decision_id, :by, :reason])
        |> Map.put(:waited_ms, meas.waited_ms)
    }

    {state, [%{trace: trace, spans: []}]}
  end

  # A coding-harness run (codex/claude) is its OWN root trace: the
  # spawning turn/cron rides as `origin_session_id` correlation metadata, NEVER a
  # parent_session. A detached run finishing after its
  # origin turn already closed would otherwise nest into — or resurrect — the
  # origin's trace and mint a broken second root (H7 fix; see the fermix repo
  # docs/design/CODING_HARNESS_ORCHESTRATION.md §11). run_start opens the root;
  # the run's provider/tool spans nest via the shared `harness_<run_id>` session;
  # run_complete/run_error close it. Bounded by the run's own max_duration
  # (sweep floor), not the idle TTL.
  #
  # A turn of Code has the same events, its session `harness_code_<turn_id>`, which
  # alone tells it from a run: both may name `rail` "code". What it was asked and
  # answered is left out. The owner's own is a root. One that is a run's work names
  # that run's session as its `parent_session`, and ends before it.
  def apply_event(state, [:fermix, :harness, :run_start], _meas, meta, at) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        kind = infer_kind(session_id)

        ctx = %{
          parent_session: if(kind == :code, do: meta[:parent_session]),
          kind: kind,
          code_owner: meta[:code_owner],
          name: Map.get(meta, :vendor) || Map.get(meta, :agent),
          input: unless(kind == :code, do: Map.get(meta, :input)),
          max_duration_ms: Map.get(meta, :max_duration_ms),
          trace_metadata:
            compact(%{
              run_id: Map.get(meta, :run_id),
              vendor: stringify(Map.get(meta, :vendor)),
              rail: stringify(Map.get(meta, :rail)),
              origin_kind: stringify(Map.get(meta, :origin_kind)),
              origin_session_id: Map.get(meta, :origin_session_id)
            }),
          at: at.at,
          mono: at.mono
        }

        {state, _ref} = ensure_session(state, session_id, ctx)
        {state, []}
    end
  end

  def apply_event(state, [:fermix, :harness, run], _meas, meta, at)
      when run in [:run_complete, :run_error] do
    status = if run == :run_error, do: "error", else: Map.get(meta, :status, "ok")

    close_root(state, meta, at, %{
      output: unless(code_turn?(meta), do: Map.get(meta, :output) || Map.get(meta, :error)),
      status: status,
      metadata:
        compact(%{
          run_id: Map.get(meta, :run_id),
          vendor: stringify(Map.get(meta, :vendor)),
          reason: Map.get(meta, :reason),
          exit_code: Map.get(meta, :exit_code),
          usage: Map.get(meta, :usage),
          origin_session_id: Map.get(meta, :origin_session_id)
        })
    })
  end

  # A harness liveness/progress point: a child span under the run's trace via the
  # shared harness session_id (never a root). It only fires while the run's own
  # root trace is open, so nesting is the whole point.
  def apply_event(state, [:fermix, :harness, :progress], meas, meta, at) do
    add_child_span(state, meta, at, &harness_progress_span(meta, meas, &1))
  end

  # A `/soul review` draft is a single bounded provider call minted with its own
  # `session_id` before any turn exists (see `SoulCuration.Telemetry`). run_start
  # opens its root trace; the provider.call span nests via the shared session_id;
  # run_complete/run_error close it. `parent_session` (the originating command)
  # is present when the draft was dispatched from a channel command.
  def apply_event(state, [:fermix, :soul_curation, :run_start], _meas, meta, at) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          parent_session: Map.get(meta, :parent_session),
          kind: :soul_curation,
          name: stringify(Map.get(meta, :mode)),
          input: Map.get(meta, :input),
          trace_metadata:
            compact(%{
              mode: stringify(Map.get(meta, :mode)),
              with_context: Map.get(meta, :with_context)
            }),
          at: at.at,
          mono: at.mono
        }

        {state, _ref} = ensure_session(state, session_id, ctx)
        {state, []}
    end
  end

  def apply_event(state, [:fermix, :soul_curation, run], _meas, meta, at)
      when run in [:run_complete, :run_error] do
    status = if run == :run_error, do: "error", else: Map.get(meta, :status, "ok")

    close_root(state, meta, at, %{
      output: Map.get(meta, :output) || Map.get(meta, :error),
      status: status,
      metadata:
        compact(%{
          mode: stringify(Map.get(meta, :mode)),
          route: Map.get(meta, :route),
          byte_delta: Map.get(meta, :byte_delta),
          line_delta: Map.get(meta, :line_delta),
          suspect: Map.get(meta, :suspect)
        })
    })
  end

  # A skill-curation cycle (MILESTONE_26_SKILL_CURATION §9) is a bounded
  # background run minted with its own session_id before any turn exists —
  # scheduled cycles are roots (no parent_session emitted), a manual
  # `/skills review` and a creation task pass the originating command session
  # through (the soul_curation shape).
  def apply_event(state, [:fermix, :skill_curation, :run_start], _meas, meta, at) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          parent_session: Map.get(meta, :parent_session),
          kind: :skill_curation,
          name: stringify(Map.get(meta, :stage)),
          input: nil,
          trace_metadata:
            compact(%{
              stage: stringify(Map.get(meta, :stage)),
              trigger: stringify(Map.get(meta, :trigger))
            }),
          at: at.at,
          mono: at.mono
        }

        {state, _ref} = ensure_session(state, session_id, ctx)
        {state, []}
    end
  end

  # Counts only — this compact map is the metadata allowlist for the run
  # bookends; a count field not named here never exports.
  def apply_event(state, [:fermix, :skill_curation, run], _meas, meta, at)
      when run in [:run_complete, :run_error] do
    status = if run == :run_error, do: "error", else: Map.get(meta, :status, "ok")

    close_root(state, meta, at, %{
      output: Map.get(meta, :error),
      status: status,
      metadata:
        compact(%{
          stage: stringify(Map.get(meta, :stage)),
          trigger: stringify(Map.get(meta, :trigger)),
          reason_kind: stringify(Map.get(meta, :reason_kind)),
          messages_scanned: Map.get(meta, :messages_scanned),
          checkpoints_included: Map.get(meta, :checkpoints_included),
          messages_dropped_caps: Map.get(meta, :messages_dropped_caps),
          dropped_unattributed: Map.get(meta, :dropped_unattributed),
          candidates: Map.get(meta, :candidates),
          dropped_disposition: Map.get(meta, :dropped_disposition),
          dropped_grounding: Map.get(meta, :dropped_grounding),
          dropped_invalid_name: Map.get(meta, :dropped_invalid_name),
          dropped_history_tainted: Map.get(meta, :dropped_history_tainted),
          dropped_overflow: Map.get(meta, :dropped_overflow),
          deferred: Map.get(meta, :deferred),
          delivered_deferred: Map.get(meta, :delivered_deferred),
          proposals_new: Map.get(meta, :proposals_new),
          proposals_update: Map.get(meta, :proposals_update),
          proposals_archive: Map.get(meta, :proposals_archive),
          archive_overflow: Map.get(meta, :archive_overflow),
          expired_pending: Map.get(meta, :expired_pending),
          expired_deferred: Map.get(meta, :expired_deferred),
          window_truncated: Map.get(meta, :window_truncated),
          delivery_status: stringify(Map.get(meta, :delivery_status)),
          skill: Map.get(meta, :skill)
        })
    })
  end

  # Owner proposal actions land days after the cycle trace shipped (the
  # tombstone would drop a child span), so each action is a point event that
  # becomes its own self-closing trace — the plugin-dist shape.
  def apply_event(state, [:fermix, :skill_curation, :proposal_actioned], meas, meta, at) do
    trace =
      Mapper.drop_nil(%{
        id: Mapper.new_id(at.at),
        project_name: state.project,
        name: "skillcur:#{stringify(Map.get(meta, :action))}",
        start_time: Mapper.iso(at.at),
        end_time: Mapper.iso(at.at),
        metadata:
          compact(%{
            action: stringify(Map.get(meta, :action)),
            kind: stringify(Map.get(meta, :kind)),
            age_ms: Map.get(meas, :age_ms)
          }),
        tags: ["skill_curation"]
      })

    {state, [%{trace: trace, spans: []}]}
  end

  # Realtime voice runs on its own WebSocket session. call_start opens the root
  # trace (carrying model/voice/device and the endpoint the call ran for); the
  # model turn and tool calls reuse the provider/tool spans and nest via the
  # shared session_id; call_stop closes it.
  def apply_event(state, [:fermix, :realtime, :call_start], _meas, meta, at) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          parent_session: nil,
          kind: :realtime,
          name: nil,
          input: nil,
          trace_metadata:
            compact(%{
              device_id: Map.get(meta, :device_id),
              endpoint: Map.get(meta, :endpoint),
              model: Map.get(meta, :model),
              voice: Map.get(meta, :voice),
              session_scope: Map.get(meta, :session_scope)
            }),
          at: at.at,
          mono: at.mono
        }

        {state, _ref} = ensure_session(state, session_id, ctx)
        {state, []}
    end
  end

  # `screen_feed_start`/`_stop` are bookends, not per-frame events: the individual
  # `frame_sent` events stay out of Opik on purpose (up to 20/minute would bury a
  # call's real spans), and the stop event's typed `reason` is what a reader needs.
  def apply_event(state, [:fermix, :realtime, phase], meas, meta, at)
      when phase in [
             :session_created,
             :session_updated,
             :provider_error,
             :reconnect,
             :screen_feed_start,
             :screen_feed_stop
           ] do
    add_child_span(
      state,
      meta,
      at,
      &Mapper.realtime_span(meta, meas, Keyword.put(&1, :phase, phase))
    )
  end

  # The call's accumulated audio usage rides as `call_stop` measurements; fold it
  # into the trace metadata so the realtime session's footprint survives at the
  # trace level (per-turn LLM spans still carry their own token usage).
  def apply_event(state, [:fermix, :realtime, :call_stop], meas, meta, at) do
    close_root(state, meta, at, %{
      status: "ok",
      metadata:
        compact(%{
          device_id: Map.get(meta, :device_id),
          model: Map.get(meta, :model),
          voice: Map.get(meta, :voice),
          # WHY the call ended (call_stop / max_session_duration /
          # provider_disconnected). Without it a teardown was indistinguishable
          # from a normal hang-up in the trace, which is what let a call Fermix
          # ended masquerade as the operator ending it.
          reason: Map.get(meta, :reason),
          input_audio_ms: Map.get(meas, :input_audio_ms),
          input_audio_tokens: Map.get(meas, :input_audio_tokens),
          estimated_cost_cents: Map.get(meas, :estimated_cost_cents),
          reported_cost_cents: Map.get(meas, :reported_cost_cents)
        })
    })
  end

  # An accessory call's link counters (M91), one span under the call's own
  # trace, on either run kind (`realtime` or `voice_live`): the session id is
  # the call's. Emitted as the call ends, so attached only while its run is
  # open, never opening one. The two sessionless accessory points (attach,
  # fault) are not subscribed, as pairing's are not.
  def apply_event(state, [:fermix, :accessory, :call_link], meas, meta, at) do
    attach_if_open(state, meta, at, &Mapper.accessory_call_link_span(meta, meas, &1))
  end

  # A voice call on a task engine, GPT Live (M41 §7) or Grok (M70 §09), is its
  # own run kind, and always a ROOT: the provider session owns the microphone
  # while every tool, memory lookup and model answer runs in a SEPARATE Fermix
  # turn the call delegated to. Those turns mint `voice_delegation_<n>` with
  # `parent_session` = the call id, which is the only link between the two — so
  # they nest here through the ordinary `resolve_trace` path and need no clause
  # of their own.
  def apply_event(state, [:fermix, :voice_live, :call_start], _meas, meta, at) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          # A call opened from a turn carries `parent_session` as correlation
          # only (the meeting precedent): the call outlives the turn that asked
          # for it, so nesting would drop every later span into the tombstone.
          parent_session: nil,
          kind: :voice_live,
          name: nil,
          input: nil,
          # A Live call is silent between delegations for minutes at a time; the
          # idle TTL would force-close it mid-call and the ledger-bearing
          # call_stop would then mint a second, empty root.
          max_duration_ms: Map.get(meta, :max_duration_ms),
          # GPT Live and Grok share this run kind (M70 §09): the engine and
          # the voice provider are what tell the two apart.
          trace_metadata:
            compact(%{
              device_id: Map.get(meta, :device_id),
              endpoint: Map.get(meta, :endpoint),
              model: Map.get(meta, :model),
              voice: Map.get(meta, :voice),
              engine: Map.get(meta, :engine),
              provider: Map.get(meta, :provider)
            }),
          at: at.at,
          mono: at.mono
        }

        {state, _ref} = ensure_session(state, session_id, ctx)
        {state, []}
    end
  end

  # A delegation that outlived its call (M56 §4.6) stops after the call's
  # call_stop shipped its root, emitted by the task's new owner: attached only
  # while the call's run is open, never opening one, which would ship as an
  # empty phantom root. The stop stays in the JSONL trace stream either way.
  def apply_event(
        state,
        [:fermix, :voice_live, :delegation_stop],
        meas,
        %{detached: true} = meta,
        at
      ) do
    attach_if_open(
      state,
      meta,
      at,
      &Mapper.voice_live_span(meta, meas, Keyword.put(&1, :phase, :delegation_stop))
    )
  end

  # Point spans for the call's lifecycle. A `provider_error` is deliberately NOT
  # terminal: a Live moderation refusal cuts the audio and the session keeps
  # running, so closing the trace here would truncate the rest of the call. A
  # phone's detach and resume (M87) are the call's too; the resume's
  # `duration_ms` is the gap, so its span covers the time the phone was away.
  def apply_event(state, [:fermix, :voice_live, phase], meas, meta, at)
      when phase in [
             :session_started,
             :delegation_start,
             :delegation_stop,
             :provider_error,
             :phone_detached,
             :phone_resumed
           ] do
    add_child_span(
      state,
      meta,
      at,
      &Mapper.voice_live_span(meta, meas, Keyword.put(&1, :phase, phase))
    )
  end

  # Voice is DURATION-priced: the ledger folds into the trace metadata as
  # seconds plus integer millicents, never as tokens — a Live minute is billed
  # by the clock and there is no token count to express it with. The nested
  # delegation turns keep their own token usage on their own llm spans, so the
  # two costs stay separately attributed rather than double-counted.
  def apply_event(state, [:fermix, :voice_live, :call_stop], meas, meta, at) do
    close_root(state, meta, at, %{
      status: "ok",
      metadata:
        compact(%{
          device_id: Map.get(meta, :device_id),
          model: Map.get(meta, :model),
          voice: Map.get(meta, :voice),
          engine: Map.get(meta, :engine),
          provider: Map.get(meta, :provider),
          # Which connection a GPT Live call opened (M117 Stage 3): websocket,
          # or webrtc for a 1.2 call whose voice sees; absent on Grok.
          connection: Map.get(meta, :connection),
          provider_session_id: Map.get(meta, :provider_session_id),
          # WHY the call ended (call_stop / max_session_duration /
          # provider_disconnected / session_expired).
          reason: Map.get(meta, :reason),
          voice_seconds: Map.get(meas, :voice_seconds),
          voice_cost_millicents: Map.get(meas, :voice_cost_millicents),
          # Grok also bills each text item it was sent; a GPT Live call has no
          # such charge and sends no count, so the key is absent, never 0.
          voice_text_items: Map.get(meas, :voice_text_items),
          backend_turns: Map.get(meas, :backend_turns),
          # 0/1: an incomplete finalization must stay visible rather than read
          # as a measured zero-cost call.
          accounting_complete: Map.get(meas, :accounting_complete),
          # How long the owner waited on a Grok call, kept apart from the
          # backend task's own time (its delegation span): the provider's
          # generation and the audible end-to-end latency. A latency with no
          # sample is absent, never 0.
          user_turns: Map.get(meas, :user_turns),
          generation_latency_ms_median: Map.get(meas, :generation_latency_ms_median),
          generation_latency_ms_max: Map.get(meas, :generation_latency_ms_max),
          audible_latency_ms_median: Map.get(meas, :audible_latency_ms_median),
          audible_latency_ms_max: Map.get(meas, :audible_latency_ms_max)
        })
    })
  end

  # Plugin distribution ops ([:fermix, :plugin, :dist]): install/uninstall/gc
  # run in the installer or a CLI VM with no agent session, so each
  # op is a point event that becomes its own self-closing trace — emitted
  # immediately, never tracked in state.
  def apply_event(state, [:fermix, :plugin, :dist], meas, meta, at) do
    duration_ms = Map.get(meas, :duration_ms, 0)
    started = Mapper.start_of(at.at, duration_ms)

    trace =
      Mapper.drop_nil(%{
        id: Mapper.new_id(started),
        project_name: state.project,
        name: "dist:#{stringify(Map.get(meta, :op))}",
        start_time: Mapper.iso(started),
        end_time: Mapper.iso(at.at),
        metadata:
          compact(%{
            plugin: Map.get(meta, :plugin),
            version: Map.get(meta, :version),
            result: stringify(Map.get(meta, :result)),
            reason: stringify(Map.get(meta, :reason)),
            duration_ms: duration_ms
          }),
        tags: ["dist"]
      })

    {state, [%{trace: trace, spans: []}]}
  end

  # Plugin auth ops ([:fermix, :plugin, :auth]): login/refresh/logout/set/clear
  # run in a setup flow or a management job with no agent session, so
  # each op is a point event that becomes its own self-closing trace, built
  # exactly like the dist trace and never tracked in state. The emitter's
  # allowlist is the whole metadata: a class, and for a refused sign-in client
  # the vendor's own code and description, never the raw reason.
  def apply_event(state, [:fermix, :plugin, :auth], meas, meta, at) do
    duration_ms = Map.get(meas, :duration_ms, 0)
    started = Mapper.start_of(at.at, duration_ms)

    trace =
      Mapper.drop_nil(%{
        id: Mapper.new_id(started),
        project_name: state.project,
        name: "auth:#{stringify(Map.get(meta, :op))}",
        start_time: Mapper.iso(started),
        end_time: Mapper.iso(at.at),
        metadata:
          compact(%{
            plugin: Map.get(meta, :plugin),
            result: stringify(Map.get(meta, :result)),
            error_class: stringify(Map.get(meta, :error_class)),
            vendor_error: Map.get(meta, :vendor_error),
            vendor_description: Map.get(meta, :vendor_description),
            duration_ms: duration_ms
          }),
        tags: ["auth"]
      })

    {state, [%{trace: trace, spans: []}]}
  end

  # Outbound MCP client lifecycle ([:fermix, :mcp_client, :lifecycle]). Routing
  # is decided by ONE classifier — "did this phase happen inside an agent turn?"
  # — not by a fallback: the two shapes are two distinct situations, not two
  # attempts at the same one.
  #
  # `initialize`/`discover`/`ready`/`teardown`/`owner_down` fire at client boot
  # and teardown, where no turn exists. Routing them through `add_child_span`
  # would drop them outright (nil session_id) or, given a non-turn id, mint a
  # phantom root whose `infer_kind/1` falls through to `:subagent` — the
  # orphan-span bug M27 §11.1 warns about. So they build a self-closing trace
  # inline, exactly like `[:fermix, :plugin, :dist]`, and are never tracked in
  # state.
  #
  # `security_block`/`drift`/`reconnect` CAN occur mid-turn (a call proxy
  # rejection, a contract drift noticed on invoke), so they nest under the turn
  # when it supplied its session_id, and self-close when it did not.
  def apply_event(state, [:fermix, :mcp_client, :lifecycle], meas, meta, at) do
    session_id = Map.get(meta, :session_id)

    if Map.get(meta, :phase) in @mcp_client_turn_phases and is_binary(session_id) do
      add_child_span(state, meta, at, &Mapper.mcp_client_span(meta, meas, &1))
    else
      {state, [%{trace: mcp_client_trace(state, meas, meta, at), spans: []}]}
    end
  end

  # A fired failure-deadline timeout ([:fermix, :timeout, :expired]): a point
  # span under the run's trace via the shared session_id, flagged errored so a
  # deadline that fired mid-run is visible rather than only inferable from a
  # missing child span. session_id nil → place_under no-ops (nothing to nest).
  def apply_event(state, [:fermix, :timeout, :expired], meas, meta, at) do
    add_child_span(state, meta, at, &Mapper.timeout_span(meta, meas, &1))
  end

  # An operator turn's workspace save of its inbound attachments
  # ([:fermix, :attachment, :save], M67 D1): a point span under the turn's trace
  # via the shared session_id, emitted before the turn's first provider call.
  # session_id nil → place_under no-ops.
  def apply_event(state, [:fermix, :attachment, :save], meas, meta, at) do
    add_child_span(state, meta, at, &Mapper.attachment_save_span(meta, meas, &1))
  end

  # A read or an edit of the owner's lists ([:fermix, :checklist, :read |
  # :edit], M85): a point span under the turn or job run that made it, via the
  # shared session_id, lasting the store's transaction. Counts and words of
  # Fermix's own only. session_id nil → place_under no-ops.
  def apply_event(state, [:fermix, :checklist, kind], meas, meta, at)
      when kind in [:read, :edit] do
    add_child_span(state, meta, at, &Mapper.checklist_span(kind, meta, meas, &1))
  end

  # A read or an edit of the owner's trips ([:fermix, :trip, :read | :edit],
  # M89): a point span under the turn or job run that made it, via the shared
  # session_id, lasting the store's transaction. Counts and words of Fermix's
  # own only. session_id nil → place_under no-ops.
  def apply_event(state, [:fermix, :trip, kind], meas, meta, at) when kind in [:read, :edit] do
    add_child_span(state, meta, at, &Mapper.trip_span(kind, meta, meas, &1))
  end

  # The trip placer's run (M89 D13 B) places the stops a trip keeps waiting,
  # minted `trip_place:<hex>` by the engine, which no turn asked for: always a
  # root. run_start opens it, each trip it writes nests as that trip's
  # trip_edit span via the shared session id, and one closer ends it:
  # run_complete with what it placed, what still waits and what stopped
  # waiting, or run_error, from the run (the store's refusal) or from the
  # placer when the run raised or passed its bound (`crashed`, `overran`,
  # with the kind as `reason`). Counts and Fermix's own
  # words only: no stop's words or place ride.
  def apply_event(state, [:fermix, :trip_place, :run_start], meas, meta, at) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          parent_session: nil,
          kind: :trip_place,
          name: nil,
          input: nil,
          trace_metadata:
            compact(%{
              trigger: stringify(Map.get(meta, :trigger)),
              waiting_at_start: Map.get(meas, :waiting),
              unresolved_towns: Map.get(meas, :unresolved_towns)
            }),
          at: at.at,
          mono: at.mono
        }

        {state, _ref} = ensure_session(state, session_id, ctx)
        {state, []}
    end
  end

  # Counts only: this compact map is the run's metadata allowlist.
  def apply_event(state, [:fermix, :trip_place, run], meas, meta, at)
      when run in [:run_complete, :run_error] do
    close_root(state, meta, at, %{
      status: if(run == :run_error, do: "error", else: "ok"),
      error_info: trip_place_error_info(run, meta),
      metadata:
        compact(%{
          trigger: stringify(Map.get(meta, :trigger)),
          reason: Map.get(meta, :reason),
          backend: Map.get(meta, :backend),
          skipped: stringify(Map.get(meta, :skipped)),
          stop_reason: stringify(Map.get(meta, :stop_reason)),
          stop_code: Map.get(meta, :stop_code),
          placed: Map.get(meas, :placed),
          waiting: Map.get(meas, :waiting),
          stopped_waiting: Map.get(meas, :stopped_waiting),
          expired: Map.get(meas, :expired),
          superseded: Map.get(meas, :superseded),
          lookups: Map.get(meas, :lookups),
          trips: Map.get(meas, :trips),
          failed: Map.get(meas, :failed),
          towns: Map.get(meas, :towns),
          towns_found: Map.get(meas, :towns_found),
          towns_not_found: Map.get(meas, :towns_not_found),
          towns_stop_reason: stringify(Map.get(meta, :towns_stop_reason)),
          duration_us: Map.get(meas, :duration_us)
        })
    })
  end

  # In-loop context compaction ([:fermix, :agent_loop, :context_compaction]) and
  # the recovery rounds after a provider refused a request as too large
  # ([:fermix, :agent_loop, :context_recovery]): point spans under the run that
  # was compacting, via the shared session_id (parent_session nests a subagent's
  # under its delegating turn). session_id nil → place_under no-ops.
  def apply_event(state, [:fermix, :agent_loop, :context_compaction], meas, meta, at) do
    add_child_span(state, meta, at, &Mapper.context_compaction_span(meta, meas, &1))
  end

  def apply_event(state, [:fermix, :agent_loop, :context_recovery], meas, meta, at) do
    add_child_span(state, meta, at, &Mapper.context_recovery_span(meta, meas, &1))
  end

  # Conversation compaction ([:fermix, :compaction, :auto | :auto_skipped |
  # :forced]), one rule: a skip whose reason says compaction was never due is
  # nothing, and every other event is its own self-closing trace holding its
  # one span (`compaction_trace/5`), whichever compaction it belongs to. A
  # compaction is a run beside its turn, as the memory review is, never in it:
  # a pass reports only when its summary call ends, so nesting one would let a
  # slow summary call open the turn's trace early, or leave it idle past the
  # sweep, which then ships a stub and drops the rest of the turn.
  def apply_event(state, [:fermix, :compaction, :auto_skipped], _meas, %{reason: reason}, _at)
      when reason in @compaction_never_due_reasons,
      do: {state, []}

  def apply_event(state, [:fermix, :compaction, kind] = event, meas, meta, at)
      when kind in [:auto, :auto_skipped, :forced] do
    {state, [compaction_trace(state, event, meas, meta, at)]}
  end

  # Proactive reminder lifecycle ([:fermix, :reminder, :lifecycle]). A reminder
  # delivery is not an agent run — no provider call, no turn, and by design no
  # session_id (M30 §6.4) — so every phase is a point event that becomes its own
  # self-closing trace, built inline exactly like [:fermix, :plugin, :dist] and
  # never tracked in state. Correlation is by event/reminder ids; nesting one
  # under a session would mint the phantom root M27 §11.1 warns about.
  def apply_event(state, [:fermix, :reminder, :lifecycle], meas, meta, at) do
    {state, [%{trace: reminder_trace(state, meas, meta, at), spans: []}]}
  end

  # An open-loop check-in (M78 §09) drives the loop in its own context, so it
  # owns a session and gets a real root trace with the run's provider/tool spans
  # nested under it.
  #
  # `parent_session` is hard-coded nil: the scheduler spawned the run, not
  # another run, and the turn that captured the loop closed days before. There
  # is deliberately no `thread_id` either — the family never carries the
  # delivery destination, so the run is an unthreaded root, found by its
  # `open_loop_` session prefix and its `open_loop_id`.
  #
  # The session id is `open_loop_<id>_<touch>`, and a run that timed out or
  # failed is retried under the same touch seconds later, inside the
  # closed-session tombstone window. An opener is a new run by definition, never
  # a late span of the one that shipped, so it lifts that session's tombstone
  # before opening; otherwise the retry's provider and tool spans would be
  # dropped as late arrivals.
  def apply_event(state, [:fermix, :open_loop, :checkin, :start], _meas, meta, at) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          parent_session: nil,
          kind: :open_loop_checkin,
          name: Map.get(meta, :agent),
          input: nil,
          max_duration_ms: Map.get(meta, :max_duration_ms),
          trace_metadata: open_loop_checkin_metadata(meta),
          at: at.at,
          mono: at.mono
        }

        state = %{state | closed_sessions: Map.delete(state.closed_sessions, session_id)}
        {state, _ref} = ensure_session(state, session_id, ctx)
        {state, []}
    end
  end

  # `complete` closes a run that reached a decision — `spoke`, `silent`,
  # `later`, `closed`, `empty`, `delivery_failed` — and each is a run that finished, so
  # the status is "ok" and the `outcome` says which. Only a run that never
  # reached one (`error`) carries its own status word (`timeout`/`error`). The
  # sent text rides `output` and exists only when content capture is on.
  def apply_event(state, [:fermix, :open_loop, :checkin, run], _meas, meta, at)
      when run in [:complete, :error] do
    status = if run == :error, do: Map.get(meta, :status, "error"), else: "ok"

    close_root(state, meta, at, %{
      output: Map.get(meta, :output) || Map.get(meta, :error),
      status: status,
      metadata: open_loop_checkin_metadata(meta)
    })
  end

  # A skipped check-in and a settled loop have no run behind them: a skip never
  # reached a model, and a settlement is one row write. Each is a point event
  # that becomes its own self-closing trace, built inline like the reminder
  # lifecycle and never tracked in state. Correlation is by `open_loop_id`; a
  # settlement's `session_id` names the settling turn as metadata only, because
  # nesting under it would resurrect a turn that may already have shipped.
  def apply_event(state, [:fermix, :open_loop, :skipped], _meas, meta, at) do
    name = "open_loop:#{stringify(Map.get(meta, :reason))}"
    {state, [%{trace: open_loop_point_trace(state, name, meta, at), spans: []}]}
  end

  def apply_event(state, [:fermix, :open_loop, :settled], _meas, meta, at) do
    {state, [%{trace: open_loop_point_trace(state, "open_loop:settled", meta, at), spans: []}]}
  end

  # A scheduler fault (a failed scan, claim, release, timer read, boot sweep or
  # check-in start) is the same kind of point event: its own self-closing trace,
  # carrying the stage and the emitter's derived `error_class`, never a reason.
  def apply_event(state, [:fermix, :open_loop, :fault], _meas, meta, at) do
    {state, [%{trace: open_loop_point_trace(state, "open_loop:fault", meta, at), spans: []}]}
  end

  # A follow-up's outcome (M83 §07: the owner replied within the day, or did
  # not) is one more point event: its own self-closing trace carrying the loop,
  # the rung, the outcome and, for a reply, `reply_after_ms` from the
  # measurements, never any text. An observing turn's `session_id` is metadata,
  # never a parent, as a settlement's is.
  def apply_event(state, [:fermix, :open_loop, :reaction], meas, meta, at) do
    meta = Map.merge(meta, Map.take(meas, [:reply_after_ms]))
    {state, [%{trace: open_loop_point_trace(state, "open_loop:reaction", meta, at), spans: []}]}
  end

  # A Live call's gist (M56 §4.2, §7) is one bounded summarising call made
  # after the call's own run closed at `call_stop`, minted with its own
  # `voice_gist:<call_uuid>` session: a root of its own, never nested under the
  # call, tied to it by `call_uuid` as metadata. run_start opens it, its
  # provider call nests via the shared session id, run_complete/run_error close
  # it. Sizes and status only: the run carries no speech and no gist.
  def apply_event(state, [:fermix, :voice_gist, :run_start], _meas, meta, at) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          parent_session: nil,
          kind: :voice_gist,
          name: nil,
          input: nil,
          trace_metadata: voice_gist_metadata(meta),
          at: at.at,
          mono: at.mono
        }

        {state, _ref} = ensure_session(state, session_id, ctx)
        {state, []}
    end
  end

  def apply_event(state, [:fermix, :voice_gist, run], meas, meta, at)
      when run in [:run_complete, :run_error] do
    close_root(state, meta, at, %{
      status: Map.get(meta, :status),
      error_info: voice_gist_error_info(run, meta),
      metadata:
        compact(
          Map.merge(voice_gist_metadata(meta), %{
            status: Map.get(meta, :status),
            duration_ms: Map.get(meas, :duration_ms),
            gist_bytes: Map.get(meas, :gist_bytes)
          })
        )
    })
  end

  # A cue filter call (M60 §14) is one bounded model call deciding one cue for
  # one watcher, minted with its own `cue_filter_<watcher>_<ts>_<hex>` session
  # by the dispatcher, which no turn asked for: always a root. run_start opens
  # it, its provider call nests via the shared session id, and one closer ends
  # it once the decision is written: run_complete with the decision, run_error
  # with the wall it hit (`provider_failure`, `content_failure`, `aborted`,
  # `stale`, `settle_failed`) and the failure's typed kind. Ids and labels only:
  # the cue's text and the decision's reason never reach these events.
  def apply_event(state, [:fermix, :cue_filter, :run_start], _meas, meta, at) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          parent_session: nil,
          kind: :cue_filter,
          name: nil,
          input: nil,
          trace_metadata: cue_filter_metadata(meta),
          at: at.at,
          mono: at.mono
        }

        {state, _ref} = ensure_session(state, session_id, ctx)
        {state, []}
    end
  end

  def apply_event(state, [:fermix, :cue_filter, run], meas, meta, at)
      when run in [:run_complete, :run_error] do
    close_root(state, meta, at, %{
      status: Map.get(meta, :status),
      error_info: cue_filter_error_info(run, meta),
      metadata:
        compact(
          Map.merge(cue_filter_metadata(meta), %{
            status: Map.get(meta, :status),
            decision: Map.get(meta, :decision),
            error_kind: Map.get(meta, :error_kind),
            duration_ms: Map.get(meas, :duration_ms)
          })
        )
    })
  end

  # Cue lifecycle ([:fermix, :cue, :lifecycle], M60 §14): one stable name for
  # every item and delivery transition, placed by its session id alone.
  #
  # - No session (`accepted` … `expired`, the two error phases, and a `none`
  #   watcher's `passed`): a self-closing `cue:<phase>` trace, built inline like
  #   the reminder lifecycle's and never tracked in state.
  # - The session of a filter call or a cue run that is open: a child span of
  #   that run (filter phases under the `cue_filter_` root, run and proposal
  #   phases under the run's `cron_` root).
  # - `claimed` (a cue run) and `follow_up_started` (a watcher's follow-up run)
  #   are traced by the scheduler before the runner exists, so they may open
  #   the run's session themselves; the job's opener adopts it (`adopt_opener/4`).
  # - Any other session, closed or never seen (a proposal confirmed after its
  #   run shipped, a crashed run reaped later): a self-closing trace carrying the
  #   session id, so the phase is neither dropped at the tombstone nor left as a
  #   phantom root.
  def apply_event(state, [:fermix, :cue, :lifecycle], meas, meta, at) do
    if cue_nests?(state, meta) do
      add_child_span(state, meta, at, &cue_span(meta, meas, &1))
    else
      {state, [%{trace: cue_trace(state, meas, meta, at), spans: []}]}
    end
  end

  # A meeting run (M21 §11.1) is a detached run that outlives the turn which
  # asked for it: the Session joins the call, streams transcript for an hour,
  # then summarizes and delivers. So it is its OWN root trace and
  # `parent_session` rides as correlation metadata only, never as a parent (the
  # harness reason: the originating turn ships long first, so nesting would drop
  # every later span into the tombstone and mint a broken second root when the
  # closer finally arrives). run_start opens the root; the phase spans and the
  # run's provider/tool spans nest via the shared `meeting_<id>_<ts>` session;
  # run_complete/run_error close it. `url`/`title` reach this module only when
  # the operator turned content capture on (a meeting URL can embed a passcode).
  def apply_event(state, [:fermix, :meeting, :run_start], _meas, meta, at) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          parent_session: nil,
          kind: :meeting,
          name: Map.get(meta, :agent),
          input: Map.get(meta, :url),
          # A quiet meeting emits nothing between phase transitions, which can
          # outlast the idle TTL — the run's own cap is the honest sweep floor.
          max_duration_ms: Map.get(meta, :max_duration_ms),
          trace_metadata: meeting_metadata(meta),
          at: at.at,
          mono: at.mono
        }

        {state, _ref} = ensure_session(state, session_id, ctx)
        {state, []}
    end
  end

  # `run_complete` carries the delivered run's counters; `run_error` carries the
  # TERMINAL STATE word (`failed`, `refused`, …), which is the diagnosis — the
  # generic "error" would erase which wall the meeting hit — plus `error_info`
  # so the failure is filterable in Opik rather than only readable.
  def apply_event(state, [:fermix, :meeting, run], meas, meta, at)
      when run in [:run_complete, :run_error] do
    status =
      if run == :run_error,
        do: Map.get(meta, :status, "error"),
        else: Map.get(meta, :status, "ok")

    close_root(state, meta, at, %{
      output: Map.get(meta, :error),
      status: status,
      error_info: meeting_error_info(run, meta),
      metadata: compact(Map.merge(meeting_metadata(meta), meeting_counters(meas)))
    })
  end

  # One Session state transition: a point span under the run's trace via the
  # shared session_id. `reason` is a typed end_reason/detail atom, never free
  # text, so a phase span carries no meeting content.
  def apply_event(state, [:fermix, :meeting, :phase], meas, meta, at) do
    add_child_span(state, meta, at, &Mapper.meeting_phase_span(meta, meas, &1))
  end

  # A phone call (M94 §11) is the meeting's shape: a detached run that outlives
  # the turn which asked for it, so it is its OWN root and the requesting
  # turn's session rides as `parent_session` correlation metadata only.
  # run_start opens the root, bounded by the call's own `max_duration_ms`; the
  # call's backend turns and provider spans nest via the shared
  # `phone_call_<id>` session; run_complete/run_error close it. No number,
  # mandate or transcript reaches these events, so the root carries none.
  def apply_event(state, [:fermix, :phone_call, :run_start], _meas, meta, at) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          parent_session: nil,
          kind: :phone_call,
          name: Map.get(meta, :agent),
          input: nil,
          max_duration_ms: Map.get(meta, :max_duration_ms),
          trace_metadata: phone_call_metadata(meta),
          at: at.at,
          mono: at.mono
        }

        {state, _ref} = ensure_session(state, session_id, ctx)
        {state, []}
    end
  end

  # `run_error` carries the terminal status word (`failed`, `dispatch_unknown`,
  # `closure_unconfirmed`) and the vendor's own words, which are the diagnosis.
  def apply_event(state, [:fermix, :phone_call, run], meas, meta, at)
      when run in [:run_complete, :run_error] do
    status =
      if run == :run_error,
        do: Map.get(meta, :status, "error"),
        else: Map.get(meta, :status, "ok")

    close_root(state, meta, at, %{
      output: Map.get(meta, :vendor_message) || Map.get(meta, :error),
      status: status,
      error_info: phone_call_error_info(run, meta),
      metadata: compact(Map.merge(phone_call_metadata(meta), phone_call_end(meta, meas)))
    })
  end

  # A management Doctor run (M34 §5) is a bounded background run minted with its
  # own `doctor:<rand>` session before any check executes. It is always a root:
  # the app asks the daemon directly, so there is no originating turn to nest
  # under.
  def apply_event(state, [:fermix, :doctor, :session_start], meas, meta, at) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          parent_session: Map.get(meta, :parent_session),
          kind: :doctor,
          name: stringify(Map.get(meta, :scope)),
          input: nil,
          trace_metadata:
            compact(%{
              scope: stringify(Map.get(meta, :scope)),
              budget_ms: Map.get(meta, :budget_ms),
              checks: Map.get(meas, :checks)
            }),
          at: at.at,
          mono: at.mono
        }

        {state, _ref} = ensure_session(state, session_id, ctx)
        {state, []}
    end
  end

  # Counts only — this compact map is the metadata allowlist for the run
  # bookends, and `status` carries the run's TERMINAL word (`completed`,
  # `cancelled`, `timed_out`) rather than a generic "ok" that would erase which
  # bound the run hit.
  def apply_event(state, [:fermix, :doctor, run], _meas, meta, at)
      when run in [:session_complete, :session_error] do
    status = if run == :session_error, do: "error", else: Map.get(meta, :status, "completed")

    close_root(state, meta, at, %{
      output: Map.get(meta, :error),
      status: status,
      metadata:
        compact(%{
          scope: stringify(Map.get(meta, :scope)),
          budget_ms: Map.get(meta, :budget_ms),
          reason_kind: stringify(Map.get(meta, :reason_kind)),
          checks_total: Map.get(meta, :checks_total),
          passed: Map.get(meta, :passed),
          warning: Map.get(meta, :warning),
          failed: Map.get(meta, :failed),
          unavailable: Map.get(meta, :unavailable),
          skipped: Map.get(meta, :skipped),
          cancelled: Map.get(meta, :cancelled),
          timed_out: Map.get(meta, :timed_out)
        })
    })
  end

  # A management job (M34 native setup §7.3) is a bounded background run minted
  # with its own `job:<rand>` session before its body executes
  # (`computer.job:<rand>` on a computer linked to its server). Like a Doctor
  # run it is always a root: the app asks the daemon directly, so there is no
  # originating turn to nest under. A provider call made inside the run carries
  # the same session id and lands as its child.
  def apply_event(state, [:fermix, :management_job, :start], _meas, meta, at) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          parent_session: nil,
          kind: :management_job,
          name: stringify(Map.get(meta, :kind)),
          input: nil,
          trace_metadata:
            compact(%{
              kind: stringify(Map.get(meta, :kind)),
              budget_ms: Map.get(meta, :budget_ms)
            }),
          at: at.at,
          mono: at.mono
        }

        {state, _ref} = ensure_session(state, session_id, ctx)
        {state, []}
    end
  end

  # `status` carries the run's TERMINAL word (`completed`, `failed`,
  # `cancelled`, `timed_out`) rather than a generic "ok", and the failure
  # sentence is the daemon's own operator copy — never an operation result.
  def apply_event(state, [:fermix, :management_job, :complete], _meas, meta, at) do
    close_root(state, meta, at, %{
      output: Map.get(meta, :error),
      status: Map.get(meta, :status, "completed"),
      metadata:
        compact(%{
          kind: stringify(Map.get(meta, :kind)),
          budget_ms: Map.get(meta, :budget_ms),
          failure_code: Map.get(meta, :failure_code)
        })
    })
  end

  # A computer-use session (M42 slice 1 §3) is a run kind and always a ROOT. The
  # session is keyed by conversation and reused across turns, so it OUTLIVES the
  # turn that opened it: `parent_session` rides as correlation metadata only,
  # never as a parent (the meeting/harness/voice_live reason). Nesting it would
  # let a mid-turn `session_error` — a sidecar exit, a poison reset — close and
  # ship the TURN's trace, tombstoning everything the turn did afterwards, and a
  # session ending after its turn would mint a phantom second root. The actions
  # stay under the turn as ordinary tool spans, joined to this run by the
  # `cu_session` key they carry.
  #
  # One session is normally MORE THAN ONE root here, by design. This root
  # receives nothing between its opener and its bookend (the actions ride the
  # turn) and a session lives as long as the conversation wants it, so it is
  # normally swept on the idle TTL and ships with no counts; the closing bookend
  # then opens a CONTINUATION root under the same id, and that one carries
  # `actions`, `duration_ms`, the status and any `error_info`. There is no
  # `max_duration_ms` to pass because a computer-use session has no cap of its
  # own, and an invented one would be a fabricated measurement. The JSONL stream
  # is the complete record (docs/TELEMETRY_CONTRACT.md).
  def apply_event(state, [:fermix, :computer_use, :session_start], _meas, meta, at) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          parent_session: nil,
          kind: :computer_use,
          name: nil,
          input: nil,
          trace_metadata: computer_use_metadata(meta),
          at: at.at,
          mono: at.mono
        }

        {state, _ref} = ensure_session(state, session_id, ctx)
        {state, []}
    end
  end

  # `session_error` carries the emitter's bounded reason, and `error_info` is
  # what makes a session that died on its sidecar filterable in Opik rather than
  # findable only by reading the output text.
  def apply_event(state, [:fermix, :computer_use, verb], meas, meta, at)
      when verb in [:session_complete, :session_error] do
    reason = stringify(Map.get(meta, :reason))

    close_root(state, meta, at, %{
      output: reason,
      status: if(verb == :session_error, do: "error", else: "ok"),
      error_info: computer_use_error_info(verb, reason),
      metadata:
        compact(
          Map.merge(computer_use_metadata(meta), %{
            actions: Map.get(meas, :actions),
            duration_ms: Map.get(meas, :duration_ms)
          })
        )
    })
  end

  # Pause and resume are in-run lifecycle markers, not actions: point spans under
  # the session's own wrapper (the `[:fermix, :meeting, :phase]` shape). A marker
  # arriving after the run closed hits the tombstone and is dropped rather than
  # resurrecting the run as an empty second root — the JSONL stream still has it.
  #
  # The parent is dropped for the same reason the opener never sets one: without
  # this, a marker that has to CREATE the run (its root already swept and the
  # tombstone pruned, while the opening turn is still open) would build it inside
  # the turn's trace, and the next bookend's `close_root` would ship that turn
  # early. A marker can open or join the run's own root, and nothing else.
  def apply_event(state, [:fermix, :computer_use, verb], meas, meta, at)
      when verb in [:session_pause, :session_resume] do
    meta = Map.put(meta, :parent_session, nil)

    add_child_span(
      state,
      meta,
      at,
      &Mapper.computer_use_span(meta, meas, Keyword.put(&1, :phase, verb))
    )
  end

  # An invocation (M97 §6.2) is a run kind on the computer that runs it, and
  # always a ROOT there. The turn that asked is on another machine's trace (the
  # server's), so `parent_session` rides as correlation metadata only, as for
  # computer use: a turn's id is minted per engine, so here it can name an
  # unrelated turn of this computer's own, and nesting under it would put the
  # invocation in that turn's trace and let the bookend ship it. The model's
  # call stays on the server as one tool exec, joined by its `invocation` key.
  #
  # `ok`, `cancelled` and `refused` close with `:complete`; `failed`,
  # `timed_out` and `unknown` with `:error`, which alone carries `error_info`.
  # An invocation that outlives the idle TTL ships its root then, and its
  # bookend opens a continuation root under the same id, as computer use does.
  def apply_event(state, [:fermix, :computer_invocation, :start], meas, meta, at) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          parent_session: nil,
          kind: :computer_invocation,
          name: nil,
          input: nil,
          trace_metadata: Mapper.computer_invocation_root(:start, meta, meas).metadata,
          at: at.at,
          mono: at.mono
        }

        {state, _ref} = ensure_session(state, session_id, ctx)
        {state, []}
    end
  end

  def apply_event(state, [:fermix, :computer_invocation, verb], meas, meta, at)
      when verb in [:complete, :error] do
    root = Mapper.computer_invocation_root(verb, meta, meas)

    close_root(state, meta, at, %{
      status: root.status,
      error_info: root.error_info,
      metadata: root.metadata
    })
  end

  def apply_event(state, _event, _meas, _meta, _at), do: {state, []}

  @doc """
  Force-close abandoned traces. A scheduled run with a duration floor is closed
  only once past that absolute deadline (its max wall-clock duration + grace);
  every other trace uses the idle TTL (no event within `ttl_ms`).
  """
  @spec sweep(%__MODULE__{}, integer()) :: {%__MODULE__{}, [closed()]}
  def sweep(state, now_mono) do
    stale =
      for {trace_id, acc} <- state.traces,
          stale?(acc, now_mono, state.ttl_ms),
          do: trace_id

    {state, closed} =
      Enum.reduce(stale, {state, []}, fn trace_id, {st, closed} ->
        {st, one} = emit_trace(st, trace_id)
        {st, closed ++ List.wrap(one)}
      end)

    {prune_closed_sessions(state, now_mono), closed}
  end

  # Tombstones are bounded by age: past the TTL a late span can no longer belong
  # to that turn, so the entry is dropped and the session id behaves as new again.
  defp prune_closed_sessions(state, now_mono) do
    ttl_us = @closed_session_ttl_ms * 1_000

    kept =
      for {sid, closed_at} <- state.closed_sessions,
          now_mono - closed_at < ttl_us,
          into: %{},
          do: {sid, closed_at}

    %{state | closed_sessions: kept}
  end

  # A live owner may wait days. Only apply the ordinary idle grace once
  # that local process has disappeared without its terminal event.
  defp stale?(%{sweep_floor_mono: {:owner, pid}} = acc, now, ttl),
    do: now - acc.last_seen_mono > ttl * 1000 and not Process.alive?(pid)

  defp stale?(%{sweep_floor_mono: floor}, now_mono, _ttl_ms) when is_integer(floor),
    do: now_mono > floor

  defp stale?(acc, now_mono, ttl_ms),
    do: now_mono - acc.last_seen_mono > ttl_ms * 1000

  @doc "All currently-open traces flushed immediately (used at shutdown / replay end)."
  @spec drain(%__MODULE__{}) :: {%__MODULE__{}, [closed()]}
  def drain(state) do
    Enum.reduce(Map.keys(state.traces), {state, []}, fn trace_id, {st, closed} ->
      {st, one} = emit_trace(st, trace_id)
      {st, closed ++ List.wrap(one)}
    end)
  end

  # --- internals ---

  defp confirmed_access_trace(state, meas, meta, at) do
    trace_id = Mapper.new_id(Mapper.start_of(at.at, Map.get(meas, :duration_ms, 0)))

    span =
      Mapper.tool_span(meta, meas, trace_id: trace_id, project_name: state.project, ended: at.at)

    trace =
      Mapper.drop_nil(%{
        id: trace_id,
        project_name: state.project,
        name: "access_gate:confirmed",
        start_time: span.start_time,
        end_time: span.end_time,
        metadata:
          compact(%{
            session_id: Map.get(meta, :session_id),
            parent_session: Map.get(meta, :parent_session),
            access_intent: Map.get(meta, :access_intent),
            tool: Map.get(meta, :tool)
          }),
        tags: ["access_gate"]
      })

    %{trace: trace, spans: [span]}
  end

  # A compaction pass's own self-closing trace holding its one span, built
  # inline and never tracked in state, so it opens no session and touches no
  # turn's trace. It sits in the conversation's thread, as the memory review's
  # trace does, and names the turn it belongs to, when it has one.
  defp compaction_trace(state, [:fermix, :compaction, kind], meas, meta, at) do
    started = Mapper.start_of(at.at, div(Map.get(meas, :duration_us, 0), 1_000))
    trace_id = Mapper.new_id(started)
    opts = [trace_id: trace_id, project_name: state.project, ended: at.at]
    span = compaction_span(kind, meta, meas, opts)

    turn =
      compact(%{
        session_id: Map.get(meta, :session_id),
        parent_session: Map.get(meta, :parent_session)
      })

    trace =
      Mapper.drop_nil(%{
        id: trace_id,
        project_name: state.project,
        name: "compaction:#{kind}",
        thread_id: thread_id(meta),
        start_time: span.start_time,
        end_time: span.end_time,
        metadata: Map.merge(span.metadata, turn),
        tags: ["compaction"]
      })

    %{trace: trace, spans: [span]}
  end

  defp compaction_span(:auto_skipped, meta, meas, opts),
    do: Mapper.conversation_compaction_skipped_span(meta, meas, opts)

  defp compaction_span(committed, meta, meas, opts) when committed in [:auto, :forced],
    do: Mapper.conversation_compaction_span(meta, meas, opts)

  defp add_child_span(state, meta, at, span_fun) do
    place_under(state, Map.get(meta, :session_id), meta, at, span_fun)
  end

  # Attach a span only if its run's session is still open; never create a trace.
  # Used for terminal stream phases so a late event can't resurrect a closed run
  # into a phantom trace. (Distinct from `memory.write`, which is *meant* to open
  # its own post-turn trace.)
  defp attach_if_open(state, meta, at, span_fun) do
    session_id = Map.get(meta, :session_id)

    if session_id && Map.has_key?(state.sessions, session_id) do
      place_under(state, session_id, meta, at, span_fun)
    else
      {state, []}
    end
  end

  # Attach a child span under `session_id`'s wrapper (creating the run lazily).
  defp place_under(state, nil, _meta, _at, _span_fun), do: {state, []}

  # A span for a session whose trace already shipped: adding it is impossible and
  # creating a session would mint an empty second root, so drop and count it. Only
  # ever reached by an emitter that lost the race with its own turn's close.
  defp place_under(state, session_id, _meta, _at, _span_fun)
       when is_map_key(state.closed_sessions, session_id) do
    {%{state | dropped_after_close: state.dropped_after_close + 1}, []}
  end

  defp place_under(state, session_id, meta, at, span_fun) do
    ctx = %{
      parent_session: Map.get(meta, :parent_session),
      kind: nil,
      name: Map.get(meta, :agent),
      input: nil,
      at: at.at,
      mono: at.mono
    }

    {state, ref} = ensure_session(state, session_id, ctx)
    state = maybe_set_thread(state, ref.trace_id, thread_id(meta))

    span =
      span_fun.(
        trace_id: ref.trace_id,
        parent_span_id: ref.span_id,
        project_name: state.project,
        ended: at.at
      )

    {touch(state, ref.trace_id, at.mono, fn acc -> %{acc | spans: [span | acc.spans]} end), []}
  end

  # Backfill a trace's thread_id from a child event that carries channel/chat_id
  # (only if not already set). Lets a background run whose root trace opened
  # without a thread (e.g. the memory reviewer, first seen via a provider/memory
  # event) still group into the conversation thread. Main turns are unaffected:
  # their child events carry no chat_id, so thread_id stays set at close_root.
  defp maybe_set_thread(state, _trace_id, nil), do: state

  defp maybe_set_thread(state, trace_id, thread) do
    update_trace(state, trace_id, fn acc ->
      if acc.thread_id, do: acc, else: %{acc | thread_id: thread}
    end)
  end

  defp ensure_session(state, session_id, ctx) do
    case Map.fetch(state.sessions, session_id) do
      {:ok, ref} -> {maybe_set_input(state, ref, ctx), ref}
      :error -> create_session(state, session_id, ctx)
    end
  end

  defp create_session(state, session_id, ctx) do
    kind = ctx.kind || infer_kind(session_id)
    parent = ctx.parent_session

    {trace_id, parent_span_id, state} = resolve_trace(state, session_id, kind, parent, ctx)

    span_id = Mapper.new_id(ctx.at)

    wrapper =
      %{
        id: span_id,
        trace_id: trace_id,
        parent_span_id: parent_span_id,
        project_name: state.project,
        name: wrapper_name(kind, ctx.name, session_id),
        type: "general",
        start_time: Mapper.iso(ctx.at)
      }
      |> maybe_put_input(ctx)

    ref = %{trace_id: trace_id, span_id: span_id, parent_session: parent, kind: kind}

    state =
      state
      |> put_in([Access.key(:sessions), session_id], ref)
      |> touch(trace_id, ctx.mono, fn acc -> %{acc | spans: [wrapper | acc.spans]} end)

    {state, ref}
  end

  defp resolve_trace(state, session_id, kind, parent, ctx) do
    case parent && Map.get(state.sessions, parent) do
      # Non-root: same trace as parent, nested under the parent's wrapper.
      %{trace_id: trace_id, span_id: span_id} -> {trace_id, span_id, state}
      # Root (no parent, or parent not seen yet): open a new trace.
      _missing -> new_root_trace(state, session_id, kind, ctx)
    end
  end

  defp new_root_trace(state, session_id, kind, ctx) do
    trace_id = Mapper.new_id(ctx.at)

    acc = %{
      trace_id: trace_id,
      root_session: session_id,
      name: wrapper_name(kind, ctx.name, session_id),
      thread_id: Map.get(ctx, :thread_id),
      start_time: ctx.at,
      end_time: nil,
      input: nil,
      output: nil,
      status: nil,
      error_info: nil,
      metadata: Map.get(ctx, :trace_metadata, %{}),
      tags: [Atom.to_string(kind)],
      spans: [],
      last_seen_mono: ctx.mono,
      sweep_floor_mono: sweep_floor(ctx),
      open?: true
    }

    {trace_id, nil, put_in(state, [Access.key(:traces), trace_id], acc)}
  end

  # A turn of Code may wait for its owner for days, and the time limit of a run that goes through
  # Code is its turn's alone. So either is open for as long as the process that ends it lives.
  defp sweep_floor(%{code_owner: pid}) when is_pid(pid) and node(pid) == node(),
    do: {:owner, pid}

  # A scheduled run is bounded by its own wall-clock timeout, not the idle TTL:
  # a long job can sit silent past the idle window yet still be running, so we
  # only force-close once it is past the point where it could still be alive
  # (its max duration + grace). Roots without a max duration (main turns,
  # subagents, realtime) get `nil` and fall back to the idle TTL.
  defp sweep_floor(ctx) do
    case Map.get(ctx, :max_duration_ms) do
      ms when is_integer(ms) and ms > 0 -> ctx.mono + (ms + @sweep_grace_ms) * 1000
      _absent -> nil
    end
  end

  defp finish_wrapper(state, nil, _at, _fields), do: {state, []}

  defp finish_wrapper(state, session_id, at, fields) do
    case Map.fetch(state.sessions, session_id) do
      :error ->
        {state, []}

      {:ok, ref} ->
        state =
          touch(state, ref.trace_id, at.mono, fn acc ->
            %{acc | spans: close_wrapper_span(acc.spans, ref.span_id, at.at, fields)}
          end)

        {state, []}
    end
  end

  defp close_root(state, meta, at, fields) do
    case Map.get(meta, :session_id) do
      nil ->
        {state, []}

      session_id ->
        ctx = %{
          parent_session: nil,
          kind: nil,
          name: Map.get(meta, :agent),
          input: nil,
          at: at.at,
          mono: at.mono
        }

        {state, ref} = ensure_session(state, session_id, ctx)
        close_run(state, session_id, ref, at, fields)
    end
  end

  # Only the run that roots a trace ships it. A run nested in another's trace
  # (a voice call's hand-off turn, under the call) ends its own wrapper span:
  # shipping the trace there ended the call at its first hand-off, and the
  # hang-up's ledger then minted a second root of the same name. An open
  # session's trace is always open (`emit_trace/2` drops both together).
  defp close_run(state, session_id, ref, at, fields) do
    case Map.fetch!(state.traces, ref.trace_id) do
      %{root_session: ^session_id} -> ship_root(state, ref, at, fields)
      _nested -> {end_nested_run(state, ref, at, fields), []}
    end
  end

  defp ship_root(state, ref, at, fields) do
    state =
      update_trace(state, ref.trace_id, fn acc ->
        acc
        |> Map.put(:end_time, at.at)
        |> Map.put(:input, fields[:input] || acc.input)
        |> Map.put(:output, fields[:output] || acc.output)
        |> Map.put(:status, fields[:status] || acc.status)
        |> Map.put(:error_info, fields[:error_info] || acc.error_info)
        # main turns learn their thread (channel:chat_id) only at close; a
        # thread_id set at creation (scheduled jobs → job_id) wins.
        |> Map.put(:thread_id, acc.thread_id || fields[:thread_id])
        |> Map.update!(:metadata, &Map.merge(&1, Map.get(fields, :metadata, %{})))
        |> Map.update!(:spans, &close_wrapper_span(&1, ref.span_id, at.at, %{}))
      end)

    {state, one} = emit_trace(state, ref.trace_id)
    {state, List.wrap(one)}
  end

  # What a root's close puts on its trace, a nested run's close puts on its own
  # wrapper span: input, output, failure and metadata. The trace's end, status
  # and thread stay its root's.
  defp end_nested_run(state, ref, at, fields) do
    touch(state, ref.trace_id, at.mono, fn acc ->
      %{acc | spans: Enum.map(acc.spans, &end_run_span(&1, ref.span_id, at.at, fields))}
    end)
  end

  defp end_run_span(%{id: span_id} = span, span_id, ended, fields) do
    span
    |> Map.put_new(:end_time, Mapper.iso(ended))
    |> put_present(:input, io(fields[:input]))
    |> put_present(:output, io(fields[:output]))
    |> put_present(:error_info, fields[:error_info])
    |> merge_span_metadata(Map.get(fields, :metadata, %{}))
  end

  defp end_run_span(span, _span_id, _ended, _fields), do: span

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp merge_span_metadata(span, extra) when extra == %{}, do: span

  defp merge_span_metadata(span, extra),
    do: Map.update(span, :metadata, extra, &Map.merge(&1, extra))

  defp emit_trace(state, trace_id) do
    case Map.fetch(state.traces, trace_id) do
      :error ->
        {state, nil}

      {:ok, acc} ->
        end_time = acc.end_time || acc.start_time

        spans =
          acc.spans
          |> Enum.reverse()
          |> Enum.map(&(&1 |> backfill_end(end_time) |> Mapper.drop_nil()))

        trace =
          Mapper.drop_nil(%{
            id: trace_id,
            project_name: state.project,
            name: acc.name,
            thread_id: acc.thread_id,
            start_time: Mapper.iso(acc.start_time),
            end_time: Mapper.iso(end_time),
            input: io(acc.input),
            output: io(acc.output),
            metadata: compact(put_status(acc.metadata, acc.status)),
            error_info: acc.error_info,
            tags: acc.tags
          })

        {closing, sessions} =
          Map.split_with(state.sessions, fn {_sid, ref} -> ref.trace_id == trace_id end)

        # Tombstone the sessions whose trace just shipped, so a late span is
        # dropped rather than resurrected into a fresh (empty) root. Stamped with
        # the trace's last activity, which is what the sweep prunes against.
        closed_at = acc.last_seen_mono

        closed_sessions =
          Enum.reduce(closing, state.closed_sessions, fn {sid, _ref}, tombstones ->
            Map.put(tombstones, sid, closed_at)
          end)

        state = %{
          state
          | traces: Map.delete(state.traces, trace_id),
            sessions: sessions,
            closed_sessions: closed_sessions
        }

        {state, %{trace: trace, spans: spans}}
    end
  end

  defp close_wrapper_span(spans, span_id, ended, fields) do
    Enum.map(spans, fn
      %{id: ^span_id} = span ->
        span
        |> Map.put_new(:end_time, Mapper.iso(ended))
        |> merge_wrapper_metadata(fields)

      span ->
        span
    end)
  end

  defp merge_wrapper_metadata(span, fields) do
    extra = compact(%{iterations: fields[:iterations], success: fields[:success]})
    if extra == %{}, do: span, else: Map.update(span, :metadata, extra, &Map.merge(&1, extra))
  end

  defp backfill_end(span, end_time) do
    Map.put_new(span, :end_time, Mapper.iso(end_time))
  end

  defp maybe_set_input(state, ref, %{input: input}) when is_binary(input) do
    update_trace(state, ref.trace_id, &set_span_input(&1, ref.span_id, input))
  end

  defp maybe_set_input(state, _ref, _ctx), do: state

  defp set_span_input(acc, span_id, input) do
    Map.update!(acc, :spans, fn spans ->
      Enum.map(spans, &put_span_input(&1, span_id, input))
    end)
  end

  defp put_span_input(%{id: id} = span, id, input), do: Map.put_new(span, :input, io(input))
  defp put_span_input(span, _span_id, _input), do: span

  defp maybe_put_input(span, %{input: input}) when is_binary(input),
    do: Map.put(span, :input, io(input))

  defp maybe_put_input(span, _ctx), do: span

  defp touch(state, trace_id, mono, fun) do
    update_trace(state, trace_id, fn acc -> %{fun.(acc) | last_seen_mono: mono} end)
  end

  defp update_trace(state, trace_id, fun) do
    case Map.fetch(state.traces, trace_id) do
      {:ok, acc} -> put_in(state, [Access.key(:traces), trace_id], fun.(acc))
      :error -> state
    end
  end

  defp io(nil), do: nil
  defp io(value) when is_binary(value), do: %{text: value}
  defp io(value), do: %{value: value}

  defp code_turn?(meta), do: match?(%{session_id: "harness_code_" <> _}, meta)

  defp infer_kind("main-" <> _), do: :main
  defp infer_kind("cron_" <> _), do: :scheduled
  defp infer_kind("harness_code_" <> _), do: :code
  defp infer_kind("harness_" <> _), do: :harness
  defp infer_kind("session:" <> _), do: :realtime
  defp infer_kind("skill_curation:" <> _), do: :skill_curation
  # The trip placer's run, minted in `Trips.Telemetry.place_session_id/0`: its
  # own root, whichever of its bookends arrives first.
  defp infer_kind("trip_place:" <> _), do: :trip_place
  defp infer_kind("soul_curation:" <> _), do: :soul_curation
  defp infer_kind("memory_review:" <> _), do: :memory_review
  # An open-loop check-in, minted in `OpenLoops.Telemetry.correlation/2`.
  defp infer_kind("open_loop_" <> _), do: :open_loop_checkin
  # A job's heal run, minted in `Jobs.HealDiagnosis.session_id/2`; keep the two
  # in lockstep, or a closer whose opener was missed reads as a `:subagent`
  # phantom root.
  defp infer_kind("heal_" <> _), do: :job_heal_run
  defp infer_kind("meeting_" <> _), do: :meeting
  # A phone call, minted in `PhoneCalls.Telemetry.session_id/1`; keep the two
  # in lockstep, or a closer whose opener was missed reads as a `:subagent`
  # phantom root.
  defp infer_kind("phone_call_" <> _), do: :phone_call
  # A Live voice call and the backend turns it delegates to. Both prefixes are
  # minted outside this app (LocalVoiceSocket / LiveSessionServer); keep them in
  # lockstep with those, or a call_stop arriving without its opener reads as a
  # `:subagent` phantom root.
  defp infer_kind("voice_live:" <> _), do: :voice_live
  defp infer_kind("voice_delegation_" <> _), do: :voice_delegation
  # A call's gist, minted in `Realtime.GistTelemetry.session_id/1` after the
  # call's run closed: its own root, whichever of its bookends arrives first.
  defp infer_kind("voice_gist:" <> _), do: :voice_gist
  # A cue filter call, minted in `Cues.Filter.Telemetry.session_id/2`: its own
  # root, whichever of its bookends (or its provider call) arrives first.
  defp infer_kind("cue_filter_" <> _), do: :cue_filter
  # The computer-history summarizer (§22.4) is a headless single-call run with
  # no bookend events: its provider span creates the session, so the kind must
  # come from the id prefix or the root would read as a :subagent of nothing.
  defp infer_kind("computer_history_summarize:" <> _), do: :computer_history_summary
  # The daily thread roll-up (§24.3) is a second headless call inside the same
  # cycle, parented to it: its own kind, so a rewrite of current work is never
  # read as one more window summary.
  defp infer_kind("computer_history_rollup:" <> _), do: :computer_history_rollup
  # A Code dictation (`Coding.Home.Dictation`, "dictation_<id>") is a headless
  # single provider call with no bookends, like the summarizer above: keep the
  # prefix in lockstep with that module, or it reads as a `:subagent` phantom
  # root.
  defp infer_kind("dictation_" <> _), do: :code_dictation
  # Live dictation into a message box (`FermixChannels.Companion.Dictation`,
  # "live_dictation_<id>") is one provider call for the whole stream, the same
  # way: keep the prefix in lockstep with that module.
  defp infer_kind("live_dictation_" <> _), do: :live_dictation
  # A computer-use session. The prefix is minted in `ComputerUse.Session`; without
  # this clause a completion whose opener was missed reads as a `:subagent`
  # phantom root, which is what the voice-call clauses above exist to prevent.
  defp infer_kind("cua_" <> _), do: :computer_use
  # An invocation's run on the computer. The prefix is minted in
  # `Computers.Telemetry.session_id/1`; keep the two in lockstep, or a bookend
  # whose opener was missed reads as a `:subagent` phantom root.
  defp infer_kind("inv_" <> _), do: :computer_invocation
  defp infer_kind("doctor:" <> _), do: :doctor
  defp infer_kind("job:" <> _), do: :management_job
  # A job a computer linked to its server started itself, whose id names it
  # (`Management.Jobs`, `Placement.computer_id/1`): a management job too.
  defp infer_kind("computer.job:" <> _), do: :management_job
  defp infer_kind(_other), do: :subagent

  defp kind_from_role(role) when role in [:skill, "skill"], do: :skill
  defp kind_from_role(_role), do: :subagent

  defp wrapper_name(:main, _name, _session), do: "agent:main"
  defp wrapper_name(:scheduled, name, session), do: "scheduled:#{name || session}"
  defp wrapper_name(:code, name, session), do: "code:#{name || session}"
  defp wrapper_name(:harness, name, session), do: "harness:#{name || session}"
  # The run's agent name ("open_loop:<id>") already reads as a label, and its
  # session id ("open_loop_<id>_<touch>") is its own fallback — the generic
  # "<kind>:<name>" shape would only say "open_loop" twice.
  defp wrapper_name(:open_loop_checkin, name, session), do: name || session
  # "job_heal:<job_id>" already says what it is and for which job.
  defp wrapper_name(:job_heal_run, name, session), do: name || session
  # Same shape: the run's agent name is already "meeting:<id>", and its session
  # id ("meeting_<id>_<ts>") is its own fallback — the generic "<kind>:<name>"
  # would only say "meeting" twice.
  defp wrapper_name(:meeting, name, session), do: name || session
  # "phone_call:<id>" already says what it is and which call.
  defp wrapper_name(:phone_call, name, session), do: name || session
  # Both voice ids already carry their kind ("voice_live:1",
  # "voice_delegation_7"), and a delegation's `agent` is the turn's own name
  # ("main"), which says nothing about which delegation it was — so the session
  # id is the name in both cases.
  defp wrapper_name(:voice_live, _name, session), do: session
  defp wrapper_name(:voice_delegation, _name, session), do: session
  # "voice_gist:<call_uuid>" already says what it is and which call.
  defp wrapper_name(:voice_gist, _name, session), do: session
  # "trip_place:<hex>" already says what it is; the run has no agent name.
  defp wrapper_name(:trip_place, _name, session), do: session
  # "cue_filter_<watcher>_<ts>_<hex>" already says what it is and for which
  # watcher; the agent name ("cue_filter") would only repeat the kind.
  defp wrapper_name(:cue_filter, _name, session), do: session
  # Same shape again: the agent name is "computer_history_summarizer" and the
  # session id starts "computer_history_summarize:" — prefixing the kind would
  # say "computer history" twice.
  defp wrapper_name(:computer_history_summary, name, session), do: name || session
  # Same shape: the agent name is "computer_history_rollup" and so is the session
  # prefix — the generic "<kind>:<name>" would say it twice.
  defp wrapper_name(:computer_history_rollup, name, session), do: name || session
  # The agent names ("code_dictation", "live_dictation") are the kinds; the
  # session ids are opaque.
  defp wrapper_name(:code_dictation, name, session), do: name || session
  defp wrapper_name(:live_dictation, name, session), do: name || session
  # A computer-use session's `agent` is the TURN's name ("main"), which says
  # nothing about which session it was — so the id identifies it, as for a voice
  # delegation. One conversation can run several sessions in a day.
  defp wrapper_name(:computer_use, _name, session), do: "computer_use:#{session}"
  # The id identifies an invocation; the capability is in its metadata, and a
  # replayed row's `agent` (the capability, by the trace handler) is no name.
  defp wrapper_name(:computer_invocation, _name, session),
    do: "computer_invocation:#{session}"

  defp wrapper_name(kind, nil, session), do: "#{kind}:#{session}"
  defp wrapper_name(kind, name, _session), do: "#{kind}:#{name}"

  # A point span marking a harness run's liveness/progress. Built inline (like
  # the plugin-dist trace) rather than in the Mapper because it is harness-local
  # accounting: the run's phase plus its event/framing counters.
  defp harness_progress_span(metadata, measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    started = Mapper.start_of(ended, 0)

    %{
      id: Mapper.new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: "harness:progress",
      type: "general",
      start_time: Mapper.iso(started),
      end_time: Mapper.iso(ended),
      metadata:
        compact(%{
          phase: stringify(Map.get(metadata, :phase)),
          events: Map.get(measurements, :events),
          framing_errors: Map.get(measurements, :framing_errors)
        })
    }
    |> Mapper.drop_nil()
  end

  # A self-closing trace for one outbound-MCP lifecycle phase that had no turn to
  # nest under. Built inline (like the plugin-dist trace) because it is a point
  # event that ships immediately and is never tracked in state.
  defp mcp_client_trace(state, measurements, metadata, at) do
    duration_ms = Map.get(measurements, :duration_ms, 0)
    started = Mapper.start_of(at.at, duration_ms)

    Mapper.drop_nil(%{
      id: Mapper.new_id(started),
      project_name: state.project,
      name: "mcp_client:#{stringify(Map.get(metadata, :phase))}",
      start_time: Mapper.iso(started),
      end_time: Mapper.iso(at.at),
      metadata:
        compact(%{
          source_id: Map.get(metadata, :source_id),
          plugin: Map.get(metadata, :plugin),
          phase: stringify(Map.get(metadata, :phase)),
          result: stringify(Map.get(metadata, :result)),
          error_class: stringify(Map.get(metadata, :error_class)),
          attempt: Map.get(metadata, :attempt),
          duration_ms: duration_ms
        }),
      tags: ["mcp_client"]
    })
  end

  # A self-closing trace for one reminder lifecycle phase. Built inline (like the
  # plugin-dist trace) because it is a point event that ships immediately. The
  # metadata is exactly the emitter's fixed allowlist — `content` only exists at
  # all when the operator turned the shared content gate on.
  defp reminder_trace(state, measurements, metadata, at) do
    duration_ms = Map.get(measurements, :duration_ms, 0)
    started = Mapper.start_of(at.at, duration_ms)

    Mapper.drop_nil(%{
      id: Mapper.new_id(started),
      project_name: state.project,
      name: "reminder:#{stringify(Map.get(metadata, :phase))}",
      start_time: Mapper.iso(started),
      end_time: Mapper.iso(at.at),
      metadata: compact(reminder_metadata(metadata, duration_ms)),
      tags: ["reminder"]
    })
  end

  # Whether a cue lifecycle phase nests (see the [:fermix, :cue, :lifecycle]
  # clause): only under a session that is open (a shipped one has left
  # `sessions`), or as the claim that opens a run's session before the runner
  # does: a cue run's `claimed`, or a follow-up's `follow_up_started`.
  defp cue_nests?(state, meta) do
    session_id = Map.get(meta, :session_id)

    cond do
      not is_binary(session_id) -> false
      is_map_key(state.sessions, session_id) -> true
      true -> stringify(Map.get(meta, :phase)) in ["claimed", "follow_up_started"]
    end
  end

  # A point span for one cue phase inside its run. The session places it, so it
  # is not repeated in the span's metadata.
  defp cue_span(metadata, measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    started = Mapper.start_of(ended, Map.get(measurements, :duration_ms, 0))

    Mapper.drop_nil(%{
      id: Mapper.new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: "cue:#{stringify(Map.get(metadata, :phase))}",
      type: "general",
      start_time: Mapper.iso(started),
      end_time: Mapper.iso(ended),
      metadata: cue_metadata(Map.drop(metadata, [:session_id, :parent_session]), measurements)
    })
  end

  # A self-closing trace for one cue phase with no open run to nest under,
  # built like `reminder_trace/4`. A phase that names a run's session keeps it
  # in the metadata, which is how it is found beside that run's trace.
  defp cue_trace(state, measurements, metadata, at) do
    started = Mapper.start_of(at.at, Map.get(measurements, :duration_ms, 0))

    Mapper.drop_nil(%{
      id: Mapper.new_id(started),
      project_name: state.project,
      name: "cue:#{stringify(Map.get(metadata, :phase))}",
      start_time: Mapper.iso(started),
      end_time: Mapper.iso(at.at),
      metadata: cue_metadata(metadata, measurements),
      tags: ["cue"]
    })
  end

  defp cue_metadata(metadata, measurements) do
    labels = Map.new(Map.take(metadata, @cue_label_keys), fn {k, v} -> {k, stringify(v)} end)

    metadata
    |> Map.take(@cue_value_keys)
    |> Map.merge(labels)
    |> Map.merge(Map.take(measurements, @cue_measurement_keys))
    |> compact()
  end

  # A cue run's claim phase is traced by the scheduler before the runner
  # exists, so it can open the run's session first. The job's opener then gives
  # that root what creating it would have: its name, metadata, thread and sweep
  # floor. When the opener created the session itself this changes nothing.
  defp adopt_opener(state, session_id, ref, ctx) do
    name = wrapper_name(ref.kind, ctx.name, session_id)
    update_trace(state, ref.trace_id, &adopt_root(&1, session_id, ref.span_id, ctx, name))
  end

  defp adopt_root(%{root_session: session_id} = acc, session_id, span_id, ctx, name) do
    spans =
      Enum.map(acc.spans, fn
        %{id: ^span_id} = span -> %{span | name: name}
        span -> span
      end)

    %{
      acc
      | name: name,
        metadata: Map.merge(acc.metadata, ctx.trace_metadata),
        thread_id: acc.thread_id || ctx.thread_id,
        sweep_floor_mono: acc.sweep_floor_mono || sweep_floor(ctx),
        spans: spans
    }
  end

  defp adopt_root(acc, _session_id, _span_id, _ctx, _name), do: acc

  # The check-in bookends' allowlist, shared by the opener and the closers so a
  # run whose opener never arrived still carries its ids. The opener's snapshot
  # (`rung`, `horizon_class`, `active_hours`) survives the closer's merge;
  # `outcome` exists only on `complete`, and `compact` drops it everywhere else.
  defp open_loop_checkin_metadata(metadata) do
    compact(%{
      component: Map.get(metadata, :component),
      open_loop_id: Map.get(metadata, :open_loop_id),
      touch: Map.get(metadata, :touch),
      rung: Map.get(metadata, :rung),
      horizon_class: Map.get(metadata, :horizon_class),
      active_hours: Map.get(metadata, :active_hours),
      outcome: Map.get(metadata, :outcome)
    })
  end

  # A self-closing trace for one open-loop point event (`skipped`/`settled`/
  # `fault`/`reaction`). None times any work, so the trace is an instant and
  # carries no duration: a fabricated zero would read as a measurement. The
  # metadata is exactly the four emitters' fixed keys (a reaction's delay is
  # merged in from its measurements).
  defp job_heal_trace(state, metadata, at) do
    Mapper.drop_nil(%{
      id: Mapper.new_id(at.at),
      project_name: state.project,
      name: "job_heal:#{stringify(Map.get(metadata, :phase))}",
      start_time: Mapper.iso(at.at),
      end_time: Mapper.iso(at.at),
      metadata:
        compact(%{
          heal_id: Map.get(metadata, :heal_id),
          job_id: Map.get(metadata, :job_id),
          run_id: Map.get(metadata, :run_id),
          subject_kind: Map.get(metadata, :subject_kind),
          subject_id: Map.get(metadata, :subject_id),
          failure_kind: Map.get(metadata, :failure_kind),
          outcome: Map.get(metadata, :outcome),
          attempts: Map.get(metadata, :attempts),
          dead_letter: Map.get(metadata, :dead_letter),
          platform: Map.get(metadata, :platform),
          error: Map.get(metadata, :error),
          # A diagnosed heal (M106 §5.5): which conclusion, what code carried
          # out, what the heal run asked, why a check refused it, and whether
          # the run read outside content.
          conclusion: Map.get(metadata, :conclusion),
          decision: Map.get(metadata, :decision),
          requested: Map.get(metadata, :requested),
          refusal: Map.get(metadata, :refusal),
          read_outside: Map.get(metadata, :read_outside),
          rerun_outcome: Map.get(metadata, :rerun_outcome),
          # The owner's answer to a proposal (M106 §5.7, D5), and whether the
          # change was applied.
          answer: Map.get(metadata, :answer),
          applied: Map.get(metadata, :applied)
        }),
      tags: ["job_heal"]
    })
  end

  # The heal run bookends' allowlist, shared by the opener and the closers so
  # a run whose opener never arrived still carries its ids. The failed run's
  # session is correlation, never a parent.
  defp heal_run_metadata(metadata) do
    compact(%{
      heal_id: Map.get(metadata, :heal_id),
      job_id: Map.get(metadata, :job_id),
      run_id: Map.get(metadata, :run_id),
      parent_session: Map.get(metadata, :parent_session),
      failure_kind: Map.get(metadata, :failure_kind),
      decision: Map.get(metadata, :decision)
    })
  end

  defp open_loop_point_trace(state, name, metadata, at) do
    Mapper.drop_nil(%{
      id: Mapper.new_id(at.at),
      project_name: state.project,
      name: name,
      start_time: Mapper.iso(at.at),
      end_time: Mapper.iso(at.at),
      metadata:
        compact(%{
          component: Map.get(metadata, :component),
          open_loop_id: Map.get(metadata, :open_loop_id),
          reason: Map.get(metadata, :reason),
          from: Map.get(metadata, :from),
          to: Map.get(metadata, :to),
          answer: Map.get(metadata, :answer),
          by: Map.get(metadata, :by),
          session_id: Map.get(metadata, :session_id),
          stage: Map.get(metadata, :stage),
          error_class: Map.get(metadata, :error_class),
          rung: Map.get(metadata, :rung),
          outcome: Map.get(metadata, :outcome),
          reply_after_ms: Map.get(metadata, :reply_after_ms)
        }),
      tags: ["open_loop"]
    })
  end

  # The meeting bookends' correlation allowlist, shared by the opener and the
  # closer so a run whose opener never arrived still carries the ids. `title` is
  # content-gated at the emitter and simply absent when capture is off; the URL
  # rides as the trace input under that same gate.
  defp meeting_metadata(metadata) do
    compact(%{
      meeting_id: Map.get(metadata, :meeting_id),
      platform: stringify(Map.get(metadata, :platform)),
      origin: stringify(Map.get(metadata, :origin)),
      parent_session: Map.get(metadata, :parent_session),
      title: Map.get(metadata, :title)
    })
  end

  # The closer's measurements: what the run actually captured. Absent on
  # `run_error` (no counters to report), where `compact` drops them.
  defp meeting_counters(measurements) do
    %{
      duration_ms: Map.get(measurements, :duration_ms),
      segments: Map.get(measurements, :segments),
      words: Map.get(measurements, :words),
      participants_peak: Map.get(measurements, :participants_peak)
    }
  end

  # The computer-use bookends' correlation allowlist, shared by the opener and
  # the closers so a run whose opener never arrived still carries its labels.
  # `parent_session` is the turn that opened the session — correlation only, and
  # the reverse of the `cu_session` key the turn's own tool spans carry.
  defp computer_use_metadata(metadata) do
    compact(%{
      mode: stringify(Map.get(metadata, :mode)),
      origin: stringify(Map.get(metadata, :origin)),
      parent_session: Map.get(metadata, :parent_session)
    })
  end

  defp computer_use_error_info(:session_error, reason),
    do: error_info("ComputerUseError", reason)

  defp computer_use_error_info(_verb, _reason), do: nil

  defp meeting_error_info(:run_error, metadata),
    do: error_info("MeetingError", stringify(Map.get(metadata, :error)))

  defp meeting_error_info(_run, _metadata), do: nil

  # The phone-call bookends' correlation allowlist, shared by the opener and the
  # closer so a call whose opener never arrived still carries its ids.
  defp phone_call_metadata(metadata) do
    compact(%{
      call_id: Map.get(metadata, :call_id),
      origin_kind: stringify(Map.get(metadata, :origin_kind)),
      model: stringify(Map.get(metadata, :model)),
      carrier_profile: stringify(Map.get(metadata, :carrier_profile)),
      authorization: stringify(Map.get(metadata, :authorization)),
      parent_session: Map.get(metadata, :parent_session)
    })
  end

  # What the closer adds: the call's terminal words and its counters, usage
  # labelled by its own state.
  defp phone_call_end(metadata, measurements) do
    %{
      outcome: stringify(Map.get(metadata, :outcome)),
      usage_state: stringify(Map.get(metadata, :usage_state)),
      failure_reason: Map.get(metadata, :failure_reason),
      duration_ms: Map.get(measurements, :duration_ms),
      voice_seconds: Map.get(measurements, :voice_seconds),
      core_turns: Map.get(measurements, :core_turns)
    }
  end

  defp phone_call_error_info(:run_error, metadata),
    do: error_info("PhoneCallError", stringify(Map.get(metadata, :error)))

  defp phone_call_error_info(_run, _metadata), do: nil

  defp voice_gist_metadata(metadata) do
    compact(%{
      call_uuid: Map.get(metadata, :call_uuid),
      tasks: Map.get(metadata, :tasks),
      speech_bytes: Map.get(metadata, :speech_bytes),
      input_bytes: Map.get(metadata, :input_bytes),
      tainted: Map.get(metadata, :tainted)
    })
  end

  defp voice_gist_error_info(:run_error, metadata),
    do: error_info("VoiceGistError", stringify(Map.get(metadata, :error)))

  defp voice_gist_error_info(_run, _metadata), do: nil

  defp trip_place_error_info(:run_error, metadata),
    do: error_info("TripPlaceError", stringify(Map.get(metadata, :error_code)))

  defp trip_place_error_info(_run, _metadata), do: nil

  defp cue_filter_metadata(metadata) do
    compact(%{
      filter_call_id: Map.get(metadata, :filter_call_id),
      watcher_id: Map.get(metadata, :watcher_id),
      delivery_id: Map.get(metadata, :delivery_id),
      cue_id: Map.get(metadata, :cue_id),
      source_ref: Map.get(metadata, :source_ref),
      attempt: Map.get(metadata, :attempt),
      provider: Map.get(metadata, :provider),
      model: Map.get(metadata, :model)
    })
  end

  defp cue_filter_error_info(:run_error, metadata),
    do: error_info("CueFilterError", stringify(Map.get(metadata, :error_kind)))

  defp cue_filter_error_info(_run, _metadata), do: nil

  defp reminder_metadata(metadata, duration_ms) do
    %{
      component: Map.get(metadata, :component),
      phase: stringify(Map.get(metadata, :phase)),
      event_id: Map.get(metadata, :event_id),
      reminder_id: Map.get(metadata, :reminder_id),
      occurrence_key: Map.get(metadata, :occurrence_key),
      rule_id: Map.get(metadata, :rule_id),
      platform: Map.get(metadata, :platform),
      attempt: Map.get(metadata, :attempt),
      result: stringify(Map.get(metadata, :result)),
      error_class: stringify(Map.get(metadata, :error_class)),
      content: Map.get(metadata, :content),
      duration_ms: duration_ms
    }
  end

  defp compact(map) do
    Map.reject(map, fn {_k, v} -> is_nil(v) end)
  end

  # Opik's structured failure surface: a trace carrying `error_info` is
  # filterable as failed. Never fabricated — a run that named no reason gets
  # none, and `Mapper.drop_nil` leaves the field off entirely.
  defp error_info(_type, nil), do: nil
  defp error_info(type, message), do: %{exception_type: type, message: message}

  # Surface the run status the accumulator already tracks (it was dropped at
  # emit until now). "ok" is the absence of a status: exporting it would rewrite
  # every successful trace's payload to say what the missing error_info says.
  defp put_status(metadata, status) when status in [nil, "ok"], do: metadata
  defp put_status(metadata, status), do: Map.put(metadata, :status, status)

  # Group a channel conversation into one Opik thread. Fermix's conversation
  # boundary is {channel, chat_id, sender}; channel:chat_id is the stable,
  # human-meaningful grain (all messages in a Telegram chat → one thread).
  defp thread_id(meta) do
    case Map.get(meta, :chat_id) do
      nil -> nil
      chat_id -> "#{stringify(Map.get(meta, :channel))}:#{chat_id}"
    end
  end

  defp stringify(nil), do: nil
  defp stringify(value) when is_binary(value), do: value
  defp stringify(value) when is_atom(value), do: Atom.to_string(value)
  defp stringify(value), do: inspect(value)
end
