defmodule FermixOpik.Mapper do
  @moduledoc """
  Pure builders that turn Fermix telemetry metadata into Opik trace/span maps.

  Field names match Opik's REST write schema exactly (see the project README):
  span `type` ∈ general|tool|llm, `usage` keys are OpenAI-style integers, and
  `provider` + `model` + `usage` are what Opik uses to auto-compute USD cost —
  so cost is never computed here.
  """

  alias FermixOpik.UUID7

  @doc "ISO-8601 UTC timestamp with millisecond precision (Opik's expected shape)."
  @spec iso(DateTime.t()) :: String.t()
  def iso(%DateTime{} = dt), do: dt |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

  @doc "`end_time` minus `duration_ms`, the start of a point-measured call."
  @spec start_of(DateTime.t(), non_neg_integer()) :: DateTime.t()
  def start_of(%DateTime{} = ended, duration_ms) when is_integer(duration_ms) do
    DateTime.add(ended, -duration_ms, :millisecond)
  end

  @doc "A new id stamped at `dt` so the UUIDv7 timestamp matches `start_time`."
  @spec new_id(DateTime.t()) :: String.t()
  def new_id(%DateTime{} = dt), do: UUID7.generate(DateTime.to_unix(dt, :millisecond))

  @doc """
  Build an `llm` span from a `[:fermix, :provider, :call]` event.
  """
  @spec llm_span(map(), map(), keyword()) :: map()
  def llm_span(metadata, measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    duration_ms = Map.get(measurements, :duration_ms, 0)
    started = start_of(ended, duration_ms)

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: provider_span_name(metadata),
      type: "llm",
      start_time: iso(started),
      end_time: iso(ended),
      model: Map.get(metadata, :model),
      provider: provider_string(Map.get(metadata, :provider)),
      usage: usage(Map.get(metadata, :tokens)),
      metadata:
        drop_nil(%{
          status: stringify(Map.get(metadata, :status)),
          reasoning_effort: Map.get(metadata, :reasoning_effort),
          speed: Map.get(metadata, :speed),
          adapter: Map.get(metadata, :adapter)
        })
    }
    |> put_io(Map.get(metadata, :input), Map.get(metadata, :output))
    |> put_error(metadata)
    |> drop_nil()
  end

  @doc """
  Build a provider-failover transition span from a
  `[:fermix, :provider, :failover]` event (one per transition; see
  docs/design/MULTI_PROVIDER_FAILOVER.md §9 in the fermix repo).
  """
  @spec failover_span(map(), map(), keyword()) :: map()
  def failover_span(metadata, _measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    started = start_of(ended, 0)

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name:
        "failover:#{Map.get(metadata, :from_provider, "unknown")}->" <>
          "#{Map.get(metadata, :to_provider, "unknown")}",
      type: "general",
      start_time: iso(started),
      end_time: iso(ended),
      metadata:
        drop_nil(%{
          from_provider: stringify(Map.get(metadata, :from_provider)),
          from_model: Map.get(metadata, :from_model),
          to_provider: stringify(Map.get(metadata, :to_provider)),
          to_model: Map.get(metadata, :to_model),
          reason_kind: stringify(Map.get(metadata, :reason_kind)),
          surface: stringify(Map.get(metadata, :surface))
        })
    }
    |> drop_nil()
  end

  @doc """
  Build a draft-stream lifecycle span from a `[:fermix, :channel, :stream]`
  event (phases `:open`/`:block`/`:rotate`/`:seal`/`:discard`; see
  docs/design/CHANNEL_STREAMING.md §8 in the fermix repo).
  """
  @spec stream_span(map(), map(), keyword()) :: map()
  def stream_span(metadata, measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    started = start_of(ended, 0)

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: "stream:#{Map.get(metadata, :phase, "event")}",
      type: "tool",
      start_time: iso(started),
      end_time: iso(ended),
      metadata:
        drop_nil(%{
          channel: Map.get(metadata, :channel),
          status: stringify(Map.get(metadata, :status)),
          ttfd_ms: Map.get(measurements, :ttfd_ms),
          block_index: Map.get(measurements, :block_index),
          # The write phases' own pair (`Gateway.DraftStream`): unlisted, a
          # :rotate span exported as channel+status alone, so every rotation in a
          # turn was indistinguishable from the next. Microseconds keep the
          # emitter's unit in the key name, as `Aggregation` does.
          edit_index: Map.get(measurements, :edit_index),
          duration_us: Map.get(measurements, :duration_us),
          total_edits: Map.get(measurements, :total_edits),
          dropped_snapshots: Map.get(measurements, :dropped_snapshots)
        })
    }
    |> drop_nil()
  end

  @doc """
  Build a `tool` span from a `[:fermix, :tool, :exec]` event.
  """
  @spec tool_span(map(), map(), keyword()) :: map()
  def tool_span(metadata, measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    duration_ms = Map.get(measurements, :duration_ms, 0)
    started = start_of(ended, duration_ms)

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: to_string(Map.get(metadata, :tool, "tool")),
      type: "tool",
      start_time: iso(started),
      end_time: iso(ended),
      metadata:
        drop_nil(
          # `:policy_enforcement` is three fixed strings with no user content, so
          # it rides outside the capture_content gate: a blocked-before-execution
          # claim must stay provable in a content-free export.
          Map.take(metadata, [
            :plugin,
            :action,
            :kind,
            :profile,
            :url,
            :target_ref,
            :selector,
            :policy_enforcement,
            # How `Capabilities.AccessGate` settled an access-sensitive call (a
            # closed enum) and the parked intent that pairs a held call with its
            # confirmed run (an opaque id). No content, so both ride outside the
            # capture_content gate like the marker above.
            :access_gate,
            :access_intent,
            # A cue run's mandate call (M60 §14): whether a validator decided
            # (`program | none`), its `cue_mandate_calls` row, and Fermix's own
            # sentence for a refusal (a validator's words stay in the row, and no
            # argument the model sent, value the mandate pins, operator path or
            # database error is in it). No outside text, so all three ride
            # outside the capture_content gate like the label above.
            :validator,
            :mandate_call_id,
            :mandate_reason,
            # Allowed sandbox variables the shell tool could not pass: names
            # only, operator configuration rather than user content, so what a
            # command ran without stays visible in a content-free export.
            :env_unresolved,
            # `MCP.Capability.invoke/3` stamps the outbound server on every MCP
            # tool exec; without it here the server identity was dropped from
            # every Opik tool span (this map is the only allowlist there is).
            :mcp_server,
            # The signed remote-MCP subset (M27 §11.1): source-qualified server
            # identity, the operator-selected scope KIND (never the workspace
            # id), the signed policy flags, and the network attempt number. The
            # MCP session id and the resource id are never emitted at all.
            :mcp_source,
            :workspace_scope,
            :read_only,
            :replay_safe,
            :attempt,
            # The search family's bounded metadata (MILESTONE_31 §16). Counts and
            # provider name only — never a query, a place record, or a
            # coordinate. `:location_mode` is the sole record of WHICH anchor a
            # place search used (query_only / named / explicit_coordinates), so
            # dropping it erases the privacy evidence itself. The browser tool
            # stamps `:backend` too: which implementation served the call
            # (`cdp` or `fermix_app`), decided when its task started.
            :backend,
            :result_count,
            :has_media_count,
            :location_mode,
            # The computer-use pair (M42 slice 1 §3). The session lifecycle is
            # its own root trace, so `cu_session` is the only link from a turn's
            # action back to the run that performed it, and `outcome` is the only
            # record of whether the input was refused, performed, unverified or
            # of unknown fate. An opaque id and a closed enum — no page or screen
            # text — so both ride outside the content-capture gate.
            :cu_session,
            :outcome,
            # Coexistence (V3 R0): what the courtesy arbiter did about a person
            # at the machine. A closed enum with nothing from the screen in it,
            # so it rides outside the content-capture gate like the pair above.
            :courtesy,
            # Addressing (M42 slice 3): how stale the image an action aimed at was
            # when it was sent, and the code when it named no addressable one. A
            # millisecond count and a closed enum — no id (it does not outlive a
            # session), no dimensions, nothing from the screen — so both ride
            # outside the content-capture gate like the pair above.
            :observation_age_ms,
            :geometry_refusal,
            # References (M42 slice 4): by which mechanism the input went out
            # (`ax` or `foreground_hid`) and what the helper observed of it. Two
            # closed enums; the VALUE a `set_value` carried is content and never
            # appears here, whatever the capture posture.
            :input_method,
            :effect,
            # The check (M42 slice 6): which evidence the action came back with,
            # whether the view it acted in differs from the one it acted on, and
            # what each phase of it cost. A closed enum, a boolean and four
            # millisecond counts — nothing read off the screen, so they ride
            # outside the content-capture gate like the rest of this family.
            :check_kind,
            :check_changed,
            :cu_input_ms,
            :cu_settle_ms,
            :cu_capture_ms,
            :cu_encode_ms,
            # Bound windows (M42 slice 5): what this action was pointed at (one
            # window, or the whole desktop) and how it reached the screen
            # (through accessibility inside a bound window, or in front of the
            # person). Two closed words — never a window title and never an
            # application name, which are content and stay off the row.
            :target_kind,
            :cu_mode,
            # Protocol 12 (M86 P2): the verb an action sent to a control by name,
            # how many dialogs or menus it left open, why an `elements` walk
            # stopped short, and what the walk cost in accessibility messages.
            # A word from the closed verb list, a closed reason and two counts —
            # never a label, a value or a surface's name.
            :cu_verb,
            :cu_surfaces_count,
            :cu_truncated,
            :cu_ax_messages,
            # A voice call's task function (M70 §09): one span per call the
            # model made, refused and cancelled ones included, so the terminal
            # word and the Fermix-minted task id are what tell them apart. A
            # closed enum and an opaque id; the request the model sent is
            # content and is never a field.
            :status,
            :task_id,
            # Window control (M119 section 12): one exec per `computer_task`
            # invocation, marked engine-dispatched, with its closed status and
            # reason, how many goals it planned and finished, its reads,
            # writes, refusals, verifications and stops, what reads and
            # writes cost, and what happened to its last input, and who read
            # the command (`matcher` or a planner model's entry ID, M119 S6b)
            # with the planner call's milliseconds when one was made, and the
            # helper's code behind a `helper_failed` (a fixed protocol word,
            # never its detail). Counts, closed words, an entry ID and two
            # booleans; the owner's words and every label the window showed are
            # content and never a field.
            :dispatched_by,
            :ct_status,
            :ct_reason,
            :ct_goals,
            :ct_done,
            :ct_reads,
            :ct_writes,
            :ct_refusals,
            :ct_verifications,
            :ct_stops,
            :ct_read_ms,
            :ct_write_ms,
            :ct_any_input,
            :ct_last_dispatch,
            :ct_planner,
            :ct_planner_ms,
            :ct_helper_code,
            # An invocation on a linked computer (M97 §6.2): the computer's
            # device id, the invocation's id, how it ended and why the computer
            # refused it. Its run is a root on the computer's own trace, so
            # these are the only link from the turn to it. Two ids and two
            # closed words (atoms live, strings after replay); the target and
            # the arguments are content and never a field. A call the home
            # refused before sending anything (`Computers.Choice`) carries
            # `computer_refusal`, a closed word.
            :computer,
            :invocation,
            :invoke_status,
            :refusal,
            :computer_refusal
          ])
        )
    }
    |> put_io(Map.get(metadata, :input), Map.get(metadata, :output))
    |> put_error(metadata)
    |> drop_nil()
  end

  @doc """
  Build a `tool` span from a `[:fermix, :memory, :write]` event — one durable
  memory write by the background reviewer. Makes a reviewer-driven persist
  observable: the old behavior emitted no span, so a real durable write was
  indistinguishable from a no-op under the turn that triggered it. Point event
  (no duration); `:tool` type + `memory_write` name so it surfaces alongside
  tool spans.
  """
  @spec memory_write_span(map(), map(), keyword()) :: map()
  def memory_write_span(metadata, _measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    started = start_of(ended, 0)

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: to_string(Map.get(metadata, :tool, "memory_write")),
      type: "tool",
      start_time: iso(started),
      end_time: iso(ended),
      metadata:
        drop_nil(
          Map.take(metadata, [:action, :category, :key, :scope_type, :memory_id, :agent, :owner])
        )
    }
    |> drop_nil()
  end

  @doc """
  Build a realtime-lifecycle span from a `[:fermix, :realtime, <phase>]` event.

  The model turn and tool calls reuse `llm_span`/`tool_span`; these point spans
  mark a realtime call's provider lifecycle (session setup, reconnects, errors).
  `:phase` names the event.
  """
  @spec realtime_span(map(), map(), keyword()) :: map()
  def realtime_span(metadata, _measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    started = start_of(ended, 0)

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: "realtime:#{Keyword.fetch!(opts, :phase)}",
      type: "general",
      start_time: iso(started),
      end_time: iso(ended),
      metadata:
        drop_nil(%{
          device_id: Map.get(metadata, :device_id),
          model: Map.get(metadata, :model),
          voice: Map.get(metadata, :voice),
          reason: Map.get(metadata, :reason),
          attempt: Map.get(metadata, :attempt),
          # A `session_updated` whose instructions went without the owner's
          # lists', trips' and projects' lines, or the projects' alone, or kept
          # the last ones, and why.
          kept_lines: Map.get(metadata, :kept_lines),
          kept_lines_reason: Map.get(metadata, :kept_lines_reason)
        })
    }
    |> drop_nil()
  end

  @doc """
  Build the span of one accessory call's link counters from
  `[:fermix, :accessory, :call_link]` (M91): the call's endpoint, engine,
  source and why it ended, and the link's counters
  (`FermixCore.Accessories.Telemetry.call_counters/0`). Counts and closed
  words only; the event carries no audio, transcript or tool name. The
  emitter refuses any measurement outside its closed counter list, so every
  measurement here is one of those counters: they are carried as they came,
  integers only. Its extent is the call's, from `duration_ms`.
  """
  @spec accessory_call_link_span(map(), map(), keyword()) :: map()
  def accessory_call_link_span(metadata, measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    started = start_of(ended, Map.get(measurements, :duration_ms, 0))

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: "accessory:call_link",
      type: "general",
      start_time: iso(started),
      end_time: iso(ended),
      metadata:
        Map.merge(
          drop_nil(%{
            endpoint: Map.get(metadata, :endpoint),
            engine: Map.get(metadata, :engine),
            source: stringify(Map.get(metadata, :source)),
            reason: stringify(Map.get(metadata, :reason))
          }),
          Map.filter(measurements, fn {_name, count} -> is_integer(count) and count >= 0 end)
        )
    }
    |> drop_nil()
  end

  @doc """
  Build a Live-voice phase span from a `[:fermix, :voice_live, <phase>]` event.

  The backend turn a delegation triggers is an ordinary `llm`/`tool` span under
  its own run; these mark the CALL's lifecycle — the provider session, each
  delegation's start and terminal state, and a mid-call provider refusal.

  The key list below is the whole contract (there is no global allowlist), and
  it names correlation ids only: a Live call holds captions, transcript
  fragments and the composed instructions, and none of them may reach a span.
  `delegation_stop` carries `duration_ms`, so a delegation span has real extent
  rather than collapsing the backend turn's elapsed time to a point, and, for
  a result shown in the chat, the row's `server_seq` and the `shown_bytes`,
  never the text.
  """
  @spec voice_live_span(map(), map(), keyword()) :: map()
  def voice_live_span(metadata, measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    duration_ms = Map.get(measurements, :duration_ms, 0)
    started = start_of(ended, duration_ms)

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: "voice_live:#{Keyword.fetch!(opts, :phase)}",
      type: "general",
      start_time: iso(started),
      end_time: iso(ended),
      metadata:
        drop_nil(%{
          device_id: Map.get(metadata, :device_id),
          endpoint: Map.get(metadata, :endpoint),
          # Both task engines share this run kind and these phases (M70 §09):
          # the engine and the voice provider are what tell a Grok call from a
          # GPT Live one on every span, not only on the root.
          engine: Map.get(metadata, :engine),
          provider: Map.get(metadata, :provider),
          model: Map.get(metadata, :model),
          voice: Map.get(metadata, :voice),
          connection: Map.get(metadata, :connection),
          provider_session_id: Map.get(metadata, :provider_session_id),
          delegation_id: Map.get(metadata, :delegation_id),
          revision: Map.get(metadata, :revision),
          turn_session_id: Map.get(metadata, :turn_session_id),
          status: stringify(Map.get(metadata, :status)),
          reason: stringify(Map.get(metadata, :reason)),
          server_seq: Map.get(metadata, :server_seq),
          shown_bytes: Map.get(metadata, :shown_bytes),
          detached: Map.get(metadata, :detached)
        })
    }
    |> drop_nil()
  end

  @doc """
  Build a point span from a `[:fermix, :mcp_client, :lifecycle]` event — one
  outbound MCP client lifecycle phase that happened *inside* a turn
  (`security_block`/`drift`/`reconnect`); the boot-time phases become their own
  self-closing traces in `Aggregation` instead.

  The key list mirrors the emitter's allowlist exactly
  (`FermixCore.Capabilities.MCP.Telemetry`): there is no global allowlist here,
  every builder hard-codes its own, so a key not named below never exports.
  """
  @spec mcp_client_span(map(), map(), keyword()) :: map()
  def mcp_client_span(metadata, measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    duration_ms = Map.get(measurements, :duration_ms, 0)
    started = start_of(ended, duration_ms)

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: "mcp_client:#{stringify(Map.get(metadata, :phase)) || "lifecycle"}",
      type: "general",
      start_time: iso(started),
      end_time: iso(ended),
      metadata:
        drop_nil(%{
          source_id: Map.get(metadata, :source_id),
          plugin: Map.get(metadata, :plugin),
          phase: stringify(Map.get(metadata, :phase)),
          result: stringify(Map.get(metadata, :result)),
          error_class: stringify(Map.get(metadata, :error_class)),
          attempt: Map.get(metadata, :attempt)
        })
    }
    |> drop_nil()
  end

  @doc """
  Build a point span from a `[:fermix, :meeting, :phase]` event — one meeting
  Session state transition, nested under the meeting run's own root trace.

  The key list mirrors the emitter's allowlist exactly
  (`FermixCore.Meetings.Telemetry`): `reason` is a typed end_reason/detail atom,
  never free text, so a phase span carries no meeting content at all.
  """
  @spec meeting_phase_span(map(), map(), keyword()) :: map()
  def meeting_phase_span(metadata, _measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    started = start_of(ended, 0)

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: "meeting:#{stringify(Map.get(metadata, :to)) || "phase"}",
      type: "general",
      start_time: iso(started),
      end_time: iso(ended),
      metadata:
        drop_nil(%{
          meeting_id: Map.get(metadata, :meeting_id),
          platform: stringify(Map.get(metadata, :platform)),
          from: stringify(Map.get(metadata, :from)),
          to: stringify(Map.get(metadata, :to)),
          reason: stringify(Map.get(metadata, :reason))
        })
    }
    |> drop_nil()
  end

  @doc """
  Build a point span from a `[:fermix, :computer_use, :session_pause |
  :session_resume]` event — one in-run lifecycle marker, nested under the
  computer-use run's own root trace (the meeting-phase shape).

  The key list mirrors the emitter's allowlist exactly
  (`FermixCore.ComputerUse.Telemetry`): `mode` and `origin` are fixed labels, and
  nothing a session saw on screen reaches a span. The verb is the name, so a
  trace shows why nothing was dispatched between two actions.
  """
  @spec computer_use_span(map(), map(), keyword()) :: map()
  def computer_use_span(metadata, _measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    started = start_of(ended, 0)

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: "computer_use:#{Keyword.fetch!(opts, :phase)}",
      type: "general",
      start_time: iso(started),
      end_time: iso(ended),
      metadata:
        drop_nil(%{
          mode: stringify(Map.get(metadata, :mode)),
          origin: stringify(Map.get(metadata, :origin))
        })
    }
    |> drop_nil()
  end

  @doc """
  The root fields of one invocation's run on a computer, from a
  `[:fermix, :computer_invocation, :start | :complete | :error]` event (M97
  §6.2): its metadata, its terminal word and, on `:error` alone, its
  `error_info`. `Aggregation` opens the root with the metadata and closes it
  with all three.

  The key list mirrors the emitter's allowlist exactly
  (`FermixCore.Computers.Telemetry`). `session_id` names the root and is not
  repeated; `parent_session` is the server turn that asked, correlation only.
  A bookend adds its `duration_ms` and `result_bytes`; the opener's
  `duration_ms` is a placeholder zero and never exports. The words are read
  alike as atoms (live) or strings (replayed), and nothing an invocation acted
  on or answered is in any of them.
  """
  @spec computer_invocation_root(:start | :complete | :error, map(), map()) :: %{
          metadata: map(),
          status: String.t() | nil,
          error_info: map() | nil
        }
  def computer_invocation_root(verb, metadata, measurements)
      when verb in [:start, :complete, :error] and is_map(metadata) and is_map(measurements) do
    counts =
      if verb == :start, do: %{}, else: Map.take(measurements, [:duration_ms, :result_bytes])

    status = stringify(Map.get(metadata, :status))

    labels =
      drop_nil(%{
        parent_session: Map.get(metadata, :parent_session),
        capability: Map.get(metadata, :capability),
        op: Map.get(metadata, :op),
        origin: stringify(Map.get(metadata, :origin)),
        epoch: Map.get(metadata, :epoch),
        refusal: stringify(Map.get(metadata, :refusal))
      })

    %{
      metadata: Map.merge(labels, counts),
      status: status,
      error_info: invocation_error(verb, status)
    }
  end

  # `failed`, `timed_out` and `unknown` close with `:error`; the status word is
  # the whole diagnosis the event carries, and the event name alone says it
  # failed when a row lost its word.
  defp invocation_error(:error, status),
    do: %{exception_type: "ComputerInvocationError", message: status || "error"}

  defp invocation_error(_verb, _status), do: nil

  @doc """
  Build a point span from a `[:fermix, :timeout, :expired]` event — a failure
  deadline that fired. `error_info` flags it so the span surfaces as errored, not
  silently green; the timeout `name` rides in the event metadata (the event name
  is stable).
  """
  @spec timeout_span(map(), map(), keyword()) :: map()
  def timeout_span(metadata, measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    started = start_of(ended, 0)
    name = stringify(Map.get(metadata, :name)) || "timeout"
    ms = Map.get(measurements, :ms)

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: "timeout:#{name}",
      type: "general",
      start_time: iso(started),
      end_time: iso(ended),
      metadata: drop_nil(%{ms: ms, context: Map.get(metadata, :context)}),
      error_info: %{exception_type: "Timeout", message: "#{name} after #{ms}ms"}
    }
    |> drop_nil()
  end

  @doc """
  Build a span from a `[:fermix, :attachment, :save]` event — the workspace save
  of one operator turn's inbound attachments (M67 D1), lasting its prune and
  writes. Counts only: paths never ride. A save that left any attachment unsaved
  is flagged errored with the first failure's sentence, so it is not silently
  green. `session_id` places the span and is not repeated in its metadata.
  """
  @spec attachment_save_span(map(), map(), keyword()) :: map()
  def attachment_save_span(metadata, measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    started = start_of(ended, div(Map.get(measurements, :duration_us, 0), 1000))

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: "attachment_save",
      type: "general",
      start_time: iso(started),
      end_time: iso(ended),
      metadata:
        measurements
        |> Map.take([:saved, :failed, :files, :bytes, :pruned_files, :pruned_bytes])
        |> Map.merge(%{
          channel: stringify(Map.get(metadata, :channel)),
          outcome: stringify(Map.get(metadata, :outcome))
        })
        |> drop_nil()
    }
    |> maybe_save_failure(metadata)
    |> drop_nil()
  end

  defp maybe_save_failure(span, %{outcome: :failed} = metadata),
    do:
      Map.put(span, :error_info, %{
        exception_type: "AttachmentSaveFailed",
        message: to_string(Map.get(metadata, :detail) || "an attachment was not saved")
      })

  defp maybe_save_failure(span, _metadata), do: span

  @doc """
  Build a point span from a `[:fermix, :checklist, :read | :edit]` event — one
  read or one edit of the owner's lists (M85), lasting the store's
  transaction. Counts and Fermix's own words only: an item's words and a
  list's title never ride. A refused or failed call is flagged errored with
  its tag. `session_id` places the span and is not repeated in its metadata.
  """
  @spec checklist_span(:read | :edit, map(), map(), keyword()) :: map()
  def checklist_span(kind, metadata, measurements, opts) when kind in [:read, :edit] do
    ended = Keyword.fetch!(opts, :ended)
    started = start_of(ended, div(Map.get(measurements, :duration_us, 0), 1000))

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: "checklist_#{kind}",
      type: "general",
      start_time: iso(started),
      end_time: iso(ended),
      metadata:
        measurements
        |> Map.take([:lists, :ops, :duration_us])
        |> Map.merge(%{
          scope: stringify(Map.get(metadata, :scope)),
          made_via: stringify(Map.get(metadata, :made_via)),
          outcome: stringify(Map.get(metadata, :outcome))
        })
        |> drop_nil()
    }
    |> maybe_checklist_failure(metadata)
    |> drop_nil()
  end

  defp maybe_checklist_failure(span, %{outcome: outcome} = metadata)
       when outcome in [:refused, :failed],
       do:
         Map.put(span, :error_info, %{
           exception_type: "Checklist" <> String.capitalize(Atom.to_string(outcome)),
           message: to_string(Map.get(metadata, :error_code) || outcome)
         })

  defp maybe_checklist_failure(span, _metadata), do: span

  @doc """
  Build a point span from a `[:fermix, :trip, :read | :edit]` event — one
  read or one edit of the owner's trips (M89), lasting the store's
  transaction, with what the edit's place lookups did (`places_left` the
  stops whose place the call gave, looked up, to wait or cleared, that the
  store left as they were, their place or wait having changed since the call
  read the trip) and what stopped them
  (`stop_reason`, and `stop_code`, the place search's own code), and what its
  towns did (M89: `towns`, `towns_found`, `towns_not_found` and
  `towns_stop_reason`). Counts,
  Fermix's own words and the provider's codes only: a title, a stop's words, a
  place and a coordinate never ride. A
  refused or failed call is flagged errored with its tag. `session_id` places
  the span and is not repeated in its metadata.
  """
  @spec trip_span(:read | :edit, map(), map(), keyword()) :: map()
  def trip_span(kind, metadata, measurements, opts) when kind in [:read, :edit] do
    ended = Keyword.fetch!(opts, :ended)
    started = start_of(ended, div(Map.get(measurements, :duration_us, 0), 1000))

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: "trip_#{kind}",
      type: "general",
      start_time: iso(started),
      end_time: iso(ended),
      metadata:
        measurements
        |> Map.take([
          :trips,
          :ops,
          :lookups,
          :placed,
          :offered,
          :not_found,
          :not_looked_up,
          :places_left,
          :towns,
          :towns_found,
          :towns_not_found,
          :duration_us
        ])
        |> Map.merge(%{
          scope: stringify(Map.get(metadata, :scope)),
          made_via: stringify(Map.get(metadata, :made_via)),
          outcome: stringify(Map.get(metadata, :outcome)),
          backend: Map.get(metadata, :backend),
          rate_limited: Map.get(metadata, :rate_limited),
          stop_reason: stringify(Map.get(metadata, :stop_reason)),
          stop_code: Map.get(metadata, :stop_code),
          towns_stop_reason: stringify(Map.get(metadata, :towns_stop_reason))
        })
        |> drop_nil()
    }
    |> maybe_trip_failure(metadata)
    |> drop_nil()
  end

  defp maybe_trip_failure(span, %{outcome: outcome} = metadata)
       when outcome in [:refused, :failed],
       do:
         Map.put(span, :error_info, %{
           exception_type: "Trip" <> String.capitalize(Atom.to_string(outcome)),
           message: to_string(Map.get(metadata, :error_code) || outcome)
         })

  defp maybe_trip_failure(span, _metadata), do: span

  @doc """
  Build a point span from a `[:fermix, :agent_loop, :context_compaction]` event
  — one reduction the agent loop applied to a turn's tool results (older results
  folded into digests). The byte pair is the reduction's effect; `count` is
  always 1 and is dropped. `session_id`/`parent_session` place the span and are
  not repeated in its metadata.
  """
  @spec context_compaction_span(map(), map(), keyword()) :: map()
  def context_compaction_span(metadata, measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    started = start_of(ended, 0)

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: "context_compaction",
      type: "general",
      start_time: iso(started),
      end_time: iso(ended),
      metadata:
        drop_nil(%{
          agent: Map.get(metadata, :agent),
          iteration: Map.get(metadata, :iteration),
          level: Map.get(metadata, :level),
          trigger: stringify(Map.get(metadata, :trigger)),
          results: Map.get(measurements, :results),
          bytes_before: Map.get(measurements, :bytes_before),
          bytes_after: Map.get(measurements, :bytes_after)
        })
    }
    |> drop_nil()
  end

  @doc """
  Build a point span from a `[:fermix, :agent_loop, :context_recovery]` event —
  one recovery round after a provider refused a request as too large. `outcome`
  names how the round ended; the event's only measurement is `count: 1`.
  """
  @spec context_recovery_span(map(), map(), keyword()) :: map()
  def context_recovery_span(metadata, _measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    started = start_of(ended, 0)

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      parent_span_id: Keyword.get(opts, :parent_span_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: "context_recovery",
      type: "general",
      start_time: iso(started),
      end_time: iso(ended),
      metadata:
        drop_nil(%{
          agent: Map.get(metadata, :agent),
          iteration: Map.get(metadata, :iteration),
          round: Map.get(metadata, :round),
          outcome: stringify(Map.get(metadata, :outcome))
        })
    }
    |> drop_nil()
  end

  @doc """
  Build a span from a committed pass of a conversation compaction
  (`[:fermix, :compaction, :auto | :forced]`, `FermixCore.Memory.CompactionTelemetry`):
  the `trigger` that ran it, the pass and the most one request makes, whether
  more remains, the history's size by the byte estimate before and after, and
  the summary call's time, which the span covers; for a turn's pass, the
  `phase` that tells which of the turn's two compactions it belongs to
  (`preflight` or `post_delivery`) and the summarizing route's provider and
  model. The span names neither the conversation key nor its channel and chat:
  `FermixOpik.Aggregation` gives it a trace of its own, and the key stays in
  the JSONL row.
  """
  @spec conversation_compaction_span(map(), map(), keyword()) :: map()
  def conversation_compaction_span(metadata, measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    duration_us = Map.get(measurements, :duration_us, 0)
    started = start_of(ended, div(duration_us, 1_000))

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: "conversation_compaction",
      type: "general",
      start_time: iso(started),
      end_time: iso(ended),
      metadata:
        drop_nil(%{
          phase: stringify(Map.get(metadata, :phase)),
          trigger: stringify(Map.get(metadata, :trigger)),
          pass: Map.get(metadata, :pass),
          max_passes: Map.get(metadata, :max_passes),
          more: Map.get(metadata, :more?),
          before_tokens: Map.get(measurements, :before_tokens),
          after_tokens: Map.get(measurements, :after_tokens),
          duration_us: duration_us,
          provider: stringify(Map.get(metadata, :provider)),
          model: stringify(Map.get(metadata, :model))
        })
    }
    |> drop_nil()
  end

  @doc """
  Build a point span from a `[:fermix, :compaction, :auto_skipped]` event whose
  pass was attempted and committed nothing or failed: the `phase` that tells
  which of the turn's two compactions it belongs to, and its `reason`, an atom
  of the turn's own or the provider's failure, each as a string.
  """
  @spec conversation_compaction_skipped_span(map(), map(), keyword()) :: map()
  def conversation_compaction_skipped_span(metadata, _measurements, opts) do
    ended = Keyword.fetch!(opts, :ended)
    started = start_of(ended, 0)

    %{
      id: new_id(started),
      trace_id: Keyword.fetch!(opts, :trace_id),
      project_name: Keyword.fetch!(opts, :project_name),
      name: "conversation_compaction_skipped",
      type: "general",
      start_time: iso(started),
      end_time: iso(ended),
      metadata:
        drop_nil(%{
          phase: stringify(Map.get(metadata, :phase)),
          reason: stringify(Map.get(metadata, :reason))
        })
    }
    |> drop_nil()
  end

  @doc """
  OpenAI-style integer usage map, or nil when no token counts are present.

  The emitters' `:cached`/`:cache_write` counts export as `cached_input_tokens`
  /`cache_creation_input_tokens`. They ride ALONGSIDE `prompt_tokens`, which
  keeps its blended per-provider meaning — a reader subtracts to recover the
  uncached remainder. A count the provider did not report is dropped, never
  zeroed: Opik's own auto-cost ignores cache entirely, so this split is the only
  record a cache-aware price can be computed from.
  """
  @spec usage(map() | nil) :: map() | nil
  def usage(%{} = tokens) when map_size(tokens) > 0 do
    prompt = int(Map.get(tokens, :prompt) || Map.get(tokens, :prompt_tokens))
    completion = int(Map.get(tokens, :completion) || Map.get(tokens, :completion_tokens))
    total = int(Map.get(tokens, :total) || Map.get(tokens, :total_tokens)) || prompt + completion

    drop_nil(%{
      prompt_tokens: prompt,
      completion_tokens: completion,
      total_tokens: total,
      cached_input_tokens: int(Map.get(tokens, :cached)),
      cache_creation_input_tokens: int(Map.get(tokens, :cache_write))
    })
    |> case do
      empty when map_size(empty) == 0 -> nil
      usage -> usage
    end
  end

  def usage(_other), do: nil

  @doc """
  The short provider token Opik recognizes for auto-cost. Codex is OpenAI.
  """
  @spec provider_string(atom() | String.t() | nil) :: String.t() | nil
  def provider_string(nil), do: nil
  def provider_string(:openai), do: "openai"
  # OpenAI Codex runs on the person's ChatGPT plan (M57 §9, O6), billed to the
  # plan, not per token; the OpenAI token prices it at what the turn would have
  # cost on the API, and the span keeps `provider: openai_codex` for anyone
  # separating plan-billed spend.
  def provider_string(:openai_codex), do: "openai"
  def provider_string(:anthropic), do: "anthropic"
  def provider_string(:xai), do: "xai"
  # Explicit clauses pin the Opik pricing tokens for the M12 providers —
  # the catch-all would produce the same strings today, but the clause +
  # test is the documented contract (provider playbook notes 2/34).
  def provider_string(:openrouter), do: "openrouter"
  def provider_string(:ollama), do: "ollama"
  def provider_string(:mistral), do: "mistral"
  def provider_string(:venice), do: "venice"
  def provider_string(:vercel), do: "vercel"
  # The transcription backends emit provider calls of their own (M21). Opik
  # prices neither, but the clause + test is the same documented contract as
  # above: `:local` in particular must read as the on-device backend rather than
  # as an unnamed vendor.
  def provider_string(:deepgram), do: "deepgram"
  def provider_string(:local), do: "local"
  def provider_string(other), do: to_string(other)

  defp provider_span_name(metadata) do
    case Map.get(metadata, :adapter) do
      nil -> "llm:#{Map.get(metadata, :model, "call")}"
      adapter -> "llm:#{adapter}:#{Map.get(metadata, :model, "call")}"
    end
  end

  defp put_io(span, nil, nil), do: span

  defp put_io(span, input, output) do
    span
    |> maybe_put(:input, wrap_io(input))
    |> maybe_put(:output, wrap_io(output))
  end

  defp wrap_io(nil), do: nil
  defp wrap_io(value) when is_binary(value), do: %{text: value}
  defp wrap_io(value), do: %{value: value}

  # Tools surface failure as either a free-form `:error` (plugin/MCP) or the
  # bounded `:error_code`/`:error_summary` pair the builtin browser/shell tools
  # emit. Both map to Opik's structured `error_info` so a failed span is flagged
  # as errored, not silently green.
  defp put_error(span, %{error_code: code} = metadata) when not is_nil(code) do
    message = Map.get(metadata, :error_summary) || code
    Map.put(span, :error_info, %{exception_type: to_string(code), message: to_string(message)})
  end

  defp put_error(span, %{error_summary: summary}) when not is_nil(summary) do
    Map.put(span, :error_info, %{exception_type: "ToolError", message: to_string(summary)})
  end

  defp put_error(span, %{error: error}) when not is_nil(error) do
    Map.put(span, :error_info, %{exception_type: "ToolError", message: to_string(error)})
  end

  defp put_error(span, _metadata), do: span

  defp int(value) when is_integer(value), do: value
  defp int(_value), do: nil

  defp stringify(nil), do: nil
  defp stringify(value) when is_binary(value), do: value
  defp stringify(value) when is_atom(value), do: Atom.to_string(value)
  defp stringify(value), do: inspect(value)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  @doc false
  def drop_nil(map) when is_map(map) do
    map
    |> Map.reject(fn {_k, v} -> is_nil(v) or v == %{} end)
  end
end
