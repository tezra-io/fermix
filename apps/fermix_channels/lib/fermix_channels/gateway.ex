defmodule FermixChannels.Gateway do
  @moduledoc """
  The gateway ingress facade: `ingest/2` is the single production entry point
  for inbound channel messages.

  It normalizes each message, authorizes it (dropping denied senders before
  any attachment is fetched), runs the attachment pipeline (which transcribes
  audio), dispatches slash commands (never on a device-role engine, whose turn
  checkout refuses them as any message), and otherwise
  hands the turn to the queue via the agent delivery seam (building an outbound
  `reply_fn` so core replies without knowing the channel). Channel transports
  (pollers, webhooks, CLI) all route through here; `FermixChannels.Dispatcher`
  is a thin compatibility alias.

  ## Delivery is at most once

  A chat transport takes a message from its provider, and acknowledges it
  where the provider expects that, before the message is in its conversation.
  From then on the message is delivered at most once. Until its own turn
  starts and `FermixCore.Agents.TurnRunner` writes it to the conversation's
  history, the message exists only in memory, wherever the hand-off has
  carried it: the transport's own process, an album buffer (Telegram,
  WhatsApp), `ingest/2` while its attachments are fetched and transcribed,
  `Gateway.Queue` behind the conversation's running turn. An engine that
  crashes or is stopped in that window loses the message, as does a crash of
  the process holding it: no start replays it, the sender gets no reply and
  has to send it again. A hand-off that fails after the acknowledgement is
  logged and not retried.

  A provider's redelivery is not a backstop. A provider sends a message again
  only while it holds no acknowledgement for it, and a transport that records
  ids (`Gateway.Idempotency`) records a message's id before the hand-off and
  before the acknowledgement, so the copy of a message recorded and then lost
  is dropped as a duplicate. With memory turned off the ids live in the
  running engine only, and after a restart a copy runs as new, whether or not
  the first was answered.

  The limit is accepted. `Gateway.AlbumBuffer`'s debounce window is one
  instance of it.

  Per transport: its acknowledgement, whether the provider sends again, and
  what a second copy meets.

    * **Telegram** (`Channels.Telegram.Poller`): the next `getUpdates` call,
      whose offset passes the updates taken. Telegram sends an update again
      when the poller stops before that call; an update handed off by then
      has its id recorded, so its copy is skipped as already recorded.
    * **WhatsApp** (`POST /webhook/whatsapp`): the HTTP 200, answered once
      each new message id is recorded and the messages are given to a task,
      which passes them to WhatsApp's album buffer. Meta sends a request again
      only when it did not get the 200; a message whose id is recorded is
      dropped as a duplicate, and that request is answered 200 as well.
    * **Slack**: over the Events API (`POST /webhook/slack`) the HTTP 200,
      and over Socket Mode (`Channels.Slack.SocketMode`) the envelope's
      `envelope_id` written back on the socket, each sent once
      `Gateway.WebhookIngress` has recorded the event's id and started its
      task. Slack sends an event again only when it did not get that
      acknowledgement; a copy whose id is recorded is dropped as a duplicate
      and acknowledged.
    * **Discord** (`Channels.Discord.Gateway`): no message is acknowledged.
      The socket keeps the sequence number of the last event it received,
      moved before the event is handed on, and names it when it resumes a
      dropped connection, so Discord replays only what the socket never
      received. After an engine restart the socket identifies as a new
      session and Discord replays nothing to it. No id is recorded: a second
      copy would run as a second turn.
    * **Signal** (`Channels.Signal.Listener`): none of Fermix's own. Each poll
      runs `signal-cli receive` to its end, and signal-cli has taken the
      messages from Signal by the time the listener reads its output. Signal
      does not send them again, and no id is recorded.
    * **iMessage** (`Channels.IMessage.Listener`): its own cursor file, moved
      past a row once the row is settled, which for an admitted row is after
      `ingest/2` answered `:ok`: after the hand-off to the queue, and still
      before the turn. Messages keeps every row and a restart replays, within
      its bounds, the rows after the cursor; a row's guid is recorded before
      its hand-off, so a replayed row that was handed off is settled as a
      duplicate.
    * **The Mac app's chat and the phone** (`Companion.Requests`): `accepted`,
      sent once the request is stored under its `client_msg_id`, so the limit
      takes another form here. A restart runs a stored request that had not
      started; one that had is not run again but ended
      (`uncertain_after_restart`, or `cancelled` when it carried a cancel),
      and a resend of its id is told that ending.
    * **ACP and the CLI** acknowledge nothing ahead of the answer: whoever
      asked is still waiting on it when the engine stops. **A Live call's
      hand-offs** (`Voice.Bridge`) come from the engine's own Live session, in
      process, and a stop ends the call itself. No provider stands behind any
      of the three to send anything again.
  """

  require Logger

  alias FermixChannels.Gateway.Attachments
  alias FermixChannels.Gateway.Authorizer
  alias FermixChannels.Gateway.ChannelRegistry
  alias FermixChannels.Gateway.Commands
  alias FermixChannels.Gateway.Delivery
  alias FermixChannels.Gateway.DraftStream
  alias FermixChannels.Gateway.Message
  alias FermixChannels.Gateway.OwnerInboxApproval
  alias FermixChannels.Gateway.ReplyContext
  alias FermixChannels.Gateway.Source
  alias FermixCore.Agents.ConversationKey
  alias FermixCore.Attachments.Manifest
  alias FermixCore.Capabilities.UntrustedContent
  alias FermixCore.Home.Role
  alias FermixCore.Memory.Config
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Telemetry

  @doc """
  Ingest inbound messages. A coding-run chain's metadata
  (`harness_continuation`, `harness_continuation_depth`, `harness_run_id`), a
  phone call result's marker (`phone_call_result`) and a resumed request's
  identity (`request_id`) are dropped from every message unless the
  `keep_chain_metadata` option is set, which only the continuation dispatcher
  and the grant resume do, as `name_conversation/2` names the conversation
  whatever a message arrived with.
  """
  @spec ingest([Message.t() | map()], keyword()) :: :ok | {:error, term()}
  def ingest(messages, opts) when is_list(messages) do
    channel = Keyword.fetch!(opts, :channel)
    deps = ingest_deps(opts)

    Enum.reduce_while(messages, :ok, fn message, :ok ->
      case dispatch_message(channel, message, deps) do
        :ok ->
          {:cont, :ok}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
  end

  @doc """
  The conversation `message` runs in, named by the steps `ingest/2` takes before
  the queue keys it: normalize, name the conversation (a channel whose turns
  join another transport's answers it), then `ConversationKey.from/1`, threads
  included. Work ordered by conversation before ingest (`Gateway.AlbumBuffer`'s
  lanes) and the queue therefore agree. A message that does not normalize has
  no conversation: `{:error, {:invalid_message, field}}`, as `ingest/2` rejects
  it. Emits no telemetry: `ingest/2` counts the normalize once.

  The one input it cannot see is the trust authorization grants later, which
  only a Live hand-off on the `voice` channel reads
  (`FermixCore.Agents.VoiceCall`); every other channel's message is keyed the
  same before ingest and after.
  """
  @spec conversation_key(module(), Message.t() | map()) ::
          {:ok, ConversationKey.t()} | {:error, {:invalid_message, atom()}}
  def conversation_key(channel, message) when is_atom(channel) and is_map(message) do
    with {:ok, normalized} <- normalize_message(message) do
      conversation_of(name_conversation(channel, normalized))
    end
  end

  # A struct a parser built without a channel or a chat names no conversation.
  defp conversation_of(%Message{channel: channel, chat_id: chat_id} = message)
       when is_binary(channel) and is_binary(chat_id),
       do: {:ok, ConversationKey.from(message)}

  defp conversation_of(%Message{channel: channel}) when is_binary(channel),
    do: {:error, {:invalid_message, :chat_id}}

  defp conversation_of(%Message{}), do: {:error, {:invalid_message, :channel}}

  # The ingest dependency context: every collaborator this batch dispatches
  # through, resolved once from `opts` and then read by name at each stage.
  # Threading it as one named value keeps the stages from carrying a positional
  # argument list nobody can read at the call site.
  defp ingest_deps(opts) do
    %{
      agent: Keyword.fetch!(opts, :agent),
      agent_server: Keyword.fetch!(opts, :agent_server),
      transcription_opts: Keyword.get(opts, :transcription, []),
      reply_fn_override: Keyword.get(opts, :reply_fn),
      conversation_store: Keyword.get(opts, :conversation_store, ConversationStore),
      ingress_context: Keyword.get(opts, :ingress_context),
      command_context_opts: command_context_opts(opts),
      ingest_enriched_fn: Keyword.get(opts, :ingest_enriched_fn),
      keep_chain_metadata: Keyword.get(opts, :keep_chain_metadata, false),
      # The role this boot recorded (`:engine_role` its stand-in in a test).
      engine_role: Keyword.get_lazy(opts, :engine_role, &Role.recorded/0)
    }
  end

  defp build_typing_fn(channel, %Message{reply_target: reply_target}) do
    if function_exported?(channel, :start_typing, 1) do
      fn -> channel.start_typing(reply_target) end
    end
  end

  # Reaction capability resolved once per turn (EMOJI_REACTION_ACKS §5.4): the
  # gateway is the only layer holding the channel module, so it flattens the
  # capability to plain data (the allowed emoji set) here and hands that to core.
  # `nil` ⇒ the `react` tool is not advertised; the model just sends a short text
  # ack. Never a runtime react-then-degrade branch — this is the one computed
  # decision (AGENTS.md #12).
  defp build_reaction_spec(channel) do
    if function_exported?(channel, :reaction_capability, 0) do
      reaction_spec_for(channel.reaction_capability())
    end
  end

  defp reaction_spec_for(:any_emoji), do: %{emoji_set: :any}
  defp reaction_spec_for({:restricted, set}) when is_list(set), do: %{emoji_set: set}
  defp reaction_spec_for(:none), do: nil

  # Streaming eligibility (docs/design/CHANNEL_STREAMING.md §5.6): resolved
  # once per turn, HERE — the only layer holding the channel module. Returns a
  # closure spec the queue's turn task drives, or nil (typing-only, today's
  # exact path). Degradation is this one computed decision, never a runtime
  # retry-with-different-mechanism.
  #
  # "draft" needs a draft-capable channel (in-place edits); "block" sends
  # completed chunks as ordinary replies, so every channel qualifies.
  #
  # The `:raw` tier (M29 §8.4) is decided BEFORE the config consult: a machine
  # surface appends exact deltas to its own wire, so the chat-shaped streaming
  # knob does not apply to it. Its spec is a deliberately plain map — the queue
  # matches on it and drives the callback with no DraftStream engine.
  defp build_stream_spec(channel, %Message{} = message, reply_fn) do
    if raw_stream?(channel) do
      %{mode: :raw, callback: channel.build_raw_stream_callback(message)}
    else
      configured_stream_spec(channel, message, reply_fn)
    end
  end

  defp configured_stream_spec(channel, %Message{} = message, reply_fn) do
    case streaming_config(ChannelRegistry.channel_key(message.channel), channel) do
      "draft" ->
        if draft_capable?(channel),
          do:
            DraftStream.build_spec(
              channel,
              message,
              rotation_opts(channel) ++ pacing_opts(channel) ++ seal_opts(channel)
            )

      "block" ->
        DraftStream.build_block_spec(message.channel, fn text -> reply_fn.({:text, text}) end,
          ephemeral_send: build_ephemeral_send(channel, message),
          delete: build_delete_message(channel, message)
        )

      _off ->
        nil
    end
  end

  # The thought-sweep pair (CHANNEL_LONGFORM_PRESENTATION §5): the engine posts
  # 💭 messages silently and deletes them when the answer lands. Resolved here
  # for the same reason as the stream spec itself — the gateway is the one layer
  # holding the channel module. A channel without the callbacks gets nil, and
  # the engine then drops thoughts entirely rather than leaving residue in the
  # chat (decision §9.2).
  defp build_ephemeral_send(channel, %Message{} = message) do
    if function_exported?(channel, :send_ephemeral, 2) do
      fn text -> channel.send_ephemeral(message, text) end
    end
  end

  defp build_delete_message(channel, %Message{} = message) do
    if function_exported?(channel, :delete_message, 2) do
      fn message_id -> channel.delete_message(message, message_id) end
    end
  end

  # Draft rotation (CHANNEL_LONGFORM_PRESENTATION §6): the channel owns both the
  # rendered-length measurer and its card size; the gateway resolves them here
  # into plain data so the engine stays channel-blind. A draft-capable channel
  # without the callback never rotates (its draft freezes at the channel limit).
  defp rotation_opts(channel) do
    if function_exported?(channel, :rotation_spec, 0) do
      %{measure: measure, rotate_at: rotate_at} = channel.rotation_spec()
      [measure: measure, rotate_at: rotate_at]
    else
      []
    end
  end

  # A channel's own draft pacing (D8), resolved here like rotation; without the
  # callback the engine keeps its constants.
  defp pacing_opts(channel) do
    if function_exported?(channel, :draft_pacing, 0),
      do: [pacing: channel.draft_pacing()],
      else: []
  end

  # Whether the channel's seal is the reply's write of record, resolved here
  # like pacing; without the callback the engine seals as an edit and skips a
  # seal the last edit already wrote (design §5.7).
  defp seal_opts(channel) do
    if function_exported?(channel, :seal_persists?, 0),
      do: [seal_persists?: channel.seal_persists?()],
      else: []
  end

  defp raw_stream?(channel) do
    function_exported?(channel, :stream_capability, 0) and
      channel.stream_capability() == :raw
  end

  defp draft_capable?(channel) do
    function_exported?(channel, :stream_capability, 0) and
      channel.stream_capability() == :draft_edit
  end

  # Optional per-turn callbacks (M29 §4), built here for the same reason as
  # typing/reaction/stream: the gateway is the only layer holding the channel
  # module. An unimplemented callback yields nil and the key never appears on
  # the agent message, so core's checks stay one-sided.
  defp build_activity_callback(channel, %Message{} = message) do
    if function_exported?(channel, :build_activity_callback, 1) do
      channel.build_activity_callback(message)
    end
  end

  defp build_turn_result_fn(channel, %Message{} = message) do
    if function_exported?(channel, :build_turn_result, 1) do
      channel.build_turn_result(message)
    end
  end

  defp terminal_error_owner?(channel) do
    function_exported?(channel, :terminal_error_capability, 0) and
      channel.terminal_error_capability() == :turn_result
  end

  # A configured channel streams by default, in the best shape it can render
  # (design §6, decision §9.5): a draft-capable channel gets rotating draft
  # bubbles, every other channel gets block sends (a no-op for non-streaming
  # providers). An unknown or unconfigured channel carries no live turns, so it
  # stays off. Opt out per channel with `streaming = "off"`.
  defp streaming_config(nil, _channel), do: "off"

  defp streaming_config(config_key, channel) when is_atom(config_key) do
    case FermixCore.Config.channel(config_key) do
      {:ok, config} -> Keyword.get(config, :streaming, default_streaming(channel))
      {:error, :not_configured} -> "off"
    end
  end

  defp default_streaming(channel) do
    if draft_capable?(channel), do: "draft", else: "block"
  end

  defp to_agent_message(%Message{} = message), do: Map.from_struct(message)

  @empty_inbound_reply "Your message looks empty — send some text or media I can read."

  # A message the agent cannot act on is answered here and schedules no turn:
  # returning anything other than `:actionable` drops out of the dispatch `with`
  # into the `:replied` branch, so the queue stays free. Provider-agnostic — no
  # LLM is touched. Runs AFTER authorization, so an unauthorized sender is
  # already dropped and never receives either reply.
  #
  #   * attachments came and none is usable (D4): the reply names each one and
  #     its reason — never "looks empty" when something was attached;
  #   * nothing came (no text, no attachment — a poll, a blank): the empty reply.
  defp ensure_actionable(%Message{} = message, reply_fn) when is_function(reply_fn, 1) do
    cond do
      Message.actionable?(message) ->
        :actionable

      Message.unusable_only?(message) ->
        reply_unusable(message, reply_fn)

      true ->
        reply_empty(message, reply_fn)
    end
  end

  defp reply_empty(%Message{} = message, reply_fn) do
    :telemetry.execute(
      [:fermix, :dispatcher, :empty_inbound],
      %{count: 1},
      %{channel: message.channel}
    )

    Logger.info(
      "Dispatcher: empty #{message.channel} message (no text, no attachment); replied without scheduling a turn"
    )

    _ = reply_fn.({:text, @empty_inbound_reply})
    :replied
  end

  defp reply_unusable(%Message{inbound_attachments: attachments} = message, reply_fn) do
    :telemetry.execute(
      [:fermix, :dispatcher, :ingress_failed],
      %{count: 1},
      %{channel: message.channel, reason: :attachments_unusable}
    )

    Logger.info(
      "Dispatcher: no usable attachment in #{message.channel} message " <>
        "(#{inspect(Enum.map(attachments, & &1.status), limit: 20, printable_limit: 200)}); " <>
        "replied without scheduling a turn"
    )

    _ = reply_fn.({:text, Manifest.unusable_reply(attachments)})
    :replied
  end

  # Fail-loud ingress replies (M21 §5.2/D14): a transcription failure replies to
  # the sender with a reason-specific message instead of the old silent drop.
  # Built only after authorization (an unauthorized sender is dropped first and
  # never sees these) and NO turn is scheduled.
  @not_configured_reply "I couldn't transcribe your voice note — no transcription " <>
                          "backend is configured. Choose one in Fermix's Voice notes settings."
  @transcription_failed_reply "I couldn't transcribe your voice note — the " <>
                                "transcription failed. Please try again."
  # The provider heard the recording and found no speech: retrying the same
  # clip can't help, so the reply points at the microphone instead.
  @no_speech_reply "I couldn't hear any speech in your voice note — check your " <>
                     "microphone and record it again."
  # An uninstalled on-device backend is an install state, not a transient
  # failure: "please try again" is a remedy that can never work, so each half
  # names the install that fixes it (the doctor wording, D14).
  @sidecar_not_installed_reply "I couldn't transcribe your voice note — on-device " <>
                                 "transcription is selected but its speech sidecar is not " <>
                                 "installed. Install it in Fermix's Voice notes settings."
  @model_not_installed_reply "I couldn't transcribe your voice note — on-device " <>
                               "transcription is selected but its speech model is not " <>
                               "installed. Install it in Fermix's Voice notes settings."
  # Neither a retry nor an install fixes a machine this build has no on-device
  # speech for; choosing another backend is the only remedy.
  @no_on_device_build_reply "I couldn't transcribe your voice note — on-device " <>
                              "transcription is selected, but it isn't available on this " <>
                              "machine. Choose another transcription backend in settings."

  defp dispatch_message(channel, message, deps) do
    {normalize_result, normalize_duration_us} =
      Telemetry.timed_us(fn -> normalize_message(message) end)

    emit_normalize_telemetry(message, normalize_result, normalize_duration_us)

    case normalize_result do
      {:ok, reply_message} ->
        message =
          channel
          |> name_conversation(reply_message)
          |> drop_chain_metadata(deps.keep_chain_metadata)

        authorize_and_ingest(channel, message, deps)

      {:error, {:invalid_message, _field}} = error ->
        Logger.error("Dispatcher invalid message failed normalization: #{inspect(error)}")
        error
    end
  end

  # The conversation a message runs in is named here and nowhere else (M56
  # D9): the adapter of a channel whose turns join another transport's answers
  # it, and every other message carries none, whatever it arrived with, so
  # `ConversationKey.from/1` believes it from here on, the command path's key
  # included, without trusting a payload.
  defp name_conversation(channel, %Message{} = message) do
    if Code.ensure_loaded?(channel) and function_exported?(channel, :joined_conversation, 1),
      do: %{message | conversation_key: channel.joined_conversation(message)},
      else: %{message | conversation_key: nil}
  end

  # A coding-run chain's place (a continuation, its depth, the finished run)
  # decides what the access gate lets a turn start without asking, so only the
  # continuation dispatcher and the grant resume may hand it in
  # (`keep_chain_metadata`); every other message carries none, whatever it
  # arrived with, under atom or string keys. A finished phone call's result
  # re-enters through the same dispatcher under its own marker
  # (`phone_call_result`, M94 §04), kept and dropped the same way. So is the
  # owner request's identity a grant resume hands back (`request_id`,
  # `Agents.RequestIdentity`), which `Agents.TurnRunner` takes over minting a
  # new one: no channel payload can make a message another request.
  @chain_metadata_keys [
    :harness_continuation,
    :harness_continuation_depth,
    :harness_run_id,
    :phone_call_result,
    :request_id
  ]

  defp drop_chain_metadata(%Message{} = message, true), do: message

  defp drop_chain_metadata(%Message{metadata: metadata} = message, false) when is_map(metadata) do
    keys = @chain_metadata_keys ++ Enum.map(@chain_metadata_keys, &Atom.to_string/1)
    %{message | metadata: Map.drop(metadata, keys)}
  end

  defp drop_chain_metadata(%Message{} = message, false), do: message

  defp authorize_and_ingest(channel, %Message{} = reply_message, deps) do
    case authorize(reply_message, deps.ingress_context) do
      {:ok, authorization} ->
        reply_fn =
          Delivery.build_deliver(ReplyContext.new(channel, reply_message), deps.reply_fn_override)

        ingest_authorized(channel, reply_message, authorization, reply_fn, deps)

      {:error, reason} when reason in [:unauthorized, :unknown_channel] ->
        Logger.warning(
          "Dispatcher ingress denied #{channel} message (#{reason}); sender not authorized: " <>
            denied_sender(reply_message, deps.ingress_context)
        )

        :ok

      {:error, reason} = error ->
        Logger.error("Dispatcher ingress failed (authorize): #{inspect(reason)}")
        error
    end
  end

  # Names who was refused, so the owner can tell a stranger from a sender they
  # meant to allow. `sender_id` is the id the Authorizer compared (`nil` when the
  # message carried none). Every field is sender-controlled free text, so each is
  # `inspect`ed: quoted and escaped, it cannot break out into a forged log line.
  defp denied_sender(%Message{} = message, ingress_context) do
    source = message |> Map.from_struct() |> Source.from_message(ingress_context)

    "sender_id=#{inspect(source.sender_id)} sender=#{inspect(message.sender)} " <>
      "chat_id=#{inspect(message.chat_id)}"
  end

  # The attachment pipeline (M67) + fail-loud replies. Runs with the delivery
  # `reply_fn` already built, so a failure can reply to the sender. Building
  # reply_fn ahead of the pipeline is behavior-identical to building it after:
  # the channel reply closures read only routing fields (reply_target, thread_ts,
  # channel), which the pipeline never touches.
  #
  # A transcription failure is the one pipeline outcome that fails the whole
  # message with its own reply (D14). An attachment that cannot be fetched or
  # read is not a failure of the message: it rides on as unusable, and either
  # the turn's manifest or `ensure_actionable/2`'s reply names it (D4).
  defp ingest_authorized(channel, reply_message, authorization, reply_fn, deps) do
    case Attachments.ingest(channel, reply_message, deps.transcription_opts) do
      {:ok, reply_message} ->
        with :ok <- notify_enriched(deps.ingest_enriched_fn, reply_message),
             :actionable <- ensure_actionable(reply_message, reply_fn) do
          run_commands_or_deliver(channel, reply_message, authorization, reply_fn, deps)
        else
          :replied ->
            :ok

          {:error, reason} = error ->
            Logger.error("Dispatcher ingress failed (enrichment): #{inspect(reason)}")
            error
        end

      {:error, {:transcription_failed, _reason} = wrapped} ->
        reply_ingress_failure(reply_message.channel, reply_fn, wrapped)
    end
  end

  defp notify_enriched(nil, _message), do: :ok

  defp notify_enriched(callback, message) when is_function(callback, 1) do
    callback.(message)
  end

  # Channels the registry marks `commands?: false` never see the slash-command
  # pipeline: no parse, no dispatch, content reaches the model as ordinary text
  # (M29 §4). Every other channel keeps today's exact path.
  # A device-role engine runs a retired copy of a moved home and opens no
  # database (`FermixCore.Home.Role`), so it runs no command either: a slash
  # command reaches the turn checkout as any message does, which refuses it by
  # name with the device role's sentence.
  defp run_commands_or_deliver(channel, reply_message, authorization, reply_fn, deps) do
    closures = build_closures(channel, reply_message, reply_fn, deps.ingress_context)

    if ChannelRegistry.commands?(reply_message.channel) and Role.admit(deps.engine_role) == :ok do
      run_commands(reply_message, authorization, reply_fn, closures, deps)
    else
      deliver_to_agent(reply_message, authorization, deps.agent, deps.agent_server, closures)
    end
  end

  defp build_closures(channel, %Message{} = message, reply_fn, ingress_context) do
    %{
      reply_fn: reply_fn,
      typing_fn: build_typing_fn(channel, message),
      stream_spec: build_stream_spec(channel, message, reply_fn),
      reaction_spec: build_reaction_spec(channel),
      approval_button?: function_exported?(channel, :send_approval, 3),
      approval_ingress_context: ingress_context,
      activity_callback: build_activity_callback(channel, message),
      turn_result_fn: build_turn_result_fn(channel, message),
      terminal_error_owner?: terminal_error_owner?(channel)
    }
  end

  defp run_commands(reply_message, authorization, reply_fn, closures, deps) do
    context =
      command_context(
        reply_message,
        authorization,
        deps.conversation_store,
        deps.agent,
        deps.agent_server,
        deps.command_context_opts
      )

    case Commands.dispatch(
           Commands.parse(reply_message, bot_name: bot_name_for(reply_message.channel)),
           reply_fn,
           context
         ) do
      :ok ->
        :ok

      {:error, :unauthorized} ->
        :ok

      {:error, _reason} = error ->
        error

      # A command (e.g. /ultra) handled parsing/auth but wants the agent to run
      # a turn on a modified message (prefix stripped, run_profile tagged).
      {:enqueue, agent_message} ->
        deliver_to_agent(agent_message, authorization, deps.agent, deps.agent_server, closures)

      :passthrough ->
        deliver_to_agent(reply_message, authorization, deps.agent, deps.agent_server, closures)
    end
  end

  # The turn is never scheduled: reply once and return `:ok` (handled, like the
  # empty-inbound path), so the ingest batch continues to the next message.
  defp reply_ingress_failure(channel, reply_fn, wrapped) do
    Logger.error("Dispatcher ingress failed (transcription): #{inspect(wrapped)}")

    :telemetry.execute(
      [:fermix, :dispatcher, :ingress_failed],
      %{count: 1},
      %{channel: channel, reason: elem(wrapped, 0)}
    )

    _ = reply_fn.({:text, ingress_failure_copy(wrapped)})
    :ok
  end

  defp ingress_failure_copy({:transcription_failed, reason}),
    do: transcription_failure_copy(reason)

  defp transcription_failure_copy(:not_configured), do: @not_configured_reply
  defp transcription_failure_copy({:unsupported_auth_mode, _mode}), do: @not_configured_reply
  defp transcription_failure_copy(:sidecar_not_installed), do: @sidecar_not_installed_reply
  defp transcription_failure_copy(:model_not_installed), do: @model_not_installed_reply
  defp transcription_failure_copy(:no_release_pinned), do: @no_on_device_build_reply
  defp transcription_failure_copy(:empty_transcription), do: @no_speech_reply

  defp transcription_failure_copy({:file_too_large, size_mb, cap_mb}) do
    "I couldn't transcribe your voice note — it's #{size_mb} MB, over the " <>
      "#{cap_mb} MB limit. Send a shorter clip."
  end

  defp transcription_failure_copy(_reason), do: @transcription_failed_reply

  defp authorize(%Message{} = message, ingress_context) do
    {result, duration_us} =
      Telemetry.timed_us(fn ->
        message
        |> Map.from_struct()
        |> Source.from_message(ingress_context)
        |> Authorizer.resolve()
      end)

    emit_authorize_telemetry(message, result, duration_us)
    result
  end

  defp deliver_to_agent(message, authorization, agent, agent_server, closures) do
    {result, duration_us} =
      Telemetry.timed_us(fn ->
        do_deliver_to_agent(message, authorization, agent, agent_server, closures)
      end)

    emit_agent_delivery_telemetry(message, result, duration_us)
    result
  end

  defp do_deliver_to_agent(message, authorization, agent, agent_server, closures) do
    if agent_alive?(agent_server) do
      agent_message = build_agent_message(message, authorization, closures)
      handle_agent_delivery(agent.handle_message(agent_message, agent_server))
    else
      # `MainAgent.handle_message/2` is a `GenServer.cast`, which silently
      # no-ops if the named server is not registered (or the registered
      # pid is dead). Without this check, messages arriving during a
      # supervisor restart would be dropped without any user-visible
      # signal. Surface a restart-in-progress reply instead.
      Logger.error(
        "Dispatcher: agent server #{inspect(agent_server)} unavailable; surfacing restart reply"
      )

      :telemetry.execute(
        [:fermix, :dispatcher, :agent_unavailable],
        %{count: 1},
        %{channel: message.channel}
      )

      _ =
        closures.reply_fn.(
          {:text, "I'm restarting — please send your message again in a moment."}
        )

      :ok
    end
  end

  defp build_agent_message(message, authorization, closures) do
    message
    |> to_agent_message()
    |> Map.put(:reply_fn, closures.reply_fn)
    |> Map.put(:source_trust, authorization.trust)
    |> maybe_put_approval_fn(message, authorization, closures.approval_ingress_context)
    |> maybe_put_owner_inbox_approval_fn(message, authorization)
    |> maybe_put_approval_button(authorization, closures.approval_button?)
    |> maybe_put_typing_fn(closures.typing_fn)
    |> maybe_put_stream_spec(closures.stream_spec)
    |> maybe_put_reaction_spec(closures.reaction_spec)
    |> maybe_put_callback(:activity_callback, closures.activity_callback)
    |> maybe_put_callback(:turn_result_fn, closures.turn_result_fn)
    |> maybe_put_terminal_error_owner(closures.terminal_error_owner?)
  end

  defp maybe_put_terminal_error_owner(message, true),
    do: Map.put(message, :terminal_error_owner?, true)

  defp maybe_put_terminal_error_owner(message, false), do: message

  defp agent_alive?(pid) when is_pid(pid), do: Process.alive?(pid)

  defp agent_alive?(name) when is_atom(name) do
    case GenServer.whereis(name) do
      nil -> false
      pid when is_pid(pid) -> Process.alive?(pid)
    end
  end

  defp agent_alive?({:via, _registry, _key} = via) do
    case GenServer.whereis(via) do
      nil -> false
      pid when is_pid(pid) -> Process.alive?(pid)
    end
  end

  defp agent_alive?(_other), do: false

  defp command_context(message, authorization, conversation_store, agent, agent_server, opts) do
    %{
      conversation_key: conversation_key(message),
      conversation_store: conversation_store,
      agent: agent,
      agent_server: agent_server,
      authorization: authorization
    }
    |> Map.merge(opts)
  end

  defp command_context_opts(opts) do
    %{
      memory_repo: Keyword.get(opts, :memory_repo, Config.repo_server()),
      memory_agent_id: Keyword.get(opts, :memory_agent_id, Config.agent_id()),
      memory_owner_id: Keyword.get(opts, :memory_owner_id, Config.owner_id())
    }
    |> maybe_put_context_opt(:route, Keyword.get(opts, :route))
    |> maybe_put_context_opt(:context_window, Keyword.get(opts, :context_window))
    |> maybe_put_context_opt(:defer_command_fn, Keyword.get(opts, :defer_command_fn))
    |> maybe_put_context_opt(
      :approval_resolution_fn,
      Keyword.get(opts, :approval_resolution_fn)
    )
  end

  defp maybe_put_context_opt(context, _key, nil), do: context
  defp maybe_put_context_opt(context, key, value), do: Map.put(context, key, value)

  # The command surface must key the SAME conversation the queue and the turn key
  # (`/compact`, `/clear` operate on that history), so this derives it from the one
  # canonical helper instead of re-deriving the tuple here.
  defp conversation_key(%Message{} = message), do: ConversationKey.from(message)

  defp bot_name_for(channel) when is_binary(channel) do
    channel
    |> channel_atom()
    |> then(&Application.get_env(:fermix_channels, &1, []))
    |> Keyword.get(:bot_name)
  end

  defp channel_atom(channel) do
    String.to_existing_atom(channel)
  rescue
    ArgumentError -> :unknown
  end

  # The grant-approval seam (SANDBOX_ACCESS_APPROVAL_FLOW §6.1): an injected
  # closure — mirroring reply_fn — so core never depends on the channels layer.
  # Attached only for an operator turn; the `request_directory_access` tool
  # additionally gates on it, so a guest/unattended turn has no approval path.
  # Calling it binds a pending grant to THIS owner conversation's origin and, on a
  # re-ingestable channel, captures the verbatim request for auto-resume.
  #
  # Operator trust is necessary but not sufficient: a grant is answered with
  # `/confirm <token>`, so a channel the registry marks `commands?: false` has no
  # path back and the approval could never be completed (M29 §11). Withholding
  # the closure is what makes `request_directory_access` self-hide there.
  defp maybe_put_approval_fn(
         agent_message,
         %Message{channel: channel} = message,
         %{trust: :operator},
         ingress_context
       ) do
    if ChannelRegistry.commands?(channel) do
      Map.put(agent_message, :approval_fn, build_approval_fn(message, ingress_context))
    else
      agent_message
    end
  end

  defp maybe_put_approval_fn(agent_message, _message, _authorization, _ingress_context),
    do: agent_message

  # The exact complement of `maybe_put_approval_fn`: an operator turn on a
  # channel without slash commands (ACP) cannot answer a `/confirm` in-session,
  # so an access-sensitive plugin command it asks for sends its confirmation to
  # the owner's own chat instead (`Capabilities.AccessGate`,
  # `Gateway.OwnerInboxApproval`). Nothing else reads this seam, so the in-chat
  # approval flow stays absent there (M29 §11).
  defp maybe_put_owner_inbox_approval_fn(
         agent_message,
         %Message{channel: channel},
         %{trust: :operator}
       ) do
    if ChannelRegistry.commands?(channel) do
      agent_message
    else
      Map.put(agent_message, :owner_inbox_approval_fn, &OwnerInboxApproval.request/1)
    end
  end

  defp maybe_put_owner_inbox_approval_fn(agent_message, _message, _authorization),
    do: agent_message

  # Whether this channel renders a private one-tap approval button that carries the
  # confirmation token (SANDBOX_ACCESS_APPROVAL_FLOW). Core-facing plain data (like
  # `reaction_spec`, never the channel module): `request_directory_access` reads it
  # to decide whether it may drop the tap-to-copy `/confirm <token>` from a
  # shared-chat prompt. Attached only for an operator turn — the sole turn that can
  # reach the tool — mirroring `maybe_put_approval_fn`.
  defp maybe_put_approval_button(agent_message, %{trust: :operator}, approval_button?)
       when is_boolean(approval_button?) do
    Map.put(agent_message, :private_approval_button?, approval_button?)
  end

  defp maybe_put_approval_button(agent_message, _authorization, _approval_button?),
    do: agent_message

  defp build_approval_fn(%Message{} = message, ingress_context) do
    origin =
      %{
        channel: message.channel,
        chat_id: message.chat_id,
        thread_ts: message.thread_ts,
        user_id: approval_user_id(message.metadata),
        resume: resume_intent(message)
      }
      |> maybe_put_context_opt(:ingress_context, ingress_context)

    fn request ->
      Commands.Sandbox.store_pending_grant(request, with_provenance(origin, request))
    end
  end

  # The parked turn hands what it had read with its request
  # (`UntrustedContent.resume_provenance/1`), and the resume intent keeps it, so
  # the request re-run after the owner's `/confirm` is the same request, not a
  # clean one. A request that hands none is never resumed as clean.
  defp with_provenance(%{resume: %{} = resume} = origin, request) do
    provenance =
      case Map.get(request, :provenance) do
        %{} = provenance -> provenance
        nil -> UntrustedContent.resume_provenance(%{})
      end

    %{origin | resume: Map.put(resume, :provenance, provenance)}
  end

  defp with_provenance(origin, _request), do: origin

  # A one-shot loopback origin (CLI, daemon) cannot be re-ingested — its reply
  # surface dies with the invocation — so it carries no resume intent (confirm
  # persists and asks the owner to re-run). A re-ingestable chat channel captures
  # the verbatim original request so confirm can auto-resume it.
  defp resume_intent(%Message{channel: channel} = message) when is_binary(channel) do
    if ChannelRegistry.local?(channel) do
      nil
    else
      %{content: message.content, reply_target: message.reply_target, sender: message.sender}
      |> maybe_put_forwarded(message.metadata)
    end
  end

  # A forwarded message re-runs as one: stored, read and counted as someone
  # else's (`Message.mark_forwarded/2`).
  defp maybe_put_forwarded(intent, %{forwarded: true}), do: Map.put(intent, :forwarded, true)
  defp maybe_put_forwarded(intent, _metadata), do: intent

  defp approval_user_id(metadata) when is_map(metadata),
    do: Map.get(metadata, :user_id) || Map.get(metadata, "user_id")

  defp approval_user_id(_metadata), do: nil

  defp maybe_put_typing_fn(message, typing_fn) when is_function(typing_fn, 0) do
    Map.put(message, :typing_fn, typing_fn)
  end

  defp maybe_put_typing_fn(message, _typing_fn), do: message

  # Reaction spec is core-facing plain data (unlike the closures/stream spec,
  # which the queue strips before building `core_msg`) — the `react` tool reads
  # it from the turn context. Attached only when the channel resolved a
  # capability; absent otherwise, so `advertise?/1` sees `nil` and hides the tool.
  defp maybe_put_reaction_spec(message, nil), do: message

  defp maybe_put_reaction_spec(message, reaction_spec) when is_map(reaction_spec) do
    Map.put(message, :reaction_spec, reaction_spec)
  end

  defp maybe_put_stream_spec(message, %DraftStream.Spec{} = stream_spec) do
    Map.put(message, :stream_spec, stream_spec)
  end

  # The `:raw` tier's spec is a plain map by design (M29 §8.4): the queue
  # matches it and drives the callback directly, with no DraftStream engine.
  defp maybe_put_stream_spec(message, %{mode: :raw, callback: callback} = stream_spec)
       when is_function(callback, 1) do
    Map.put(message, :stream_spec, stream_spec)
  end

  defp maybe_put_stream_spec(message, _stream_spec), do: message

  # Optional channel-built turn callbacks: absent callback ⇒ absent key.
  defp maybe_put_callback(message, _key, nil), do: message

  defp maybe_put_callback(message, key, callback) when is_function(callback, 1) do
    Map.put(message, key, callback)
  end

  defp handle_agent_delivery(:ok), do: :ok

  defp handle_agent_delivery({:error, reason} = error) do
    Logger.error("Dispatcher agent delivery failed: #{inspect(reason)}")
    error
  end

  defp handle_agent_delivery(other) do
    Logger.error("Dispatcher agent delivery returned unexpected result: #{inspect(other)}")
    {:error, {:unexpected_agent_result, other}}
  end

  defp normalize_message(%Message{} = message), do: {:ok, message}

  defp normalize_message(message) when is_map(message) do
    with {:ok, attrs} <- required_message_attrs(message) do
      {:ok,
       Message.new!(
         Map.merge(attrs, %{
           thread_ts: message_value(message, :thread_ts),
           metadata: normalize_metadata(message_value(message, :metadata)),
           attachments: normalize_attachments(message_value(message, :attachments))
         })
       )}
    end
  end

  defp required_message_attrs(message) do
    Enum.reduce_while(
      [:id, :content, :sender, :channel, :chat_id, :reply_target],
      {:ok, %{}},
      fn key, {:ok, acc} ->
        case message_value(message, key) do
          value when is_binary(value) ->
            {:cont, {:ok, Map.put(acc, key, value)}}

          _ ->
            {:halt, {:error, {:invalid_message, key}}}
        end
      end
    )
  end

  defp message_value(message, key) do
    Map.get(message, key) || Map.get(message, Atom.to_string(key))
  end

  defp normalize_metadata(value) when is_map(value), do: value
  defp normalize_metadata(_value), do: %{}

  defp normalize_attachments(value) when is_list(value), do: value
  defp normalize_attachments(_value), do: []

  defp emit_normalize_telemetry(message, result, duration_us) do
    :telemetry.execute(
      [:fermix, :dispatcher, :normalize],
      %{duration_us: duration_us},
      %{
        channel: message_channel(message),
        status: result_status(result)
      }
    )
  end

  defp emit_authorize_telemetry(message, result, duration_us) do
    metadata =
      %{channel: message.channel, status: result_status(result)}
      |> maybe_put_metadata(:trust, authorization_trust(result))

    :telemetry.execute(
      [:fermix, :ingress, :authorize],
      %{duration_us: duration_us},
      metadata
    )
  end

  defp emit_agent_delivery_telemetry(message, result, duration_us) do
    :telemetry.execute(
      [:fermix, :dispatcher, :agent_delivery],
      %{duration_us: duration_us},
      %{channel: message.channel, status: result_status(result)}
    )
  end

  defp message_channel(%Message{channel: channel}), do: channel
  defp message_channel(message) when is_map(message), do: message_value(message, :channel)

  defp authorization_trust({:ok, authorization}), do: authorization.trust
  defp authorization_trust(_result), do: nil

  defp result_status(:ok), do: :ok
  defp result_status({:ok, _value}), do: :ok
  defp result_status({:error, :unauthorized}), do: :unauthorized
  defp result_status({:error, :unknown_channel}), do: :unknown_channel
  defp result_status({:error, _reason}), do: :error
  defp result_status(_other), do: :ok

  defp maybe_put_metadata(metadata, _key, nil), do: metadata
  defp maybe_put_metadata(metadata, key, value), do: Map.put(metadata, key, value)
end
