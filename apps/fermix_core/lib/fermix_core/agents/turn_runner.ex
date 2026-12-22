defmodule FermixCore.Agents.TurnRunner do
  @moduledoc """
  Executes a single agent turn for the Main Agent.

  Given a normalized channel message and a `turn_state` snapshot (provider,
  registries, memory config, and the prebuilt runtime context), `run/3` reads
  conversation history, builds the prompt, runs the agent loop, persists the
  USER message, and RETURNS the response — it does not deliver it or persist the
  assistant message. The gateway owns delivery, typing, and the commit.

  History split: `run/3` persists the user message when the turn is accepted;
  the gateway commits the assistant message via `commit/4` only after it
  delivers the reply.

  `deliver` (the third argument) is the gateway delivery closure. It is exposed
  to mid-turn channel tools (`send_attachment`) via the agent-loop context, so
  every channel send — mid-turn and final — flows through the same gateway
  delivery path. `commit/4` also runs memory review + auto-compaction (after
  delivery, so synchronous compaction stays off the reply path).

  Turn execution is pure of scheduling: the caller owns FIFO ordering and task
  supervision. `MainAgent` owns the runtime-context cache and hands a built
  snapshot in via `turn_state`; compaction-failure backoff state lives in
  `MainAgent` and is read/written through `turn_state.main_agent_server`.
  """

  require Logger

  alias FermixCore.AgentLoop
  alias FermixCore.Agents.ConversationKey
  alias FermixCore.Agents.IterationLimits
  alias FermixCore.Agents.LiveCallTurn
  alias FermixCore.Agents.MainAgent
  alias FermixCore.Agents.PhoneCallTurn
  alias FermixCore.Agents.RequestIdentity
  alias FermixCore.Agents.RuntimeContext
  alias FermixCore.Agents.VoiceCall
  alias FermixCore.Agents.WindowControlTurn
  alias FermixCore.Attachments
  alias FermixCore.Attachments.Manifest
  alias FermixCore.Attachments.Workspace
  alias FermixCore.Capabilities.UntrustedContent
  alias FermixCore.Checklists.Note, as: ChecklistNote
  alias FermixCore.Coding.Home.BriefRecall
  alias FermixCore.ComputerHistory.Gate, as: ComputerHistoryGate
  alias FermixCore.ComputerHistory.RecentActivity
  alias FermixCore.ComputerHistory.Taint
  alias FermixCore.Computers
  alias FermixCore.Memory.CompactionConfig
  alias FermixCore.Memory.CompactionTelemetry
  alias FermixCore.Memory.Compactor
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Net.Egress
  alias FermixCore.OpenLoops.DueNote
  alias FermixCore.OpenLoops.Reactions
  alias FermixCore.Prompt.ChannelPresentation
  alias FermixCore.Prompt.CurrentDate
  alias FermixCore.Providers.Descriptor
  alias FermixCore.Providers.Error, as: ProviderError
  alias FermixCore.Providers.Failover
  alias FermixCore.Providers.ModelCatalog
  alias FermixCore.Providers.OpenAI.ChatGPTPlan
  alias FermixCore.Providers.RouteResolver
  alias FermixCore.Realtime.RecentCalls
  alias FermixCore.Reply
  alias FermixCore.ReplyBlocks
  alias FermixCore.Setup.SecretPaths
  alias FermixCore.Telemetry
  alias FermixCore.Temporal.Access, as: TemporalAccess
  alias FermixCore.Tools.EmailDraft
  alias FermixCore.Tools.HarnessSupport
  alias FermixCore.Tools.OfferReplies
  alias FermixCore.Trips.Note, as: TripNote

  @auto_compaction_failure_backoff_ms 60_000

  # The session-env keys whose VALUES are secrets (the Buzz/Nostr signing keys a
  # BYOH harness spawns Fermix with). Everything else in a session env — relay
  # URL, PATH, git config — is addressing, not credentials.
  @redact_env_keys ~w(BUZZ_PRIVATE_KEY NOSTR_PRIVATE_KEY)

  # The closing advice of a scheduled job's overflow reply: a job overflow is
  # fixed by a smaller job, never by a chat command.
  @job_scope_advice "Narrow the task or split it into smaller jobs."

  @doc """
  Run one agent turn and return its response. Persists the USER message (the
  turn was accepted) but NOT the assistant message — the gateway commits that
  via `commit/4` only after delivery. The caller (gateway) owns delivery,
  typing, FIFO ordering, and the commit. `deliver` is the gateway delivery
  closure, exposed to mid-turn channel tools via the agent-loop context.

  `stream_callback` (optional 4th argument) is the channel-streaming seam
  (docs/design/CHANNEL_STREAMING.md §5.2): an opaque 1-arity closure built by
  the gateway that receives `AgentLoop.stream_event()`s. `nil` (the 3-arity
  call) threads nothing — non-streaming surfaces (background runs, CLI sync,
  cron) keep calling `run/3` and are byte-identical to before.

  `activity_callback` (optional 5th argument) is the same shape for
  `AgentLoop.activity_event()`s — tool start/finish, which the ACP surface
  renders as live tool cards (MILESTONE_29_ACP_AGENT_SURFACE.md §8.4). Also
  `nil` by default, so every existing caller threads nothing.

  A turn that answers returns its reply and what `commit/4` is handed with it
  (`t:ran/0`).
  """
  @spec run(
          map(),
          map(),
          Reply.reply_fn(),
          AgentLoop.stream_callback() | nil,
          AgentLoop.activity_callback() | nil
        ) :: {:ok, String.t(), ran()} | {:error, term()}
  def run(msg, turn_state, deliver, stream_callback \\ nil, activity_callback \\ nil)
      when is_function(deliver, 1) do
    # A phone call's backend turn (M94 §11) is chosen before anything of the
    # owner's turn is composed: it derives its whole context itself, and
    # nothing below runs for it.
    case PhoneCallTurn.from_message(msg) do
      {:ok, phone_call} ->
        phone_call
        |> PhoneCallTurn.run(phone_call_runtime(turn_state, stream_callback))
        |> phone_call_ran(phone_call)

      :none ->
        run_owner_turn(msg, turn_state, deliver, stream_callback, activity_callback)
    end
  end

  # A task a voice call raised while it controls a window (M119 S2b) is chosen
  # as early, after the trusted voice gate and before anything of the turn is
  # read or composed: it runs `computer_task` once, with no model call.
  defp run_owner_turn(msg, turn_state, deliver, stream_callback, activity_callback) do
    case WindowControlTurn.from_message(msg) do
      {:ok, voice_call} ->
        run_window_control(msg, turn_state, voice_call, stream_callback)

      :none ->
        run_message_loop(msg, turn_state, deliver, stream_callback, activity_callback)
    end
  end

  # The window task's request is stored as a hand-off's is, spoken and on its
  # call (`persist_user_message/4`, which keeps the scope's handle out with
  # the rest of the trusted map), before the task runs. The turn ends as a
  # hand-off's does, under the delegation's session, having made no model
  # call: it measured no context, which `commit/4` never records.
  defp run_window_control(msg, state, voice_call, stream_callback) do
    start = monotonic_ms()
    conversation_key = ConversationKey.from(msg)
    persist_user_message(conversation_key, msg, state, {:ok, voice_call})
    context = WindowControlTurn.context(msg, voice_call, computer_use_origin(msg))
    sentence = WindowControlTurn.run(msg.content, context, stream_callback)

    :telemetry.execute(
      [:fermix, :agent, :message],
      %{iterations: 0, total_tokens: 0, duration_ms: monotonic_ms() - start},
      context |> turn_message_metadata(msg, %{response: sentence}) |> Map.put(:silent, false)
    )

    {:ok, sentence, ran_of(context, %{context_tokens: 0})}
  end

  # A phone call's backend turn ran under the call's own session; its commit
  # writes nothing and compacts nothing (`commit/4`).
  defp phone_call_ran({:ok, reply, context_tokens}, %{session_id: session_id}),
    do: {:ok, reply, %{context_tokens: context_tokens, session_id: session_id}}

  defp phone_call_ran({:error, _reason} = error, _phone_call), do: error

  # What a phone call's backend turn runs with: the registry, this turn's
  # provider route, the stream callback it tells its reply through, and the
  # snapshot's seams.
  defp phone_call_runtime(state, stream_callback) do
    loop =
      case resolve_loop_adapter(state) do
        {:adapter, mod, opts} -> [adapter: mod, adapter_opts: opts]
        {:routes, routes} -> [routes: routes]
      end

    %{
      capability_registry: state.capability_registry,
      loop: loop,
      tell: stream_callback,
      now_fn: Map.get(state, :now_fn),
      controls: Map.get(state, :phone_call_controls)
    }
  end

  @doc """
  The computer-use origin for a turn, derived from its channel and consumed by the
  attended-origin gate (`ComputerUse.Safety.host_start_allowed?/1`).

  A detached `/background` run (`BackgroundRun.run/1`, channel `"background"`) has
  no live owner surface to observe or abort a host action, so it is `:unattended`
  and fails closed. So is a prompt on one of the daemon's local sockets
  (`fermix ask`, `fermix acp`, the Mac app's chat socket) sent by a process the
  daemon itself started (an agent's shell command, a coding harness's running
  command) or by a detached one (a job such a command left behind with no
  terminal): the daemon read that off the socket's peer (`FermixCore.SocketPeer`),
  and no person is at that terminal, so the prompt cannot lift a scheduled or
  background run into an attended one. So, too, is a coding-run notice re-ingested
  into an ACP conversation (MILESTONE_29 §17.6(c)): the turn is detached from any
  client session, so no client can watch or cancel it. A continuation that
  re-enters an owner's chat stays `:interactive`, because `/stop` still reaches it
  there. A Live voice delegation (M41 §5.1) is `:voice` — an attended surface whose
  owner is speaking and can interrupt. One still running when its call in the chat
  ends stays `:voice`, since the origin is fixed as the turn starts, and loses the
  screen instead at the hand-over (`Realtime.HandedOverCalls`, M119 decision 8).
  Every other turn reaching `run/3` is a foreground interaction — a human in a
  chat or `fermix ask` — and is `:interactive`. Scheduled jobs bypass `run/3` and
  default to `:unattended`.

  Derived here rather than read off the message, so the three readers in this
  module (the taint stamp, the frozen Computer History gate, and the loop
  context) can never disagree about what kind of surface the turn ran on.
  """
  @spec computer_use_origin(map()) :: :interactive | :unattended | :voice
  def computer_use_origin(%{channel: "background"}), do: :unattended

  # The sender a channel stamps from the daemon's peer read (`FermixChannels.CLI`,
  # the ACP Peer, the companion adapter), matched as a plain metadata value on any
  # channel because core cannot compile-depend on the channels.
  def computer_use_origin(%{metadata: %{caller: caller}})
      when caller in [:daemon_descendant, :detached],
      do: :unattended

  # The sentinel `FermixChannels.Channels.Acp.detached_turn/0` stamps on a
  # re-ingested coding-run notice, read as a plain metadata value for the same
  # reason. The dispatcher's test pins the pair.
  def computer_use_origin(%{metadata: %{acp_turn: :detached}}), do: :unattended

  # A phone call's backend turn (M94 §11): nobody who can watch or stop a host
  # action is there, so it fails closed, whatever else the message says.
  def computer_use_origin(%{source_trust: :phone_call}), do: :unattended

  def computer_use_origin(msg) when is_map(msg), do: chat_origin(VoiceCall.from_message(msg))

  defp chat_origin({:ok, _voice_call}), do: :voice
  defp chat_origin(:none), do: :interactive

  @typedoc """
  What a turn that answered hands `commit/4`, through the queue that delivers
  its reply: the peak provider-reported prompt-token count of its run, and the
  session its provider calls ran under (with the call it belongs to, on a Live
  hand-off), which the compaction after the reply is told under.
  """
  @type ran :: %{
          required(:context_tokens) => non_neg_integer(),
          optional(:private_brief) => boolean(),
          required(:session_id) => String.t(),
          optional(:parent_session) => String.t()
        }

  @doc """
  Commit a delivered turn: persist the assistant message, dispatch a background
  memory review, and run auto-compaction. The gateway calls this only after the
  reply was delivered. Auto-compaction is synchronous; running it here keeps it
  off the reply path.

  `ran` is what `run/5` answered with the reply (`t:ran/0`). Auto-compaction
  triggers on its `context_tokens`, the real measure, against the model's
  context window, so the threshold behaves identically across providers and
  models, and is told under its `session_id` (`Memory.CompactionTelemetry`).
  """
  @spec commit(map(), map(), String.t(), ran()) :: :ok | :compacted
  def commit(msg, turn_state, response, %{context_tokens: tokens, session_id: session_id} = ran)
      when is_integer(tokens) and is_binary(session_id) do
    # A phone call's backend turn keeps no history and starts no memory review
    # (M94 §11): nothing of the call is written.
    case PhoneCallTurn.from_message(msg) do
      {:ok, _phone_call} -> :ok
      :none -> commit_owner_turn(msg, turn_state, response, ran)
    end
  end

  defp commit_owner_turn(msg, turn_state, response, ran) do
    case WindowControlTurn.from_message(msg) do
      {:ok, _voice_call} -> commit_window_control(msg, turn_state, response)
      :none -> commit_turn(msg, turn_state, response, ran)
    end
  end

  # A window task's commit (M119 S2b, decision 7) stores the spoken result as
  # the turn's reply, beside the request `run/5` stored, where the call's
  # hand-offs are stored: the chat's history for a call in the chat, the
  # call's own store for a private one. It does nothing else: no taint stamp
  # (the turn read no Computer History), no open-loop record, no memory
  # review, no compaction, and the conversation's carried context-token count
  # stays as it was, since a 0 from a turn with no model call would make the
  # next ordinary turn skip its compaction check.
  defp commit_window_control(msg, turn_state, response) do
    ConversationStore.add_message(ConversationKey.from(msg), "assistant", response,
      server: turn_state.conversation_store,
      sender: "main",
      agent_id: turn_state.memory_agent_id,
      owner_id: turn_state.memory_owner_id
    )
  end

  # The protected reply is only for the live app. The store, compactor,
  # background memory review and any later provider see the same marker.
  defp commit_turn(msg, state, _response, %{private_brief: true, context_tokens: tokens}) do
    key = ConversationKey.from(msg)

    ConversationStore.add_message(key, "assistant", BriefRecall.marker(),
      server: state.conversation_store,
      sender: "main",
      agent_id: state.memory_agent_id,
      owner_id: state.memory_owner_id
    )

    carry_context_tokens(state, key, {:committed, :ok, tokens})
  end

  defp commit_turn(msg, turn_state, response, %{context_tokens: context_tokens} = ran) do
    conversation_key = ConversationKey.from(msg)

    # Read the replayed conversation BEFORE persisting the reply: the stamp
    # depends on what the model actually saw this turn (§13.6 transitivity).
    # The re-read is deliberate — the per-turn `context` that knows what was
    # injected never reaches `commit`, and threading a flag through the channels
    # gateway was rejected (deviation 8). The conversation is single-flight, so
    # what this reads is exactly what `run` replayed plus this turn's own
    # (never-tainted) user message.
    replayed =
      ConversationStore.get_history(conversation_key, server: turn_state.conversation_store)

    tainted? = reply_tainted?(msg, turn_state, replayed)

    add_message_opts =
      [
        server: turn_state.conversation_store,
        sender: "main",
        agent_id: turn_state.memory_agent_id,
        owner_id: turn_state.memory_owner_id
      ] ++ history_taint_opt(tainted?)

    ConversationStore.add_message(conversation_key, "assistant", response, add_message_opts)

    :ok =
      record_open_loop_raise(msg, turn_state, conversation_key, {response, tainted?}, replayed)

    # A Live voice delegation never dispatches a memory review (M41 §5.2): a
    # spoken fragment is not a durable fact about the owner, and an ephemeral
    # call has no history worth mining. `MainAgent` freezes the decision into
    # the snapshot, so a mid-call config change cannot move it. Neither does a
    # guest's turn: a review is the owner's memory being written, and it waits
    # for a turn the owner took.
    if memory_review?(msg, turn_state), do: maybe_start_memory_review(msg, turn_state)

    result =
      maybe_auto_compact(
        CompactionTelemetry.subject(conversation_key, :post_delivery, ran),
        turn_state,
        compaction_target(turn_state),
        context_tokens
      )

    :ok = carry_context_tokens(turn_state, conversation_key, {:committed, result, context_tokens})
    result
  end

  # Stamp the assistant turn history-tainted (MILESTONE_32 §13.6) on either of
  # the two ways a reply becomes activity-derived:
  #
  #   * the Recent Activity section was Gate-permitted this turn (the section's
  #     own predicate), or
  #   * the replay carried an activity-derived message UNMASKED, so the model
  #     could paraphrase it — the same transitivity the compactor applies to a
  #     checkpoint summary distilled from a tainted turn. Without this, a
  #     `/history off` turn on an all-local chain (which legitimately replays
  #     tainted turns unmasked) persisted the paraphrase clean, and a later
  #     ungranted-remote turn masked the original and sent the paraphrase.
  #
  # The decision reads the SAME frozen snapshot the section injection read
  # (`turn_state.computer_history_gate`, built once by MainAgent), so a
  # `/history off` or grant edit landing mid-turn can never make the stamp
  # disagree with the section — the exact drift the live re-derivation had. The
  # context re-derivation remains only for callers without a frozen snapshot.
  defp history_taint_opt(true), do: [metadata: Taint.metadata()]
  defp history_taint_opt(false), do: []

  # The one decision above, also told ahead of a hand-off's reply (M56 §9).
  defp reply_tainted?(msg, turn_state, replayed) do
    gate_context = %{
      source_trust: Map.get(msg, :source_trust),
      ordered_routes: Map.get(turn_state, :ordered_routes),
      computer_use_origin: computer_use_origin(msg),
      harness_continuation_depth: harness_continuation_depth(msg)
    }

    opts = history_gate_opts(turn_state)
    routes = Map.get(turn_state, :ordered_routes)

    Taint.tainted_turn?(gate_context, opts) or
      Taint.carries_unmasked_taint?(replayed, routes, opts)
  end

  # The turn's frozen Gate snapshot as taint opts, or `[]` for a caller that
  # has none (the live derivation). Built once and shared by every taint
  # decision in the turn — the replay mask, the compaction mask, and the commit
  # stamp all read one grant set.
  defp history_gate_opts(turn_state) do
    case Map.get(turn_state, :computer_history_gate) do
      nil -> []
      snapshot -> [snapshot: snapshot]
    end
  end

  @doc """
  The turn's frozen Computer History gate snapshot (MILESTONE_32 — the Gate is
  "snapshotted once per turn"). MainAgent builds it when it freezes
  `turn_state`; every reader in the turn — the Recent Activity section,
  `recall_activity`'s advertise/execute gates, the pinned route chain, and the
  commit-time taint stamp — consumes this one snapshot, so a config flip landing
  mid-turn cannot make any two of them disagree. `opts` is passed to
  `Gate.snapshot/2` (`:surfaces?`, `:config`), the surfacing/posture injection seam.
  """
  @spec computer_history_gate(map(), term(), keyword()) :: ComputerHistoryGate.Snapshot.t()
  def computer_history_gate(msg, ordered_routes, opts \\ []) when is_list(opts) do
    ComputerHistoryGate.snapshot(
      %{
        source_trust: Map.get(msg, :source_trust),
        ordered_routes: ordered_routes,
        computer_use_origin: computer_use_origin(msg),
        harness_continuation_depth: harness_continuation_depth(msg)
      },
      opts
    )
  end

  @typedoc """
  Where the reply is read. `:chat` (the default) answers a conversation turn;
  `:job` is a scheduled run's delivered failure text, which has no "message" and
  no chat to type `/new` or `/compact` into.
  """
  @type reply_surface :: :chat | :job

  @doc """
  Map an agent-loop error reason to the user-facing reply text.

  One mapping from reason to sentence; `surface:` (`t:reply_surface/0`, default
  `:chat`) only picks the variant whose advice fits where the reply is read. A
  `{:context_recovery_failed, reason}` (the in-loop compression call failed)
  prefixes the inner reason's own reply, so a provider sentence rides along.
  `get_env:` (default `System.get_env/1`) is the daemon's environment, which an
  API-key auth failure reads to name a key that came from it rather than from
  the store. Raises `ArgumentError` on an unknown option or surface.
  """
  @spec error_reply(term()) :: String.t()
  @spec error_reply(term(), [
          {:surface, reply_surface()} | {:get_env, (String.t() -> String.t() | nil)}
        ]) :: String.t()
  def error_reply(reason, opts \\ []) when is_list(opts) do
    reply_for(reason, reply_context!(opts))
  end

  defp reply_context!(opts) do
    opts = Keyword.validate!(opts, surface: :chat, get_env: &System.get_env/1)

    case {opts[:surface], opts[:get_env]} do
      {surface, get_env} when surface in [:chat, :job] and is_function(get_env, 1) ->
        %{surface: surface, get_env: get_env}

      {surface, _get_env} when surface not in [:chat, :job] ->
        raise ArgumentError, "error_reply surface must be :chat or :job, got: #{inspect(surface)}"

      {_surface, other} ->
        raise ArgumentError,
              "error_reply get_env must be a 1-arity function, got: #{inspect(other)}"
    end
  end

  defp reply_for({:all_routes_failed, [{_provider, _reason} | _rest] = attempted}, ctx) do
    providers = Enum.map_join(attempted, ", ", fn {provider, _reason} -> to_string(provider) end)
    {_last_provider, last_reason} = List.last(attempted)

    "All configured providers failed (tried: #{providers}). Last error: " <>
      reply_for(last_reason, ctx)
  end

  # A route that cannot take a part of the turn (M67): failover tried the rest
  # of the chain first, so this sentence shows only when none could.
  defp reply_for({:attachment_unsupported, :image, provider, model}, _ctx) do
    "That message includes an image, but the current model (#{provider}/#{model}) can't accept " <>
      "images. Switch to a vision-capable model, or send text only."
  end

  defp reply_for({:attachment_unsupported, {:image_format, mime}, provider, model}, _ctx) do
    "That message includes a #{mime} picture, which the current model (#{provider}/#{model}) " <>
      "can't accept. Send it as a JPEG or PNG, or switch models."
  end

  defp reply_for({:attachment_unsupported, :document, provider, model}, _ctx) do
    readers =
      Descriptor.all()
      |> Enum.filter(& &1.documents?)
      |> Enum.map_join(", ", & &1.label)

    "That message includes a PDF, but the current model (#{provider}/#{model}) can't take a " <>
      "PDF inline. Switch to a vision model on one of #{readers}, or send the pages as pictures."
  end

  # The summarizer's own refusals are atoms (`:empty_summary`, `:too_deep`)
  # with no sentence of their own; a provider reason gets its reply.
  defp reply_for({:context_recovery_failed, reason}, _ctx) when is_atom(reason) do
    "The context filled and I couldn't compress earlier results " <>
      "(the summarizer returned nothing usable: #{reason})."
  end

  defp reply_for({:context_recovery_failed, reason}, ctx) do
    "The context filled and I couldn't compress earlier results: " <> reply_for(reason, ctx)
  end

  defp reply_for(:context_overflow_after_compaction, ctx),
    do: overflow_after_compaction_reply(ctx.surface)

  defp reply_for(reason, ctx) do
    cond do
      context_length_error?(reason) ->
        context_length_reply(ctx.surface)

      reply = chatgpt_plan_reply(reason) ->
        reply

      auth_error?(reason) ->
        auth_reply(reason, ctx.get_env)

      max_iterations_error?(reason) ->
        "I hit the investigation step limit before finishing that request. " <>
          "Try narrowing the ask, or rerun it as a deeper investigation after increasing limits."

      reply = provider_error_reply(reason) ->
        reply

      true ->
        generic_reply(ctx.surface)
    end
  end

  defp context_length_reply(:chat) do
    "This conversation has grown larger than the model's context window, so I couldn't " <>
      "process that turn. Send /new to start a fresh session (your long-term memory is kept), " <>
      "or /compact to summarize this one, then resend."
  end

  defp context_length_reply(:job) do
    "This run's conversation grew larger than the model's context window. " <> @job_scope_advice
  end

  # The overflow happened inside one turn, after in-loop compaction: resending,
  # /new or /compact would repeat it, so the advice is to shrink the request.
  defp overflow_after_compaction_reply(:chat) do
    "That request produced more tool output than the model's context window can hold, " <>
      "even after I compressed earlier results. Ask for a narrower slice, or split the request."
  end

  defp overflow_after_compaction_reply(:job) do
    "The run's tool results grew larger than the model's context window, even after earlier " <>
      "results were compressed. " <> @job_scope_advice
  end

  defp generic_reply(:chat), do: "Sorry, I encountered an error processing your message."
  defp generic_reply(:job), do: "The run failed with an error."

  # The adapters return :context_length_exceeded for OpenAI-family overflow; the
  # binary fallback catches other providers that only surface a message string.
  defp context_length_error?(:context_length_exceeded), do: true

  defp context_length_error?(reason) when is_binary(reason) do
    downcased = String.downcase(reason)

    String.contains?(downcased, "context_length_exceeded") or
      String.contains?(downcased, "maximum context length") or
      String.contains?(downcased, "context window")
  end

  defp context_length_error?(_reason), do: false

  defp max_iterations_error?(reason) when is_binary(reason) do
    String.contains?(reason, "Maximum iterations")
  end

  defp max_iterations_error?(_reason), do: false

  # The gateway's inbound attachments (M67) become two things: the manifest
  # composed into the user text, which is what is persisted (so history and
  # compaction know what was attached, what could not be read and where each
  # file was kept), and the turn-local content parts the provider encoders read.
  # A turn without attachments keeps its text byte-identical and has no parts.
  defp with_attachments(msg, state, session_id, voice_call) do
    attachments =
      msg
      |> Map.get(:inbound_attachments)
      |> List.wrap()
      |> keep_in_workspace(msg, state, session_id, voice_call)

    {%{msg | content: Manifest.compose(msg.content, attachments)}, Attachments.parts(attachments)}
  end

  # D1: an owner's chat turn keeps its attachments in the workspace, so a later
  # turn can open them. A guest's turn keeps nothing (the owner's workspace is
  # not a guest's locker), nor does a Live hand-off, whose screen frame is never
  # persisted. `turn_state.sandbox_config` names the sandbox, else the live one.
  defp keep_in_workspace([], _msg, _state, _session_id, _voice_call), do: []

  defp keep_in_workspace(attachments, msg, state, session_id, :none) do
    case profile_trust(Map.get(msg, :source_trust)) do
      :operator ->
        Workspace.save(attachments, sandbox_context(state),
          channel: msg.channel,
          session_id: session_id
        )

      :guest ->
        attachments
    end
  end

  defp keep_in_workspace(attachments, _msg, _state, _session_id, {:ok, _voice_call}),
    do: attachments

  defp sandbox_context(%{sandbox_config: config}) when not is_nil(config),
    do: %{sandbox_config: config}

  defp sandbox_context(_state), do: %{}

  # Build the user turn. Text-only stays a bare `%{role, content}` map —
  # byte-identical to the pre-multimodal shape (no `:parts` key), so
  # accounting, compaction, persistence, and the provider prompt cache are
  # untouched. Inbound pictures and PDFs ride a transient `:parts` list the
  # provider encoder reads; they are never persisted.
  defp build_user_message(msg, []), do: %{role: "user", content: msg.content}
  defp build_user_message(msg, parts), do: %{role: "user", content: msg.content, parts: parts}

  defp run_message_loop(msg, state, deliver, stream_callback, activity_callback) do
    start = System.monotonic_time(:millisecond)
    # `:none` on every non-voice turn, which is what keeps each voice seam below
    # a one-sided read rather than a branch in the shared turn path (M41 §7).
    voice_call = VoiceCall.from_message(msg)
    session_id = session_id(voice_call)
    owner_text = UntrustedContent.owner_text(msg)
    {msg, parts} = with_attachments(msg, state, session_id, voice_call)
    conversation_key = ConversationKey.from(msg)
    :ok = drop_earlier_records(state, conversation_key)
    %RuntimeContext{} = ctx = state.runtime_context
    cache_status = Map.get(msg, :__runtime_context_cache_status, :hit)
    source_trust = Map.get(msg, :source_trust)
    # Computed BEFORE the profile is selected (MILESTONE_29 §17.6(b)): the
    # harness surface is decided by one input per turn, and both consumers of
    # that decision — this selection and each tool's `advertise?/1`, which reads
    # the same two keys off `context` below — are fed it. A predicate that saw a
    # different map at each call site is how the prompt and the wire drift apart.
    session_env = session_env_for(source_trust, msg)
    advertise_context = %{channel: msg.channel, session_env: session_env}

    profile =
      profile_for_turn(
        ctx,
        source_trust,
        state.capability_registry,
        advertise_context,
        voice_call,
        phone_call_result(msg)
      )

    emit_runtime_context_cache_telemetry(state, cache_status, profile)

    # A snapshot, so a preflight compaction commits only over this same read.
    {history_snapshot, history_duration_us} =
      Telemetry.timed_us(fn ->
        ConversationStore.get_history_snapshot(conversation_key,
          server: state.conversation_store
        )
      end)

    user_message = build_user_message(msg, parts)

    {history, preflight_compaction} =
      conversation_key
      |> CompactionTelemetry.subject(:preflight, %{
        session_id: session_id,
        parent_session: parent_session(voice_call)
      })
      |> maybe_preflight_auto_compact(state, history_snapshot)

    maybe_notify_preflight_compacted(preflight_compaction, deliver, voice_call)
    emit_history_telemetry(msg, conversation_key, history, history_duration_us)

    # Strict Computer History taint (MILESTONE_32 §13.6): a prior activity-derived
    # assistant turn is masked before it can ride this turn's route chain if any
    # hop is an ungranted remote. On a permitted (all-local-or-granted) chain it
    # passes through untouched.
    masked_history =
      Taint.mask_for_chain(history, Map.get(state, :ordered_routes), history_gate_opts(state))

    messages =
      RuntimeContext.messages_for(
        ctx,
        profile,
        masked_history,
        user_message,
        extra_system_messages(voice_call) ++ computers_messages(state, profile.trust)
      )

    accounting = RuntimeContext.accounting_for(ctx, profile)
    emit_prompt_context_telemetry(state.memory_agent_id, messages, accounting, cache_status)

    context = %{
      agent_name: "main",
      conversation_key: conversation_key,
      # A Live delegation's turn is a CHILD run of its voice call: the session
      # the LIVE session minted correlates the turn, and `parent_session` is the
      # call id, which is what nests the turn's provider spans under the
      # `voice_live` root (M41 §9). `nil` on every other turn, so the loop's
      # adapter opts are byte-identical to before.
      session_id: session_id,
      parent_session: parent_session(voice_call),
      # The owner request's own identity (`Agents.RequestIdentity`), one per
      # turn and shared by every tool call in it: what a tool whose effect
      # outlives the turn (a phone call) records as the request that asked. A
      # request re-run after the owner's `/confirm` keeps its own
      # (`request_id/1`).
      request_id: request_id(msg),
      capability_registry: state.capability_registry,
      provider: state.provider,
      # Turn-start route-chain snapshot for subagents (§7): static for the
      # turn — a subagent spawned after a mid-turn failover still starts at
      # the primary and runs its own bounded failover.
      ordered_routes: Map.get(state, :ordered_routes),
      # The turn-frozen Computer History gate (see computer_history_gate/2):
      # one snapshot serves the Recent Activity section, the recall_activity
      # advertise/execute gates, and the commit-time taint stamp.
      computer_history_gate: Map.get(state, :computer_history_gate),
      skill_registry: state.skill_registry,
      agent_supervisor: state.agent_supervisor,
      task_supervisor: state.task_supervisor,
      journal_base_dir: state.journal_base_dir,
      memory_store: state.memory_store,
      memory_repo: state.memory_repo,
      memory_agent_id: state.memory_agent_id,
      memory_owner_id: state.memory_owner_id,
      # The clock the turn's open-loop reads share (the reply capture, the due
      # note, the open-loop tools); nil reads the real one.
      now_fn: Map.get(state, :now_fn),
      # A memory tool that changes USER.md or MEMORY.md invalidates the cached
      # runtime context here, so the next turn is built from what it saved.
      main_agent_server: Map.get(state, :main_agent_server),
      prompt_accounting: accounting,
      source_channel: msg.channel,
      source_trust: source_trust,
      # Request cwd admits the owner's live working directory into the sandbox's
      # standard-mode roots (SANDBOX_ACCESS_APPROVAL_FLOW §2/§7). Gated on
      # operator trust: only a trusted local origin may steer the sandbox cwd, so
      # an attacker-influenced remote channel can never widen roots. PathPolicy
      # reads this same `:cwd` key as the relative-path resolution base.
      cwd: request_cwd_for(source_trust, msg),
      # The client-session env overlay (MILESTONE_29_ACP_AGENT_SURFACE §8.3): an
      # ACP session's spawn env, which `Sandbox.CommandTool` merges over the
      # policy env so the model can run the client's own CLI (`buzz`) with the
      # credentials and PATH the harness spawned Fermix with. Operator-gated for
      # the same reason as `cwd`: only a trusted local origin may steer what a
      # child process sees. `nil` on every other surface.
      session_env: session_env,
      # Values that must never reach a telemetry content preview, derived from
      # `session_env` by `@redact_env_keys`. `Tools.Telemetry.maybe_put_content`
      # is the single choke point that consumes them (§8.3 — the export boundary
      # Fermix owns, given the credentials themselves are peer-parity visible).
      redact_values: redact_values_for(session_env),
      # Attended-origin gate (COMPUTER_USE.md §7.6): only a turn with a live owner
      # surface who can abort may start a host session. Derived from the channel via
      # computer_use_origin/1 so a detached `/background` run fails closed instead of
      # being mislabelled attended. Scheduled jobs bypass TurnRunner (SessionManager's
      # `:unattended` default); voice tags `:voice` on its own path.
      computer_use_origin: computer_use_origin(msg),
      reply_fn: deliver,
      # The grant-approval seam (SANDBOX_ACCESS_APPROVAL_FLOW §6.1): an operator
      # turn carries the gateway's approval closure so `request_directory_access`
      # can bind a pending grant to the owner's conversation. Absent (nil) on
      # unattended/cron/guest turns, where the tool fails closed.
      approval_fn: Map.get(msg, :approval_fn),
      # The owner-inbox seam for a channel without slash commands (ACP): the
      # gateway's closure that sends an access-sensitive confirmation to the
      # owner's own chat (`Capabilities.AccessGate`). Absent (nil) elsewhere.
      owner_inbox_approval_fn: Map.get(msg, :owner_inbox_approval_fn),
      # The Live call a delegation belongs to, so an access-sensitive command
      # parks on that call and the owner's spoken yes can answer it. `nil` on
      # every non-voice turn (a forged `voice_call` never clears `VoiceCall`).
      voice_call_id: voice_call_id(voice_call),
      # The call's mode (`"chat"` or `"private"`, M56 §5), nil off a call: in a
      # chat call what the reply cannot say is shown in the owner's chat, so
      # `ChannelPresentation.channel_of/1` tells it a screen's lines.
      voice_conversation: voice_conversation(voice_call),
      channel: msg.channel,
      # Chat context (private DM vs shared group), from the inbound message
      # metadata. `request_directory_access` reads it to keep the tap-to-copy
      # `/confirm <token>` line out of group-visible approval prompts
      # (SANDBOX_ACCESS_APPROVAL_FLOW: token disclosure in shared channels).
      chat_type: chat_type_of(msg),
      # Whether the delivering channel renders a private one-tap approval button
      # that carries the confirmation token (Telegram). Plain data resolved by the
      # gateway (never the channel module). `request_directory_access` reads it to
      # decide whether it may drop the tap-to-copy `/confirm <token>` from a
      # shared-chat prompt — safe only because the button delivers the token
      # privately. Defaults false, so any surface without a button keeps the token.
      private_approval_button?: Map.get(msg, :private_approval_button?, false),
      # Coding-harness continuation depth (CODING_HARNESS_ORCHESTRATION §23.2): a
      # finished chat-origin run re-enters the conversation as a synthesized
      # message carrying its chain depth. A run launched from that turn inherits
      # depth+1 on its ledger row, which is what bounds the chain — so the depth
      # must reach the run tools through the turn context. Zero on an ordinary turn.
      harness_continuation_depth: harness_continuation_depth(msg),
      # The finished run's id on that synthesized message (nil on every other
      # turn): `Capabilities.AccessGate` reads that run's ledger row to let the
      # follow-up turn start the next run of the chain without asking, only in
      # its folder and with its coding agent.
      harness_run_id: harness_run_id(msg),
      # Reaction capability resolved by the gateway (nil on no-reaction channels).
      # Plain data, never the channel module — the `react` tool reads it to gate
      # its own advertisement and build the emoji enum (EMOJI_REACTION_ACKS §5.4).
      reaction_spec: Map.get(msg, :reaction_spec),
      # The app session that carried the turn draws chips (`draws_choices`,
      # stamped by its channel from its hello, never read from a payload):
      # `offer_replies` reads it to gate its own advertisement.
      draws_choices: draws_choices?(msg),
      # The app session that carried the turn draws email drafts
      # (`draws_email_drafts`, stamped the same way): `email_draft` reads it
      # to gate its own advertisement, and the turn's end writes the drafts'
      # words after its sentence (`with_drafts/3`).
      draws_email_drafts: draws_email_drafts?(msg),
      # The mail plugins ready as such a turn begins, read once
      # (`EmailDraft.ready_mailboxes/0`): the tool's schema, its description
      # and its calls read this one list, so a mailbox going unready mid-turn
      # never leaves the schema an empty choice. No other turn reads them.
      mailboxes: drawn_mailboxes(msg),
      # This-turn inbound channel pictures (M14), so `generate_image` edit can
      # reference `inbound:last`. Transient like `:parts`, never persisted.
      inbound_images: Enum.filter(parts, &match?(%{type: :image}, &1)),
      # What this turn's first model call carries that someone else could have
      # written: a forwarded message, its attachments (a voice note aside), a
      # coding-run continuation's vendor text, and below a Recent Activity note
      # that rendered. A provenance for `Capabilities.AccessGate`, from this
      # turn's message, so a later turn replaying the text is not tainted, with
      # one exception: the owner's message that answers a phone call's report
      # starts as having read the call (`initial_outside_sources/2`). The loop
      # keeps it (`put_new`) and folds in what the turn's tools read.
      outside_sources: initial_outside_sources(msg, history),
      # What the owner typed, before the attachment manifest was composed into
      # the content, and nothing for a forwarded message. An open-loop answer
      # given after outside content must quote it (`OpenLoops.Registry`), and it
      # is the reply an open loop's follow-up captures (`OpenLoops.Reactions`).
      owner_text: owner_text
    }

    # The composed prompt + runtime section are cached per profile, so neither
    # the current date (it would freeze until the cache is invalidated) nor the
    # channel's presentation posture (a profile is shared across channels) can
    # live there. Inject both fresh every turn instead. Presentation goes FIRST
    # because it is byte-stable for the conversation's lifetime, which keeps the
    # date note's once-a-day churn the only churn in this prompt region.
    messages = inject_channel_presentation(messages, msg)

    # The lists' and trips' lines are the channel's whose reply this is
    # (`ChannelPresentation.channel_of/1`): the turn's own, but a call's on a
    # hand-off whose reply is only said.
    presented = ChannelPresentation.channel_of(context)

    messages =
      append_system_note(messages, ChecklistNote.rules(context, presented, draws_lists?(msg)))

    # The owner's trips (M89 §04) beside the lists, only while a trip exists
    # (C8); a trip tool tells a turn that was not told how its channel shows
    # a trip (`trips_told`).
    trips = TripNote.lines(context, presented, draws_trips?(msg))

    context =
      Map.merge(context, %{trips_told: trips.rules != nil, draws_trips: draws_trips?(msg)})

    messages = append_system_note(messages, trips.rules)
    messages = append_system_note(messages, events_note(context, msg))
    messages = append_system_note(messages, choices_note(context))
    messages = inject_current_date(messages)
    messages = append_system_note(messages, ChecklistNote.index(context))
    messages = append_system_note(messages, trips.index)
    messages = inject_recent_calls(messages, state, source_trust, voice_call)
    {messages, context} = inject_recent_activity(messages, context)
    context = BriefRecall.prepare(msg, context, Map.get(state, :brief_opts, []))
    :ok = capture_open_loop_reply(context, owner_text)
    {messages, context} = inject_open_loop_due(messages, context)
    messages = inject_live_call(messages, Map.get(state, :live_call))

    # `/ultra` is now a run-mode of the normal turn (not a separate
    # orchestrator): the tag unlocks the wider `subagents` caps via
    # `subagent_mode: :ultra` in context (which the loop reads when refreshing
    # the tool schema and the tool reads at execution) and prepends an
    # exhaustive-mode addendum to the system prompt. Everything then flows
    # through the ordinary loop — so its workers nest under the parent trace
    # exactly like regular `subagents` (the orphan-trace bug is dissolved).
    {messages, context} = apply_run_profile(run_profile(msg), messages, context)

    {loop_opts, loop_runtime_duration_us} =
      Telemetry.timed_us(fn ->
        build_loop_runtime(state, messages, context,
          source_trust: source_trust,
          capabilities: profile.capabilities,
          dispatchable_capabilities: Map.get(profile, :dispatchable, profile.capabilities),
          stream_callback: stream_callback,
          activity_callback: activity_callback
        )
      end)

    emit_loop_runtime_telemetry(msg, conversation_key, source_trust, loop_runtime_duration_us)
    tell_history_tainted(voice_call, msg, state, history, stream_callback)
    persist_user_message(conversation_key, msg, state, voice_call)

    # The instant the run starts, on the turn's own clock: every rung 1 raise
    # the run records comes at or after it (`record_open_loop_outside_content/3`).
    opened_at = open_loop_now(context)
    ran = run_normal(loop_opts, context, msg, {start, Map.get(state, :live_call), opened_at})
    :ok = carry_context_tokens(state, conversation_key, ran)
    with_drafts(ran, state, context)
  end

  # A turn whose session draws email drafts ends by sealing the drafts its
  # `email_draft` calls kept and writing their words after its sentence, the
  # one text the queue delivers and `commit/4` stores (ConversationStore
  # keeps role and content alone, so the model's next turn knows a draft only
  # from these words). One call hands back the list the reply's block is
  # sealed from (`ReplyBlocks.seal_drafts/2`), so the words and the block
  # cannot differ. A turn that made none, and every other turn, returns its
  # reply as the loop gave it. `:reply_blocks` is a test's own holder.
  defp with_drafts({:ok, sentence, ran}, state, %{draws_email_drafts: true} = context) do
    holder = Map.get(state, :reply_blocks, ReplyBlocks)
    drafts = sealed_drafts(holder, context.conversation_key)
    {:ok, ReplyBlocks.stored_text(sentence, drafts), ran}
  end

  defp with_drafts(outcome, _state, _context), do: outcome

  # A holder that cannot answer is the operator's to read: the reply stands
  # as its sentence, and the session's seal, which takes from the same holder,
  # draws no card either.
  defp sealed_drafts(holder, conversation_key) do
    ReplyBlocks.seal_drafts(holder, conversation_key)
  catch
    :exit, reason ->
      Logger.error(
        "the email drafts of a turn in #{inspect(conversation_key)} were not sealed: " <>
          inspect(reason)
      )

      []
  end

  # M56 §9: a hand-off's reply reaches its Live session before `commit/4`
  # stamps it, so the stamp it will carry is told to its channel first, from
  # this process, ahead of the reply: the session must not give a reply drawn
  # from Computer History to a voice provider that may not carry it. Decided
  # by `reply_tainted?/3`, the decision `commit/4` stamps with, over the history
  # this turn replays (what commit re-reads, less this turn's own, never
  # tainted, request). A turn with no stream has no channel to tell.
  defp tell_history_tainted({:ok, _voice_call}, msg, state, history, stream_callback)
       when is_function(stream_callback, 1) do
    if reply_tainted?(msg, state, history), do: stream_callback.(:history_tainted)
    :ok
  end

  defp tell_history_tainted(_voice_call, _msg, _state, _history, _stream_callback), do: :ok

  # The turn's outside content before any tool runs, from its message: a
  # forwarded message and its attachments, when it re-enters as a finished
  # coding run's notice (the continuation marker, whose content is the vendor
  # CLI's text) that run's provenance, or as a finished phone call's result
  # (the same marker and the call's own, whose content frames the words of the
  # person called) that call's, and when it is a request re-run after the
  # owner's `/confirm` what its parked turn had read (`:resumed_sources`, set
  # only by that re-ingest). What `history` replays brings nothing, but for the
  # one exception the owner set after a call (M94 D26):
  # `put_call_report_source/3`.
  defp initial_outside_sources(msg, history) do
    sources = UntrustedContent.message_sources(msg)

    sources =
      if harness_continuation_depth(msg) > 0,
        do: MapSet.put(sources, continuation_source(msg)),
        else: sources

    sources
    |> put_call_report_source(msg, history)
    |> MapSet.union(resumed_sources(msg))
  end

  # The owner's message that answers a phone call's report starts as having
  # read the call: whatever happens next is their own new request, and any
  # risky action it asks for waits for their confirmation, since the report it
  # answers frames what the person called said. Only that message: one that is
  # itself a continuation notice is not the owner's, and once the owner has
  # sent any other message the report is only replayed. What reached the
  # conversation in between and is not the owner's changes nothing.
  defp put_call_report_source(sources, msg, history) do
    if harness_continuation_depth(msg) == 0 and answers_call_report?(history),
      do: MapSet.put(sources, UntrustedContent.phone_call_source()),
      else: sources
  end

  # Whether the owner has sent nothing since a phone call's report: walking
  # `history` back from its newest message, a call's report (the flag the
  # store keeps on it, `ConversationStore`'s `phone_call_result`) comes before
  # any message of the owner's own. A checkpoint summary is a system message
  # and carries no flag, so a report compacted into one is gone.
  defp answers_call_report?(history) when is_list(history) do
    case history |> Enum.reverse() |> Enum.find(&owners_or_report?/1) do
      %{phone_call_result: true} -> true
      _owner_message_or_none -> false
    end
  end

  # A user-role message that is a call's report or the owner's own. Fermix's
  # replies, a coding run's notice and a guest's message are neither, so one
  # of them after a report does not stand in for the owner's answer.
  defp owners_or_report?(%{role: "user", phone_call_result: true}), do: true
  defp owners_or_report?(%{role: "user", harness_continuation: true}), do: false
  defp owners_or_report?(%{role: "user", guest: true}), do: false
  defp owners_or_report?(%{role: "user"}), do: true
  defp owners_or_report?(_not_a_user_message), do: false

  defp continuation_source(msg) do
    if phone_call_result(msg),
      do: UntrustedContent.phone_call_source(),
      else: UntrustedContent.harness_continuation_source()
  end

  defp resumed_sources(msg) do
    case Map.get(msg, :resumed_sources) do
      %MapSet{} = sources -> sources
      nil -> MapSet.new()
    end
  end

  defp run_profile(msg) do
    (Map.get(msg, :metadata) || %{}) |> Map.get(:run_profile)
  end

  defp chat_type_of(msg) do
    metadata = Map.get(msg, :metadata) || %{}
    Map.get(metadata, :chat_type) || Map.get(metadata, "chat_type")
  end

  # A coding-run chain's metadata is read under atom keys only: the gateway
  # sets them, and keeps them only on what the continuation dispatcher or a
  # grant resume hands it, so a string-keyed copy (a payload's, a stored row's)
  # is never read as a continuation.
  defp harness_continuation_depth(msg) do
    metadata = Map.get(msg, :metadata) || %{}

    case Map.get(metadata, :harness_continuation_depth) do
      depth when is_integer(depth) and depth > 0 -> depth
      _absent_or_invalid -> 0
    end
  end

  defp harness_run_id(msg) do
    metadata = Map.get(msg, :metadata) || %{}
    run_id = Map.get(metadata, :harness_run_id)

    if harness_continuation_depth(msg) > 0 and is_binary(run_id) and run_id != "",
      do: run_id,
      else: nil
  end

  # A phone call's result marker (M94 §04), read like the coding run's: under
  # its atom key, on a continuation only, which only the continuation
  # dispatcher hands the gateway. It names the turn's outside source, and it
  # is what gives the turn its reply-only profile (`profile_for_turn/6`).
  defp phone_call_result(msg) do
    metadata = Map.get(msg, :metadata) || %{}
    call_id = Map.get(metadata, :phone_call_result)

    if harness_continuation_depth(msg) > 0 and is_binary(call_id) and call_id != "",
      do: call_id,
      else: nil
  end

  # The owner request this turn is: the one a grant resume hands back, under
  # its atom key, which only the grant resume hands the gateway (it drops one
  # from every other message), or a fresh one.
  defp request_id(msg) do
    metadata = Map.get(msg, :metadata) || %{}
    request_id = Map.get(metadata, :request_id)
    if RequestIdentity.valid?(request_id), do: request_id, else: RequestIdentity.mint()
  end

  # The Live backend addendum (M41 §6.3), spliced right after the runtime
  # contract for this ONE turn. It rides the turn, never the cached profile, so
  # a text conversation's prompt is untouched.
  defp extra_system_messages({:ok, %{prompt_addendum: addendum}}),
    do: [%{role: "system", content: addendum}]

  defp extra_system_messages(:none), do: []

  # The home's computers (M97 §6.5), read for this turn, in its own process
  # and at its trust, as the turn's `computer` argument is
  # (`Computers.Argument`), never from the cached runtime context, which
  # nothing rebuilds when a computer joins or goes away (M102 N10). It follows
  # the voice addendum, since it changes whenever a computer connects or goes
  # away. `turn_state.computers_opts` is a test's seams for `Computers`.
  defp computers_messages(state, trust) do
    opts = Keyword.put(Map.get(state, :computers_opts, []), :trust, trust)

    case Computers.prompt_section(opts) do
      nil -> []
      section -> [%{role: "system", content: section}]
    end
  end

  defp session_id({:ok, %{turn_session_id: turn_session_id}}), do: turn_session_id
  defp session_id(:none), do: "main-#{System.unique_integer([:positive, :monotonic])}"

  # A reply draws only what its own turn's tools put (`FermixCore.ReplyBlocks`):
  # what an earlier turn in the conversation put and no reply took (a Live
  # call's hand-off in the chat, a turn that ended with no reply, failed or was
  # stopped) is dropped as this turn begins, before any tool of it runs, the
  # drafts such a turn never sealed with it, which no reply takes. The
  # conversation's turns run one at a time, and a reply takes its turn's
  # records before that turn ends, so none a reply is owed is here. The place
  # index stays (`ReplyBlocks.place_by_url/3`). A holder that cannot answer is
  # the operator's to read: the turn runs, and a reply stands as its text.
  # `:reply_blocks` is a test's own holder.
  defp drop_earlier_records(state, conversation_key) do
    state |> Map.get(:reply_blocks, ReplyBlocks) |> ReplyBlocks.drop(conversation_key)
  catch
    :exit, reason ->
      Logger.error(
        "an earlier turn's reply records in #{inspect(conversation_key)} were not dropped: " <>
          inspect(reason)
      )

      :ok
  end

  defp parent_session({:ok, %{call_id: call_id}}), do: call_id
  defp parent_session(:none), do: nil

  defp voice_call_id({:ok, %{call_id: call_id}}), do: call_id
  defp voice_call_id(:none), do: nil

  defp voice_conversation({:ok, %{conversation: conversation}}), do: conversation
  defp voice_conversation(:none), do: nil

  defp request_cwd_for(:operator, msg), do: Map.get(msg, :request_cwd)
  defp request_cwd_for(_trust, _msg), do: nil

  defp session_env_for(:operator, msg), do: Map.get(msg, :session_env)
  defp session_env_for(_trust, _msg), do: nil

  defp redact_values_for(session_env) when is_map(session_env) do
    Enum.flat_map(@redact_env_keys, fn key ->
      case Map.get(session_env, key) do
        value when is_binary(value) and value != "" -> [value]
        _absent_or_empty -> []
      end
    end)
  end

  defp redact_values_for(_absent), do: []

  defp apply_run_profile(:ultra, messages, context) do
    {inject_ultra_addendum(messages), Map.put(context, :subagent_mode, :ultra)}
  end

  defp apply_run_profile(_normal, messages, context), do: {messages, context}

  # The Mac's connection that carried the turn pulled the lists' index, so its
  # app draws them (M85 §07): stamped by the companion channel under an atom
  # key, never read from a payload.
  defp draws_lists?(%{metadata: %{draws_lists: true}}), do: true
  defp draws_lists?(_msg), do: false

  # The connection that carried the turn pulled the trips' index, so its app
  # draws them (M89 §06), stamped by the channel under an atom key, never read
  # from a payload. No connection pulls it until the daemon serves trips
  # (E3), so every turn is told to write a trip's days out.
  defp draws_trips?(%{metadata: %{draws_trips: true}}), do: true
  defp draws_trips?(_msg), do: false

  # The connection that carried the turn draws the events its reply carries
  # (EVENTS_DRAWN_AS_CARDS §04: companion 8 or mobile 3), stamped by the
  # companion and mobile channels under an atom key, never read from a
  # payload. Only a turn that may use the event tools hears it; byte-stable
  # for the connection, so it sits before the date as the list line does.
  defp events_note(context, %{metadata: %{draws_events: true}} = msg) do
    if TemporalAccess.operator_read_turn?(context),
      do: ChannelPresentation.events_line(msg.channel, true)
  end

  defp events_note(_context, _msg), do: nil

  # The app session that carried the turn draws chips (`draws_choices`,
  # stamped by its channel under an atom key, never read from a payload).
  defp draws_choices?(%{metadata: %{draws_choices: true}}), do: true
  defp draws_choices?(_msg), do: false

  # The app session that carried the turn draws email drafts
  # (`draws_email_drafts`, stamped by its channel under an atom key, never
  # read from a payload).
  defp draws_email_drafts?(%{metadata: %{draws_email_drafts: true}}), do: true
  defp draws_email_drafts?(_msg), do: false

  defp drawn_mailboxes(msg),
    do: if(draws_email_drafts?(msg), do: EmailDraft.ready_mailboxes(), else: [])

  # A turn offered `offer_replies` is told its app draws the answers it
  # offers: one predicate, the tool's own, so the line rides exactly the
  # turns the tool does. Byte-stable for the app's session, so it sits
  # before the date as the events line does.
  defp choices_note(context) do
    if OfferReplies.advertise?(context), do: ChannelPresentation.choices_line()
  end

  # Kept in the leading system run (the Anthropic adapter requires system
  # messages to lead) so the date sits with the rest of the system prompt.
  # The owner's lists (M85 §05) ride beside these two on the owner's private
  # turns: their rules after the presentation, byte-stable for the
  # conversation, and the line naming the lists after the date, changing only
  # when a list is made, renamed, moved or removed (`Checklists.Note`).
  defp inject_current_date(messages), do: append_system_note(messages, CurrentDate.note())

  # The gists of the last Live calls in the chat (M56 §4.2), for an owner's
  # chat turn, never a hand-off's: a hand-off is the call, and reads the chat.
  # The note changes only when a call ends, so it sits beside the date note
  # in the leading system run rather than in `extra_system_messages`: that seam
  # is spliced ahead of the prompt memory, where each call's end would break
  # the prompt cache for USER.md and MEMORY.md too, and it is the hand-off's
  # own addendum, decided by the turn's voice call. Nor can it live in the
  # cached runtime context, which nothing rebuilds when a call ends.
  defp inject_recent_calls(messages, state, :operator, :none) do
    note =
      RecentCalls.note(
        Map.get(state, :memory_repo),
        Map.get(state, :ordered_routes),
        history_gate_opts(state)
      )

    append_system_note(messages, note)
  end

  defp inject_recent_calls(messages, _state, _trust, _voice_call), do: messages

  # Per-turn Recent Activity section (MILESTONE_32 §11.1), gated by the single
  # ComputerHistory.Gate — `note/1` returns nil (a no-op here) when the Gate
  # denies it or there is no activity yet. A note that rendered summarises pages
  # other people wrote, so the turn records it as an outside source.
  defp inject_recent_activity(messages, context) do
    case RecentActivity.note(context) do
      nil ->
        {messages, context}

      note ->
        source = UntrustedContent.recent_activity_source()
        context = Map.update!(context, :outside_sources, &MapSet.put(&1, source))
        {append_system_note(messages, note), context}
    end
  end

  # Rung 1 of a due open loop (MILESTONE_78 §04 stage 3): an owner's private turn
  # carries the note while a loop is due. It changes only when a loop comes due
  # or settles, so it sits in the leading system run beside the recent-activity
  # note and ahead of the live-call line; `note/1` is nil on every other turn. A
  # loop noted after outside content may carry someone else's words, so a note
  # that frames one records that source, as a Recent Activity note does.
  defp inject_open_loop_due(messages, context) do
    case DueNote.note(context) do
      nil ->
        {messages, context}

      {note, sources} ->
        context = Map.update!(context, :outside_sources, &MapSet.union(&1, sources))
        {append_system_note(messages, note), context}
    end
  end

  # The owner's message as the reply to an open loop's follow-up still awaiting
  # one in this conversation (M83 §07), taken before the run so the due note
  # reads it, on the turn's own clock, the one the due note reads. The reply is
  # what the owner typed (`UntrustedContent.owner_text/1`, the same text an
  # open-loop answer after outside content must quote): read before any
  # attachment's manifest or inlined text is composed into the turn's content,
  # and nothing for a forwarded message or a voice hand-off, so an attachment
  # with no caption, someone else's words and a call's composed exchange are no
  # reply. `Reactions.capture/3` does nothing on a turn the due note would not
  # carry. Context, like the due note: a failure is logged and the turn goes on.
  defp capture_open_loop_reply(context, owner_text) do
    case Reactions.capture(context, owner_text, open_loop_now(context)) do
      {:ok, _answered} ->
        :ok

      {:error, reason} ->
        Logger.warning("open_loops: the owner's reply could not be recorded: #{inspect(reason)}")
    end
  end

  defp open_loop_now(%{now_fn: now_fn}) when is_function(now_fn, 0), do: now_fn.()
  defp open_loop_now(_context), do: DateTime.utc_now()

  # What Fermix said when this turn raised an open loop (M83 §07): the delivered
  # reply's closing sentences, recorded here because the Queue commits only a
  # reply it delivered, past its `fresh?` check, so a stopped turn's reply is
  # never recorded as said. Only a turn the record follows
  # (`Reactions.noted_turn?/1`) reaches the store. The turn began at its own
  # user message, the last one `replayed` holds; the rung 1 follow-ups it
  # recorded are this conversation's raised since then and still without
  # text, written in one statement, with the reply's own history stamp, so a
  # reply that could see the owner's computer activity leaves words that come
  # back only where activity may. Logged on failure: the reply is out either
  # way.
  defp record_open_loop_raise(msg, turn_state, conversation_key, reply, replayed) do
    context = raise_context(msg, turn_state, conversation_key)
    if Reactions.noted_turn?(context), do: record_raise(context, reply, replayed), else: :ok
  end

  defp record_raise(context, {response, tainted?}, replayed) do
    with {:ok, since} <- turn_started_at(replayed),
         {:ok, _written} <- Reactions.record_raised_with(context, response, since, tainted?) do
      :ok
    else
      {:error, reason} ->
        Logger.warning("open_loops: what Fermix raised could not be recorded: #{inspect(reason)}")
    end
  end

  defp turn_started_at(replayed) do
    case replayed |> Enum.reverse() |> Enum.find(&(&1.role == "user")) do
      %{timestamp: %DateTime{} = at} -> {:ok, at}
      _none -> {:error, :no_turn_start}
    end
  end

  # The fields `Reactions.noted_turn?/1` (the private-turn check,
  # `OpenLoops.Access.private_owner_turn?/1`) and `Reactions.record_raised_with/4`
  # read, derived from the message as the turn's own context derived them.
  defp raise_context(msg, turn_state, conversation_key) do
    source_trust = Map.get(msg, :source_trust)

    %{
      conversation_key: conversation_key,
      memory_repo: turn_state.memory_repo,
      memory_owner_id: turn_state.memory_owner_id,
      memory_agent_id: turn_state.memory_agent_id,
      source_trust: source_trust,
      computer_use_origin: computer_use_origin(msg),
      harness_continuation_depth: harness_continuation_depth(msg),
      channel: msg.channel,
      chat_type: chat_type_of(msg),
      session_env: session_env_for(source_trust, msg),
      now_fn: Map.get(turn_state, :now_fn)
    }
  end

  # A typed chat turn during a Live call in the chat (M56 §4.4): the line exists
  # only while the call the snapshot froze does, and goes last in the leading
  # system run, so a call costs the prompt cache two breaks, not one per turn.
  defp inject_live_call(messages, live_call),
    do: append_system_note(messages, LiveCallTurn.note(live_call))

  # Per-channel presentation posture (CHANNEL_LONGFORM_PRESENTATION §7). A pure
  # function of the channel and chat type — both `ConversationKey`-stable — so
  # the block is byte-identical across every turn of a conversation. Machine and
  # terminal surfaces return nil and the prompt is left untouched.
  defp inject_channel_presentation(messages, msg) do
    append_system_note(messages, ChannelPresentation.note(msg.channel, chat_type_of(msg)))
  end

  defp append_system_note(messages, nil), do: messages

  defp append_system_note(messages, note) when is_binary(note) do
    {system_run, rest} = Enum.split_while(messages, &(&1.role == "system"))
    system_run ++ [%{role: "system", content: note}] ++ rest
  end

  # Insert the ultra-mode addendum as the last leading system message — after
  # the composed system prompt, before history. Keeps system messages leading
  # (the Anthropic adapter requires it) and places the mode instruction where
  # the model reads it last.
  defp inject_ultra_addendum(messages) do
    {system_run, rest} = Enum.split_while(messages, &(&1.role == "system"))
    system_run ++ [%{role: "system", content: ultra_addendum()}] ++ rest
  end

  # Folds the old decompose/verify/synthesize stage prompts into one freeform
  # instruction (§6). No parser — the model drives fan-out through `subagents`.
  defp ultra_addendum do
    """
    ## Exhaustive mode (/ultra)
    This request was sent with /ultra — a deep, high-effort task where breadth and rigor
    matter more than speed.
    - Decompose it broadly and fan out WIDE with the `subagents` tool: many narrow, parallel
      probes, each gathering one specific piece of evidence. Prefer more probes over fewer —
      one probe = one question / one source / one angle.
    - For the hardest or highest-stakes sub-problems, also fan out for DEPTH: run two or three
      independent `subagents` on the SAME sub-problem (different framings or approaches),
      compare their results, and keep the best-supported answer — discard the rest.
    - Don't answer from a single pass when the question has many facets; gather first.
    - Before relying on a finding, check it is well-supported; drop weak or unsupported ones.
    - Then synthesize everything into one thorough, well-organized answer, and note any gaps
      the probes could not cover.
    """
    |> String.trim()
  end

  defp run_protected(loop_opts, %{brief_scope: _} = context) do
    case AgentLoop.run(loop_opts) do
      {:ok, result} ->
        BriefRecall.finish(context, result)

      {:error, :brief_revoked} ->
        {:error, :brief_revoked}

      {:error, reason} ->
        if BriefRecall.exposed?(context),
          do: {:error, :private_reply_failed},
          else: {:error, reason}
    end
  end

  defp run_protected(loop_opts, _context), do: AgentLoop.run(loop_opts)

  defp run_normal(loop_opts, context, msg, {start, live_call, opened_at}) do
    case run_protected(loop_opts, context) do
      {:ok, result} ->
        duration_ms = System.monotonic_time(:millisecond) - start
        silent? = LiveCallTurn.silent?(live_call, result.response)

        :telemetry.execute(
          [:fermix, :agent, :message],
          %{
            iterations: result.iterations,
            total_tokens: result.total_tokens,
            duration_ms: duration_ms
          },
          context |> turn_message_metadata(msg, result) |> Map.put(:silent, silent?)
        )

        Logger.info(
          "Agent loop completed in #{result.iterations} iterations, #{result.total_tokens} tokens"
        )

        if silent?, do: tell_silent(Keyword.get(loop_opts, :stream_callback))
        tell_outside_sources(context, Keyword.get(loop_opts, :stream_callback), result)
        :ok = record_open_loop_outside_content(context, result, opened_at)
        {:ok, result.response, ran_of(context, result)}

      {:error, reason} ->
        Logger.error("Agent loop failed: #{inspect(reason)}")

        :telemetry.execute(
          [:fermix, :agent, :message_error],
          %{count: 1},
          turn_error_metadata(context, msg, reason)
        )

        {:error, reason}
    end
  end

  # What the commit after the reply is handed (`t:ran/0`): the run's peak
  # measure, and the turn's own session, never one minted again.
  defp ran_of(context, result) do
    context
    |> Telemetry.correlation()
    |> Map.put(:context_tokens, Map.get(result, :context_tokens, 0))
    |> Map.merge(Map.take(result, [:private_brief]))
  end

  # A Live or Grok call's voice model hears every hand-off's reply, so what one
  # hand-off read can steer the words of the next. The hand-off tells its call
  # what it read, from this process, before its reply, as it tells a reply drawn
  # from Computer History; the call starts its later hand-offs with it. A turn
  # that is no hand-off, or read nothing, tells nothing.
  defp tell_outside_sources(%{voice_call_id: call_id}, stream_callback, %{outside_sources: read})
       when is_binary(call_id) and is_function(stream_callback, 1) do
    if MapSet.size(read) > 0, do: stream_callback.({:outside_sources, read})
    :ok
  end

  defp tell_outside_sources(_context, _stream_callback, _result), do: :ok

  # A rung 1 raise is stamped from what the turn had read when the model
  # recorded it as asked; a page read after that is known only now, with the
  # run's whole read. A turn that read any marks every raise it recorded, so
  # what it said comes back framed (M83 §07, `OpenLoops.Reactions`), before
  # `commit/4` stores the text. Logged on failure: the reply is out either way.
  defp record_open_loop_outside_content(context, %{outside_sources: read}, opened_at) do
    case Reactions.record_raised_after_outside_content(context, read, opened_at) do
      {:ok, _marked} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "open_loops: a raise after outside content could not be marked: #{inspect(reason)}"
        )
    end
  end

  # M56 §4.4: the turn ends with no reply, and its channel, the one surface
  # that streams it, is told before the reply reaches it, from this same
  # process, so it shows nothing for the turn. The reply still goes back to
  # the queue, which delivers and commits it as any other.
  defp tell_silent(stream_callback) when is_function(stream_callback, 1),
    do: stream_callback.(:silent_reply)

  defp tell_silent(nil), do: :ok

  defp turn_message_metadata(context, msg, %{private_brief: true}),
    do: context |> turn_metadata(msg) |> Map.put(:content_withheld, true)

  defp turn_message_metadata(context, msg, result) do
    context
    |> turn_metadata(msg)
    |> maybe_put_turn_content(msg, Map.get(result, :response))
  end

  # A failed turn carries the same identity and the same content-gated input as a
  # successful one: the failure is the trace a reader most needs, and dropping the
  # message that produced it is what made the M29/Buzz duplicate-reply incident
  # unreadable. No output — the turn produced none; `reason` carries the failure.
  defp turn_error_metadata(context, msg, reason) do
    context
    |> turn_metadata(msg)
    |> Map.put(:reason, reason)
    |> maybe_put_turn_content(msg, nil)
  end

  defp turn_metadata(context, msg) do
    %{
      channel: msg.channel,
      chat_id: msg.chat_id,
      sender: msg.sender,
      session_id: context.session_id,
      agent: context.agent_name
    }
  end

  # The one content path for both turn outcomes, so neither can drift out of the
  # `capture_content?` gate.
  defp maybe_put_turn_content(metadata, msg, response) do
    if Telemetry.capture_content?() do
      metadata
      |> Map.put(:input, Telemetry.preview(Map.get(msg, :content)))
      |> maybe_put_turn_output(response)
    else
      metadata
    end
  end

  defp maybe_put_turn_output(metadata, nil), do: metadata

  defp maybe_put_turn_output(metadata, response),
    do: Map.put(metadata, :output, Telemetry.preview(response))

  # See `error_reply/2` for the auth-vs-generic mapping these patterns drive.
  # Adapters return structured `{:provider_error, %{kind: :auth}}`.
  defp auth_error?(:no_auth_file), do: true
  defp auth_error?(:refresh_failed), do: true
  defp auth_error?(:invalid_grant), do: true
  defp auth_error?({:provider_error, status, _body}) when status in [401, 403], do: true
  defp auth_error?({:provider_error, %{kind: :auth}}), do: true
  defp auth_error?({:provider_error, %{status: status}}) when status in [401, 403], do: true
  defp auth_error?(%{status: status}) when status in [401, 403], do: true

  defp auth_error?(reason) when is_binary(reason) do
    String.match?(
      reason,
      ~r/\b(401|403|Unauthorized|refresh_token_reused|invalid_grant|invalid_token|no_auth_file)\b/i
    )
  end

  defp auth_error?(_other), do: false

  # The hint keys on how the route authenticates: subscription OAuth gets a
  # sign-in, API-key modes get key advice, and Codex-shaped reasons (token
  # errors, refresh failures, bare strings) a sign-in again. Each names the
  # Providers settings every app and the setup page show, never a command
  # (AGENTS.md, app-managed production configuration).
  defp auth_reply({:provider_error, %{provider: :anthropic, auth_mode: :oauth}}, _get_env) do
    "Claude subscription authentication failed — sign in with the Claude subscription " <>
      "again in Fermix's Providers settings and retry."
  end

  # xAI 403 in OAuth mode is tier/entitlement denial, not a stale token —
  # re-login won't fix it (design doc §6.5).
  defp auth_reply({:provider_error, %{provider: :xai, auth_mode: :oauth, status: 403}}, _get_env) do
    "SpaceXAI subscription access denied — the Grok plan may not include API access. " <>
      "Switch to an API key in Fermix's Providers settings, or check the plan tier."
  end

  defp auth_reply({:provider_error, %{provider: :xai, auth_mode: :oauth}}, _get_env) do
    "SpaceXAI subscription authentication failed — sign in with the SpaceXAI Grok " <>
      "subscription again in Fermix's Providers settings and retry."
  end

  # Codex is OAuth-only — "check the API key" advice would mislead.
  defp auth_reply({:provider_error, %{provider: :openai_codex}}, _get_env) do
    "Authentication failed — sign in with ChatGPT again in Fermix's Providers settings " <>
      "and try again."
  end

  # Any other OAuth-tagged auth failure gets reconnect advice, never API-key
  # advice (provider design §13 note 11 — dispatch on auth_mode, not a
  # per-provider allowlist).
  defp auth_reply({:provider_error, %{provider: provider, auth_mode: :oauth}}, _get_env) do
    label = ProviderError.provider_label(provider)

    "#{label} authentication failed — sign in to #{label} again in Fermix's Providers " <>
      "settings and retry."
  end

  # Vercel AI Gateway answers 403 to a team with no payment method on file,
  # free credits included, and 401 to a bad key, so key advice would send the
  # person to a key that is fine (M105 §11).
  defp auth_reply({:provider_error, %{provider: :vercel, status: 403}}, _get_env) do
    "Vercel AI Gateway refused this request (HTTP 403), which it does when the Vercel team " <>
      "has to add a payment method before AI Gateway serves it. Add one in the Vercel " <>
      "dashboard under AI Gateway and retry; if one is already on file, check the Vercel " <>
      "AI Gateway API key in Fermix's Providers settings."
  end

  # config/runtime.exs layers a nonblank `<PROVIDER>_API_KEY` over the stored
  # key at every start, so "check the key in setup" would send the operator to
  # a key the daemon is not using.
  defp auth_reply({:provider_error, %{provider: provider}}, get_env) when is_atom(provider) do
    label = ProviderError.provider_label(provider)

    case provider_key_override(provider, get_env) do
      nil ->
        "#{label} authentication failed — check the #{label} API key in Fermix's Providers " <>
          "settings and retry."

      env ->
        "#{label} authentication failed with the API key from #{env} in the daemon's " <>
          "environment, which Fermix uses instead of a stored key. Correct that variable, " <>
          "or start the daemon without it to use the stored key, then retry."
    end
  end

  defp auth_reply(_reason, _get_env) do
    "Authentication failed — sign in again in Fermix's Providers settings and try again."
  end

  defp provider_key_override(provider, get_env) do
    case Enum.find(
           SecretPaths.all(),
           &(&1.path == [:fermix_core, :providers, provider, :api_key])
         ) do
      %{key: key} -> SecretPaths.env_override(key, get_env)
      nil -> nil
    end
  end

  # OpenAI Codex's ChatGPT plan route names each refusal (M57 §8), and those
  # sentences come before the auth and status clauses: a plan refusal answered
  # with a 403 is not a stale credential. The vendor's own words follow the
  # sentence. A 401 or 403 with no sentence of its own (a bare `{"detail": ...}`
  # before the stream) is quoted as it came rather than called a sign-in fault.
  defp chatgpt_plan_reply({:provider_error, %{provider: :openai_codex} = error} = reason) do
    case ChatGPTPlan.refusal_sentence(reason) do
      nil -> chatgpt_words_reply(error)
      sentence -> sentence <> chatgpt_words_suffix(error)
    end
  end

  defp chatgpt_plan_reply(_reason), do: nil

  defp chatgpt_words_reply(%{kind: :auth, status: status} = error) when status in [401, 403],
    do: "ChatGPT refused the request (HTTP #{status})." <> chatgpt_words_suffix(error)

  defp chatgpt_words_reply(_error), do: nil

  defp chatgpt_words_suffix(error) do
    case Map.get(error, :provider_words) do
      words when is_binary(words) and words != "" -> " ChatGPT said: \"#{words}\""
      _absent -> ""
    end
  end

  defp provider_error_reply({:provider_error, %{kind: :rate_limit} = error}) do
    "#{provider_label(error)} rate-limited this request. Wait briefly and retry."
  end

  defp provider_error_reply({:provider_error, %{kind: :quota} = error}) do
    "#{provider_label(error)} quota or credits are exhausted. Check the provider account, " <>
      "billing, or model access, then retry."
  end

  # When the server declared its failure in words (`provider_words`, set
  # explicitly by the adapter — never parsed out of :message), quote them: the
  # operator must be able to tell a provider-side outage from a Fermix defect.
  defp provider_error_reply({:provider_error, %{kind: :provider_unavailable} = error}) do
    case Map.get(error, :provider_words) do
      words when is_binary(words) and words != "" ->
        "#{provider_label(error)} is unavailable or overloaded right now — the provider " <>
          "reported: \"#{words}\" This is a provider-side failure, not something on this " <>
          "machine. Retry shortly, or switch providers."

      _absent ->
        "#{provider_label(error)} is unavailable or overloaded right now. Retry later, or switch providers."
    end
  end

  defp provider_error_reply({:provider_error, %{kind: :timeout} = error}) do
    "#{provider_label(error)} timed out before returning a response. Retry, or lower the request size."
  end

  defp provider_error_reply({:provider_error, %{kind: :not_implemented} = error}) do
    "#{provider_label(error)} provider calls are not implemented yet. Switch providers in setup."
  end

  # A 200 the server itself declared terminal while delivering neither text nor a
  # tool call (`code: "empty_response"`). The status
  # floor below would render it "returned HTTP 200", which reads as a transport
  # fault that did not happen; the provider's own sentence is the diagnosis.
  defp provider_error_reply({:provider_error, %{code: "empty_response"} = error}) do
    "#{provider_label(error)} ended the turn without producing a reply. #{provider_message(error)}"
  end

  defp provider_error_reply({:provider_error, %{status: status} = error}) do
    "#{provider_label(error)} returned HTTP #{status}. #{provider_message(error)}"
  end

  defp provider_error_reply({:provider_transport_error, %{kind: :timeout} = error}) do
    "#{provider_label(error)} provider request hit a network timeout. Retry, or check network/provider status."
  end

  defp provider_error_reply({:provider_transport_error, %{kind: :transport_closed} = error}) do
    "#{provider_label(error)} provider closed the connection before returning a response. Retry, " <>
      "or reduce request size/effort if it persists."
  end

  defp provider_error_reply({:provider_transport_error, %{kind: kind} = error})
       when kind in [:proxy_unreachable, :proxy_refused] do
    "#{provider_label(error)} could not be reached through the configured proxy: " <>
      "#{Egress.describe_failure(Map.get(error, :reason))}. " <>
      "Check the proxy and the [fermix_core.network] settings."
  end

  defp provider_error_reply({:provider_transport_error, error}) when is_map(error) do
    "#{provider_label(error)} provider transport failed: #{inspect(Map.get(error, :reason))}."
  end

  defp provider_error_reply(_reason), do: nil

  defp provider_label(error) when is_map(error) do
    error
    |> Map.get(:provider, :provider)
    |> ProviderError.provider_label()
  end

  defp provider_message(%{message: message}) when is_binary(message) and message != "" do
    message
  end

  defp provider_message(_error), do: "Check provider logs and retry."

  defp persist_user_message(conversation_key, msg, state, voice_call) do
    ConversationStore.add_message(
      conversation_key,
      "user",
      msg.content,
      server: state.conversation_store,
      sender: msg.sender,
      agent_id: state.memory_agent_id,
      owner_id: state.memory_owner_id,
      metadata:
        msg
        |> user_message_metadata(voice_call)
        |> mark_continuation(msg)
        |> mark_phone_call_result(msg)
    )
  end

  # A follow-up turn's message is a finished coding run's notice, the vendor
  # CLI's text: stored as the run's (`harness_continuation`) on every such turn,
  # one re-run after the owner's `/confirm` included (its metadata carries only
  # the chain's depth and run), so the memory review never reads it as the
  # owner's words.
  defp mark_continuation(metadata, msg) do
    if harness_continuation_depth(msg) > 0,
      do: Map.put(metadata || %{}, :harness_continuation, true),
      else: metadata
  end

  # A phone call's report is stored with a flag of its own besides
  # (`phone_call_result: true`, in place of the call's id the notice carried
  # in), so the owner's message that answers it can tell from history
  # (`answers_call_report?/1`). Only a continuation is a call's report
  # (`phone_call_result/1`), so `mark_continuation/2` has made the metadata a map.
  defp mark_phone_call_result(metadata, msg) do
    if phone_call_result(msg),
      do: Map.put(metadata, :phone_call_result, true),
      else: metadata
  end

  # A Live hand-off's request is stored as what it is (M56 §4.1, D10): asked
  # aloud and possibly misheard, on the call its UUID names, so the memory
  # review never reads it while history and compaction do. The trusted
  # `voice_call` map is the turn's context, not the message's: it carries the
  # store, the routing ids, the 1 KB backend addendum and a key tuple JSON
  # cannot hold, so it is never stored.
  defp user_message_metadata(msg, {:ok, %{call_uuid: call_uuid}}) do
    msg.metadata
    |> Map.delete(:voice_call)
    |> Map.merge(%{spoken: true, call_uuid: call_uuid})
  end

  # What a guest says is marked as theirs where it is stored, so the memory
  # review — which reads a conversation's user messages — never distils it into
  # the owner's memory, in a shared chat included.
  defp user_message_metadata(msg, :none) do
    metadata = Map.get(msg, :metadata)

    case profile_trust(Map.get(msg, :source_trust)) do
      :guest -> Map.put(metadata || %{}, :guest, true)
      :operator -> metadata
    end
  end

  defp monotonic_ms, do: System.monotonic_time(:millisecond)

  defp build_loop_runtime(state, messages, context, opts) do
    base =
      [
        messages: messages,
        context: context,
        capability_registry: state.capability_registry,
        max_iterations: IterationLimits.interactive()
      ]
      |> maybe_put_trust(Keyword.get(opts, :source_trust))
      |> maybe_put_capabilities(Keyword.get(opts, :capabilities))
      |> maybe_put_dispatchable(Keyword.get(opts, :dispatchable_capabilities))
      |> maybe_put_stream_callback(Keyword.get(opts, :stream_callback))
      |> maybe_put_activity_callback(Keyword.get(opts, :activity_callback))

    case resolve_loop_adapter(state) do
      {:adapter, mod, opts} ->
        base
        |> Keyword.put(:adapter, mod)
        |> Keyword.put(:adapter_opts, opts)

      {:routes, routes} ->
        Keyword.put(base, :routes, routes)
    end
  end

  # The compaction route chain mirrors the loop's resolution; commit/3
  # recomputes it (cheap) so run/3 needn't thread it through its return value.
  # Returns {adapter_or_nil, routes} — one shape downstream.
  defp compaction_target(state) do
    case resolve_loop_adapter(state) do
      {:adapter, mod, opts} -> {mod, [{direct_adapter_route_key(state, opts), opts}]}
      {:routes, routes} -> {nil, routes}
    end
  end

  defp maybe_put_trust(opts, nil), do: opts
  defp maybe_put_trust(opts, trust) when is_atom(trust), do: Keyword.put(opts, :trust, trust)

  defp maybe_put_capabilities(opts, nil), do: opts

  defp maybe_put_capabilities(opts, capabilities) when is_list(capabilities),
    do: Keyword.put(opts, :capabilities, capabilities)

  defp maybe_put_dispatchable(opts, nil), do: opts

  defp maybe_put_dispatchable(opts, capabilities) when is_list(capabilities),
    do: Keyword.put(opts, :dispatchable_capabilities, capabilities)

  defp maybe_put_stream_callback(opts, nil), do: opts

  defp maybe_put_stream_callback(opts, callback) when is_function(callback, 1),
    do: Keyword.put(opts, :stream_callback, callback)

  defp maybe_put_activity_callback(opts, nil), do: opts

  defp maybe_put_activity_callback(opts, callback) when is_function(callback, 1),
    do: Keyword.put(opts, :activity_callback, callback)

  defp resolve_loop_adapter(state) do
    cond do
      state.adapter ->
        {:adapter, state.adapter, state.adapter_opts}

      adapter_capable?(state.provider) ->
        # Test wiring: a provider that also implements the Adapter
        # behaviour can stand in as the adapter without separate plumbing.
        {:adapter, state.provider, Keyword.put(state.adapter_opts, :model, "mock-model")}

      true ->
        {:routes, state_routes(state)}
    end
  end

  # MainAgent snapshots Selection.ordered_routes at boot. When the snapshot
  # is unavailable (boot logged a config error, e.g. multiple primaries),
  # resolve per turn so the clear error raises loudly on the turn path.
  defp state_routes(state) do
    case Map.get(state, :ordered_routes) do
      [_ | _] = routes ->
        routes

      _missing ->
        {route_key, adapter_opts} = RouteResolver.resolve!(state.adapter_overrides)
        [{route_key, adapter_opts}]
    end
  end

  defp adapter_capable?(nil), do: false

  defp adapter_capable?(mod) when is_atom(mod) do
    Code.ensure_loaded?(mod) and function_exported?(mod, :chat, 3)
  end

  # `subject` is the conversation and the turn its compaction is told under
  # (`CompactionTelemetry.subject/3`), from here down to each pass.
  defp maybe_preflight_auto_compact(subject, state, %{messages: history} = snapshot) do
    config = Application.get_env(:fermix_core, :compaction, [])

    cond do
      not CompactionConfig.enabled?(config) ->
        {history, :ok}

      auto_compaction_in_backoff?(subject.conversation_key, state) ->
        CompactionTelemetry.auto_skipped(subject, :failure_backoff)
        {history, :ok}

      true ->
        preflight_auto_compact_now(subject, state, snapshot, config)
    end
  end

  # Gate the preflight compaction on the REAL provider-reported context_tokens
  # carried from the prior turn (turn_state.last_context_tokens, set at
  # checkout; carry_context_tokens/3 says what each turn leaves), so preflight
  # behaves identically to the post-delivery gate. A 0 means no prior
  # measurement exists (cold/first turn, first turn after a daemon restart, or
  # the prior turn reported no usage or its commit compacted the history):
  # skip cleanly — there is NO byte-estimate fallback on the trigger path.
  # Post-delivery catches an over-budget turn that commits; one the provider
  # refuses for context length commits nothing, but leaves the window, so the
  # next turn's check here compacts.
  defp preflight_auto_compact_now(
         subject,
         state,
         %{messages: history} = snapshot,
         config
       ) do
    context_tokens = Map.get(state, :last_context_tokens, 0)

    if context_tokens <= 0 do
      CompactionTelemetry.auto_skipped(subject, :no_prior_measurement)
      {history, :ok}
    else
      preflight_compact_if_over_threshold(
        subject,
        state,
        snapshot,
        config,
        context_tokens
      )
    end
  end

  defp preflight_compact_if_over_threshold(
         subject,
         state,
         %{messages: history} = snapshot,
         config,
         context_tokens
       ) do
    {_adapter, [{lead_key, _lead_opts} | _rest]} = target = compaction_target(state)
    threshold = CompactionConfig.threshold(config)

    if context_tokens >=
         ModelCatalog.compact_at_tokens_for(lead_key.provider, lead_key.model, threshold) do
      compact_preflight_history(subject, snapshot, state, target, config)
    else
      CompactionTelemetry.auto_skipped(subject, :under_threshold)
      {history, :ok}
    end
  end

  defp compact_preflight_history(
         subject,
         %{messages: history} = snapshot,
         state,
         target,
         config
       ) do
    result = run_auto_compaction(subject, snapshot, target, config, state)

    case result do
      :compacted -> reload_compacted_history(subject, state, history)
      _other -> {history, :ok}
    end
  end

  defp reload_compacted_history(subject, state, fallback_history) do
    case conversation_history(subject.conversation_key, state) do
      {:ok, %{messages: history}} ->
        {history, :compacted}

      {:error, reason} ->
        CompactionTelemetry.auto_skipped(subject, reason)
        {fallback_history, :ok}
    end
  end

  # A Live hand-off's reply route is its spoken result (M56 §4.1): the notice
  # would be spoken as the answer, and the real answer then dropped as late. The
  # trusted voice context decides, the gate a forged map never clears.
  defp maybe_notify_preflight_compacted(:compacted, _deliver, {:ok, _voice_call}), do: :ok

  defp maybe_notify_preflight_compacted(:compacted, deliver, :none)
       when is_function(deliver, 1) do
    case deliver.(
           {:text, "Trimmed older conversation history to stay within the context window."}
         ) do
      {:error, reason} ->
        Logger.error("preflight compaction notice delivery failed: #{inspect(reason)}")

      _delivered ->
        :ok
    end
  end

  defp maybe_notify_preflight_compacted(_status, _deliver, _voice_call), do: :ok

  defp maybe_auto_compact(subject, state, compaction_target, context_tokens) do
    config = Application.get_env(:fermix_core, :compaction, [])

    cond do
      not CompactionConfig.enabled?(config) ->
        :ok

      auto_compaction_in_backoff?(subject.conversation_key, state) ->
        CompactionTelemetry.auto_skipped(subject, :failure_backoff)

      true ->
        maybe_auto_compact_now(subject, state, compaction_target, config, context_tokens)
    end
  end

  # Trigger on the REAL prompt-token count the provider reported for this turn
  # (peak across loop iterations) — it already includes the system prompt, tool
  # schemas, memory, and full history, so it is the true "context usage" and is
  # provider/model-agnostic. A 0 here means the turn made no provider call
  # (e.g. an all-cached/error path); treat that as "nothing to measure".
  defp maybe_auto_compact_now(_key, _state, _target, _config, context_tokens)
       when context_tokens <= 0 do
    :ok
  end

  defp maybe_auto_compact_now(subject, state, compaction_target, config, context_tokens) do
    {_adapter, [{lead_key, _lead_opts} | _rest]} = compaction_target
    threshold = CompactionConfig.threshold(config)

    if context_tokens >=
         ModelCatalog.compact_at_tokens_for(lead_key.provider, lead_key.model, threshold) do
      compact_when_over_threshold(subject, state, compaction_target, config)
    else
      CompactionTelemetry.auto_skipped(subject, :under_threshold)
    end
  end

  defp compact_when_over_threshold(subject, state, target, config) do
    with {:ok, snapshot} <- conversation_history(subject.conversation_key, state) do
      run_auto_compaction(subject, snapshot, target, config, state)
    else
      {:error, reason} -> CompactionTelemetry.auto_skipped(subject, reason)
    end
  end

  # Summaries don't need the agent's full reasoning effort. Override the
  # compaction route's effort with the configured compaction effort (default
  # :medium) so a high-effort agent (e.g. xhigh) doesn't pay xhigh prices for a
  # mechanical summary. The agent's own turns are unaffected.
  defp compaction_adapter_opts(adapter_opts, config) do
    Keyword.put(adapter_opts, :reasoning_effort, CompactionConfig.reasoning_effort(config))
  end

  # A snapshot: the history and the version a compaction of it commits over.
  defp conversation_history(conversation_key, state) do
    {:ok,
     ConversationStore.get_history_snapshot(conversation_key, server: state.conversation_store)}
  catch
    :exit, reason -> {:error, {:conversation_history_unavailable, reason}}
  end

  defp direct_adapter_route_key(state, adapter_opts) do
    %{
      provider: :mock,
      model: Keyword.get(adapter_opts, :model, Keyword.get(state.adapter_opts, :model, "mock")),
      auth_mode: :api_key,
      base_url: "mock://"
    }
  end

  # One compaction request runs passes (`Compactor`): each a compaction of a
  # snapshot of its own, made on the checkpoint the pass before it committed,
  # repeated while a committed pass says more remains, up to
  # `Compactor.max_passes/0`. The first leaves a history within its budget as
  # it is; each after it is forced, since the turns the pass before left for
  # it may be within the budget. A pass refused as stale, or whose summary
  # fails, ends the request: what the passes before it committed stays, and
  # the next request continues from there. `:compacted` once a pass
  # committed, `:ok` when none did.
  defp run_auto_compaction(subject, snapshot, target, config, state),
    do: compaction_passes(subject, snapshot, {target, config, state}, 1)

  defp compaction_passes(subject, snapshot, run, pass) do
    case compaction_pass(subject, snapshot, run, pass) do
      {:compacted, true} -> next_compaction_pass(subject, run, pass + 1)
      {:compacted, false} -> :compacted
      :ok -> :ok
    end
  end

  # At the bound the request stops with what its passes committed, as a
  # compaction that could not make the history fit goes on, and says so.
  defp next_compaction_pass(subject, run, pass) do
    if pass > Compactor.max_passes() do
      Logger.warning(
        "auto-compaction of #{inspect(subject.conversation_key)} stopped after " <>
          "#{Compactor.max_passes()} passes with turns left unsummarized; a later " <>
          "compaction takes them"
      )
    else
      _next = compact_new_snapshot(subject, run, pass)
    end

    :compacted
  end

  # The next pass reads a snapshot of its own, whose prior is the checkpoint
  # the pass before committed.
  defp compact_new_snapshot(subject, {_target, _config, state} = run, pass) do
    case conversation_history(subject.conversation_key, state) do
      {:ok, snapshot} -> compaction_passes(subject, snapshot, run, pass)
      {:error, reason} -> CompactionTelemetry.auto_skipped(subject, reason)
    end
  end

  # Compaction failover runs through the same shared executor as the agent
  # loop's initial chat — no second retry loop. Compactor itself stays
  # single-route; the chain lives here, and runs for each pass.
  defp compaction_pass(subject, snapshot, {{adapter, routes}, config, state}, pass) do
    # Strict taint (MILESTONE_32 §13.6): mask any activity-derived assistant turn
    # before it is summarized on an ungranted-remote compaction chain. Both the
    # preflight and post-delivery compaction paths funnel through here.
    history = Taint.mask_for_chain(snapshot.messages, routes, history_gate_opts(state))
    before_tokens = Compactor.estimate_tokens(history)

    attempt =
      compaction_attempt(
        %{snapshot | messages: history},
        %{adapter: adapter, config: config, force?: pass > 1},
        subject.conversation_key,
        state
      )

    {compaction_result, duration_us} =
      Telemetry.timed_us(fn ->
        routes
        |> compaction_routes(before_tokens)
        |> Failover.run_chain(attempt, telemetry: %{agent: "main", surface: :compaction})
      end)

    case compaction_result do
      {:ok, {%{compacted?: true} = compacted, route_key}} ->
        commit_compacted_history(
          subject,
          state,
          %{
            messages: compacted.messages,
            version: snapshot.version,
            checkpoint: compacted.checkpoint,
            pass: pass,
            more?: compacted.more?
          },
          route_key,
          {before_tokens, duration_us}
        )

      {:ok, {%{compacted?: false}, _route_key}} ->
        CompactionTelemetry.auto_skipped(subject, :nothing_to_compact)

      {:error, reason} ->
        Logger.error("auto-compaction failed: #{inspect(reason)}")
        CompactionTelemetry.auto_skipped(subject, reason)
        record_auto_compaction_failure(state, subject.conversation_key)
    end
  end

  # The snapshot's history and its latest checkpoint, the prior the summary
  # is made on: a compaction reads nothing else.
  defp compaction_attempt(
         snapshot,
         %{adapter: adapter, config: config} = pass,
         conversation_key,
         state
       ) do
    fn {route_key, adapter_opts} ->
      # Route opts may carry a pre-bound :adapter (the same seam as
      # AgentLoop.bind_route); it is never re-resolved via for_route.
      {route_adapter, adapter_opts} = Keyword.pop(adapter_opts, :adapter)

      result =
        Compactor.compact(snapshot.messages,
          enabled: true,
          force: pass.force?,
          token_budget:
            trunc(0.5 * ModelCatalog.context_budget_for(route_key.provider, route_key.model)),
          route: {route_key, compaction_adapter_opts(adapter_opts, config)},
          adapter: adapter || route_adapter,
          prior: snapshot.checkpoint,
          context: compaction_context(conversation_key, state)
        )

      # Unwrap Compactor's tag so the shared executor classifies (and
      # emits failover telemetry for) the real provider reason.
      case result do
        {:ok, compacted} -> {:ok, {compacted, route_key}}
        {:error, {:compaction_failed, reason}} -> {:error, reason}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # Skip-not-clamp (§7): the lead route triggered compaction and always
  # stays; a fallback whose context window cannot fit the summarization
  # prompt is excluded rather than shrinking the lead budget.
  defp compaction_routes([lead | rest], prompt_tokens) do
    [
      lead
      | Enum.filter(rest, fn {route_key, _opts} ->
          ModelCatalog.context_window_for(route_key.provider, route_key.model) >= prompt_tokens
        end)
    ]
  end

  # A compaction replaces exactly the history it read, as `/compact` does: a
  # message written meanwhile (outside the turn, M106 §5.8) makes its read
  # stale, and a stale compaction is never committed, its checkpoint included.
  # It is dropped and said, with no retry and no failure backoff; the next
  # reply's check reads afresh and compacts again. A committed pass answers
  # whether more remains.
  defp commit_compacted_history(subject, state, compacted, route_key, timing) do
    case ConversationStore.replace_history(subject.conversation_key, compacted.messages,
           server: state.conversation_store,
           agent_id: state.memory_agent_id,
           owner_id: state.memory_owner_id,
           expected_version: compacted.version,
           checkpoint: compacted.checkpoint
         ) do
      :ok ->
        compacted_history_committed(subject, state, compacted, route_key, timing)

      {:error, :stale_history} ->
        Logger.warning(
          "auto-compaction was not committed for #{inspect(subject.conversation_key)}: the " <>
            "conversation changed while it ran; the next reply's check compacts it again"
        )

        CompactionTelemetry.auto_skipped(subject, :stale_history)
    end
  end

  # Each committed pass is said, with which pass of the request it was, the
  # most one request makes, and whether more remains after it.
  defp compacted_history_committed(subject, state, compacted, route_key, timing) do
    {before_tokens, duration_us} = timing

    CompactionTelemetry.auto(
      subject,
      %{
        pass: compacted.pass,
        more?: compacted.more?,
        before_tokens: before_tokens,
        after_tokens: Compactor.estimate_tokens(compacted.messages),
        duration_us: duration_us
      },
      route_key
    )

    # Compaction is a context-refresh point: drop the cached runtime context
    # so the next turn rebuilds it (bootstrap + USER.md/MEMORY.md + tools),
    # picking up any memory the reviewer wrote during this conversation.
    invalidate_runtime_context(state)
    clear_auto_compaction_failure(state, subject.conversation_key)
    {:compacted, compacted.more?}
  end

  defp compaction_context(conversation_key, state) do
    %{
      conversation_key: conversation_key,
      memory_agent_id: state.memory_agent_id,
      memory_owner_id: state.memory_owner_id
    }
  end

  defp auto_compaction_in_backoff?(conversation_key, state) do
    case state |> Map.get(:compaction_failures, %{}) |> Map.get(conversation_key) do
      failed_at when is_integer(failed_at) ->
        monotonic_ms() - failed_at < @auto_compaction_failure_backoff_ms

      _no_failure ->
        false
    end
  end

  defp record_auto_compaction_failure(%{main_agent_server: nil}, _conversation_key), do: :ok

  defp record_auto_compaction_failure(state, _conversation_key)
       when not is_map_key(state, :main_agent_server), do: :ok

  defp record_auto_compaction_failure(state, conversation_key) do
    GenServer.call(
      state.main_agent_server,
      {:record_auto_compaction_failure, conversation_key, monotonic_ms()}
    )

    :ok
  end

  defp clear_auto_compaction_failure(%{main_agent_server: nil}, _conversation_key), do: :ok

  defp clear_auto_compaction_failure(state, _conversation_key)
       when not is_map_key(state, :main_agent_server), do: :ok

  defp clear_auto_compaction_failure(state, conversation_key) do
    GenServer.cast(state.main_agent_server, {:clear_auto_compaction_failure, conversation_key})
    :ok
  end

  # The NEXT turn's preflight gate reads what the conversation's most recent
  # turn measured of its history, which replaces whatever an earlier turn left:
  #
  #   * A committed turn leaves its own peak (the same real measure as the
  #     post-delivery gate), or 0 (no measurement) when the provider reported
  #     none or its commit compacted the history, which the peak no longer
  #     describes.
  #   * A turn the provider refused for context length
  #     (`refused_for_context_length?/1`) commits nothing, though its user
  #     message stays in the history. What was refused can be more than the
  #     history holds (an attachment, this turn's tool output), so the turn
  #     leaves the window of the route the preflight gate judges by: the next
  #     turn's gate then checks the history before it replies, and compacts it
  #     when it is over half the budget by estimate.
  #   * Any other outcome leaves the value as it was: a run that succeeded is
  #     carried at its commit, and a failure that is not the history's size
  #     (`:context_overflow_after_compaction`, `{:context_recovery_failed, _}`,
  #     any other error) measured nothing compacting the history would change.
  #
  # Best-effort, a cast as clear_auto_compaction_failure is: it waits on
  # nothing, and a missing/restarting MainAgent must not crash the turn.
  defp carry_context_tokens(%{main_agent_server: nil}, _conversation_key, _outcome), do: :ok

  defp carry_context_tokens(state, _conversation_key, _outcome)
       when not is_map_key(state, :main_agent_server),
       do: :ok

  defp carry_context_tokens(state, conversation_key, {:committed, :ok, tokens}) do
    MainAgent.record_context_tokens(state.main_agent_server, conversation_key, tokens)
  end

  defp carry_context_tokens(state, conversation_key, {:committed, :compacted, _tokens}) do
    MainAgent.record_context_tokens(state.main_agent_server, conversation_key, 0)
  end

  defp carry_context_tokens(state, conversation_key, {:error, reason}) do
    if refused_for_context_length?(reason) do
      {_adapter, [{lead_key, _lead_opts} | _rest]} = compaction_target(state)
      window = ModelCatalog.context_window_for(lead_key.provider, lead_key.model)
      MainAgent.record_context_tokens(state.main_agent_server, conversation_key, window)
    else
      :ok
    end
  end

  defp carry_context_tokens(_state, _conversation_key, {:ok, _response, _tokens}), do: :ok

  # The refusal the owner is told of (`reply_for/2`): the turn's own reason,
  # or the last route's when the chain failed over before it was refused.
  defp refused_for_context_length?({:all_routes_failed, [{_provider, _reason} | _rest] = tried}) do
    {_last_provider, last_reason} = List.last(tried)
    context_length_error?(last_reason)
  end

  defp refused_for_context_length?(reason), do: context_length_error?(reason)

  # Best-effort: a missing/restarting MainAgent must not crash the commit (which
  # runs after the reply is already delivered). The next checkout rebuilds the
  # context regardless, so a failed invalidation only costs a stale-cache turn.
  defp invalidate_runtime_context(%{main_agent_server: server}) when not is_nil(server) do
    MainAgent.invalidate_runtime_context(server, :compaction)
    :ok
  catch
    :exit, _reason -> :ok
  end

  defp invalidate_runtime_context(_state), do: :ok

  # The prompt profile follows the turn's harness surface as well as its trust: a
  # turn whose coding run could not report back advertises no harness tool, so it
  # must not be handed a catalog section that steers repository work at one (M28
  # lesson — prose and wire move together). `advertise_context` is the SAME input
  # each harness tool's `advertise?/1` reads, so the two cannot drift.
  defp profile_for_trust(ctx, trust, registry, advertise_context) do
    RuntimeContext.profile_for(ctx, profile_trust(trust), registry,
      harness_tools?: HarnessSupport.harness_deliverable?(advertise_context)
    )
  end

  # The turn that reports a finished phone call can only write its reply (M94
  # D23, the owner's rule): what its message frames is what the person called
  # said, and whatever Fermix did next would be done on their word. So it runs
  # on the reply-only profile, whatever its trust: no capability is offered or
  # can be dispatched, and the prompt says so. What should happen next is the
  # owner's own new request, in their next message, which is their turn.
  defp profile_for_turn(_ctx, trust, _registry, _advertise_context, _voice_call, call_id)
       when is_binary(call_id) do
    RuntimeContext.reply_only_profile(profile_trust(trust))
  end

  # The voice capability boundary (M41 §5.1): a Live delegation runs on the
  # operator surface minus `VoiceCall.excluded_categories/1` for its call's
  # mode — the SAME list `LivePrompt` advertises to the voice model, so prose
  # and wire move together (the M28 lesson). One seam: a voice turn takes this
  # profile, every other turn takes today's cached one, unchanged.
  #
  # Built per delegation rather than added to the per-epoch cache on purpose.
  # A fourth cached variant would cost every install a build it never uses, and
  # this one is a registry read plus string assembly (the expensive half — the
  # file-backed prompt base — stays cached and is reused from `ctx`), against a
  # delegation that is seconds of speech away from the next one.
  defp profile_for_turn(ctx, trust, registry, _advertise_context, {:ok, voice_call}, nil) do
    RuntimeContext.build_profile(profile_trust(trust), ctx.available_skills, registry,
      excluded_categories: VoiceCall.excluded_categories(voice_call.conversation)
    )
  end

  defp profile_for_turn(ctx, trust, registry, advertise_context, :none, nil) do
    profile_for_trust(ctx, trust, registry, advertise_context)
  end

  defp profile_trust(:operator), do: :operator

  # nil trust = least privilege (matches CapabilityRegistry.resolve_policy/2).
  defp profile_trust(_trust), do: :guest

  defp emit_prompt_context_telemetry(agent_id, messages, accounting, cache_status) do
    :telemetry.execute(
      [:fermix, :agent, :prompt_context],
      %{
        duration_us: 0,
        message_count: length(messages),
        message_bytes: messages_bytes(messages),
        part_count: length(accounting)
      },
      %{agent: agent_id, cache: cache_status}
    )
  end

  defp emit_runtime_context_cache_telemetry(state, cache_status, profile) do
    :telemetry.execute(
      [:fermix, :runtime_context, :cache],
      %{count: 1},
      %{
        agent: state.memory_agent_id,
        result: cache_status,
        trust: profile.trust
      }
    )
  end

  defp emit_history_telemetry(msg, conversation_key, history, duration_us) do
    :telemetry.execute(
      [:fermix, :agent, :history],
      %{
        duration_us: duration_us,
        message_count: length(history),
        message_bytes: messages_bytes(history)
      },
      %{
        agent: "main",
        channel: msg.channel,
        chat_id: msg.chat_id,
        conversation_key: inspect(conversation_key)
      }
    )
  end

  defp emit_loop_runtime_telemetry(msg, conversation_key, source_trust, duration_us) do
    :telemetry.execute(
      [:fermix, :agent, :loop_runtime],
      %{duration_us: duration_us},
      %{
        agent: "main",
        channel: msg.channel,
        chat_id: msg.chat_id,
        conversation_key: inspect(conversation_key),
        trust: source_trust
      }
    )
  end

  defp messages_bytes(messages) do
    Enum.reduce(messages, 0, fn message, total ->
      total +
        byte_size(to_string(Map.get(message, :content) || Map.get(message, "content") || ""))
    end)
  end

  defp memory_review?(msg, turn_state) do
    Map.get(turn_state, :memory_review?, true) and
      profile_trust(Map.get(msg, :source_trust)) == :operator
  end

  defp maybe_start_memory_review(msg, state) do
    opts =
      [
        provider: state.provider,
        agent_id: state.memory_agent_id,
        owner_id: state.memory_owner_id,
        conversation_key: ConversationKey.from(msg),
        source_trust: Map.get(msg, :source_trust),
        repo: state.memory_repo,
        task_supervisor: state.task_supervisor,
        main_agent_server: state.main_agent_server,
        review_interval_hours: state.review_interval_hours,
        review_max_messages: state.review_max_messages,
        review_input_token_budget: state.review_input_token_budget,
        review_failure_backoff_ms: state.review_failure_backoff_ms
      ]
      |> add_reviewer_route(state)

    {result, duration_us} =
      Telemetry.timed_us(fn ->
        state.memory_reviewer.start_background(opts)
      end)

    emit_review_dispatch_telemetry(msg, result, duration_us)
    result
  end

  defp emit_review_dispatch_telemetry(msg, result, duration_us) do
    :telemetry.execute(
      [:fermix, :memory, :review_dispatch],
      %{duration_us: duration_us},
      %{
        agent: "main",
        channel: msg.channel,
        chat_id: msg.chat_id,
        status: dispatch_status(result)
      }
    )
  end

  defp dispatch_status(:ok), do: :ok
  defp dispatch_status({:error, _reason}), do: :error
  defp dispatch_status(_other), do: :ok

  defp add_reviewer_route(opts, %{adapter: adapter, adapter_opts: adapter_opts})
       when not is_nil(adapter) do
    opts
    |> Keyword.put(:adapter, adapter)
    |> Keyword.put(:adapter_opts, adapter_opts)
  end

  defp add_reviewer_route(opts, state) do
    case resolve_loop_adapter(state) do
      {:routes, routes} ->
        Keyword.put(opts, :routes, routes)

      {:adapter, mod, adapter_opts} ->
        opts
        |> Keyword.put(:adapter, mod)
        |> Keyword.put(:adapter_opts, adapter_opts)
    end
  end
end
