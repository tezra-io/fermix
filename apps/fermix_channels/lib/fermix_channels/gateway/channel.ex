defmodule FermixChannels.Gateway.Channel do
  @moduledoc """
  Behaviour for channel integrations (Telegram, WhatsApp, Discord, etc.)

  Channels are the interface between external messaging platforms and the
  agent. Each channel must parse inbound webhooks into standard messages,
  send outbound messages, and optionally verify webhook authenticity.
  """

  alias FermixCore.Reply

  @type message :: FermixChannels.Gateway.Message.t()

  @type send_opts :: [
          reply_to: String.t(),
          parse_mode: String.t(),
          message_thread_id: String.t() | integer(),
          thread_ts: String.t(),
          reply_markup: map(),
          turn_id: String.t() | nil,
          in_reply_to: String.t() | nil,
          attempt: non_neg_integer() | nil,
          request_type: String.t() | nil,
          proactive_key: String.t(),
          proactive_part_id: String.t(),
          blocks: [map()],
          # `false` asks the channel to fetch nothing the text links to: no
          # embed, unfurl or preview card (every message a cue run causes,
          # M60 §9.5, and a phone call's report, M94 D23). Absent means the
          # channel's own default.
          link_previews: boolean(),
          # Where a scheduled job's or a cue's message came from,
          # `%{"kind" => "job" | "cue", "name" => name}`: the Mac's and the
          # phone's timeline store it on the row (`metadata.origin`); every
          # other channel ignores it.
          origin: %{required(String.t()) => String.t()},
          # The origin facts of the turn that sends
          # (`FermixCore.Computers.Origin.facts/1`): iMessage through a Mac
          # hands them on, so that Mac's rules see the turn's own origin;
          # absent is `background`. Every other channel ignores it.
          turn_origin: map(),
          # The `approval_id` of the card a reply only repeats the end of
          # (`send_approval_echo/3`): the Mac's and the phone's timeline store
          # it with the row; no other channel is given it.
          echoes_approval: String.t()
        ]

  @type media_part :: Reply.media_part()
  @type reply_fn :: Reply.reply_fn()
  @type health_result ::
          {:ok, %{required(:detail) => String.t(), optional(:latency_ms) => non_neg_integer()}}
          | {:error, term()}

  @typedoc "Opaque draft handle owned by the channel (Telegram: integer message_id)."
  @type stream_handle :: term()

  @typedoc """
  How an inbound message participates in album coalescing (M14).

    * `{:coalesce, key}` — buffer under `key` with a reset-on-each-part debounce.
    * `{:flush, key}` — flush a pending album under `key`, then dispatch this
      message as its own turn (a trailing message that shares the album's key).
    * `:passthrough` — dispatch immediately, touching no buffer.
  """
  @type album_classification :: {:coalesce, term()} | {:flush, term()} | :passthrough

  @doc """
  Parse a webhook payload into messages.

  Channels that do not support webhook ingress should return
  `{:error, :unsupported_transport}` so webhook controllers can treat the
  request as an invalid transport rather than an auth failure.
  """
  @callback parse_webhook(map()) :: {:ok, [message()]} | {:error, term()}

  @doc """
  Send a message to a chat.

  The behaviour contract is always 3-arity. Channel implementations may expose
  a 2-arity convenience wrapper by defaulting `opts` to `[]`.
  """
  @callback send_message(String.t(), String.t(), send_opts()) :: :ok | {:error, term()}

  @doc "Send an attachment to a chat."
  @callback send_media(String.t(), media_part(), send_opts()) :: :ok | {:error, term()}

  @doc "Build a text reply function for a normalized inbound message."
  @callback build_text_reply(message()) :: (String.t() -> :ok | {:error, term()})

  @doc "Build an attachment reply function for a normalized inbound message."
  @callback build_media_reply(message()) :: (media_part() -> :ok | {:error, term()})

  @doc """
  Download an attachment to a local temp path for shared runtime processing.

  Voice/audio-capable channels can implement this callback to opt into the
  shared transcription path without embedding speech-to-text logic in the
  channel adapter itself.
  """
  @callback download_attachment(message(), map()) :: {:ok, String.t()} | {:error, term()}

  @doc """
  Verify webhook authenticity (HMAC, token, etc.).

  Channels without webhook transport should return `{:error, :unsupported_transport}`.
  """
  @callback verify_webhook(Plug.Conn.t()) :: :ok | {:error, term()}

  @doc "Start typing indicator (optional)"
  @callback start_typing(String.t()) :: :ok

  @doc "Probe configured channel credentials and runtime prerequisites."
  @callback health_check(keyword()) :: health_result()

  @doc """
  Streaming tier this channel supports (docs/design/CHANNEL_STREAMING.md §5.4).

  `:draft_edit` — the channel can create a message and edit it in place, so
  it can render a live draft of the reply while the turn runs.

  `:raw` — a machine surface that appends exact deltas to its own wire
  (M29 §8.4). The gateway hands the turn the channel-built callback directly:
  no draft engine, no chunking, and the per-channel `streaming` config is never
  consulted.

  Channels without the callback (or returning `:none`) stay typing-only; the
  gateway resolves this once per turn, never mid-run.
  """
  @callback stream_capability() :: :draft_edit | :raw | :none

  @doc """
  Build the `:raw` tier's stream callback for an inbound message. Receives each
  `FermixCore.AgentLoop.stream_event()` as a plain map and appends the exact
  suffix to the channel's wire. Only `:raw` channels implement it.
  """
  @callback build_raw_stream_callback(message()) :: (map() -> :ok)

  @doc """
  Build a tool-lifecycle callback for an inbound message (M29 §4). The turn
  invokes it with each tool start/finish event so a machine surface can mirror
  activity to its client. Channels without it run turns with no activity feed.
  """
  @callback build_activity_callback(message()) :: (term() -> any())

  @doc """
  Build the terminal turn-outcome callback for an inbound message (M29 §4).
  Invoked exactly once per turn with `{:completed}`, `{:cancelled}`, or
  `{:failed, reason}` — the raw reason, before any user-facing stringification.
  Channels without it learn a turn's fate only through the reply itself.
  """
  @callback build_turn_result(message()) :: (term() -> any())

  @doc "Whether the turn-result callback exclusively owns terminal error delivery."
  @callback terminal_error_capability() :: :turn_result | :legacy

  @doc "Create the live draft message. Returns a handle for later edits."
  @callback open_draft(message(), String.t()) :: {:ok, stream_handle()} | {:error, term()}

  @doc """
  Replace the draft's visible text in place. Receives the full cumulative
  snapshot (the channel re-renders the whole prefix, keeping partial markup
  balanced). Best-effort: never retried; an error stops further edits for
  the turn.
  """
  @callback edit_draft(message(), stream_handle(), String.t()) :: :ok | {:error, term()}

  @doc """
  Final reliable write of the authoritative reply text over the draft
  (retry-wrapped inside the channel). If the text overflows the platform
  limit, seal the largest fitting prefix in place and return the remainder
  for normal delivery; `{:ok, nil}` means the whole text was sealed.
  """
  @callback seal_draft(message(), stream_handle(), String.t()) ::
              {:ok, String.t() | nil} | {:error, term()}

  @doc """
  Whether `seal_draft/3` is the reply's write of record rather than one more
  edit of what `edit_draft/3` already wrote: `true` for a channel whose edits
  only show the reply and whose seal persists it. The streaming engine then
  seals a live draft through the channel even when the last edit already shows
  the final text. A channel without it is sealed as an edit, so a seal its
  last edit already wrote is skipped (CHANNEL_STREAMING §5.7). A rotation seal
  goes through `seal_draft/3` as well, so a channel whose seal also completes
  the reply declares no `rotation_spec/0`: a rotation would complete it with
  its first part.
  """
  @callback seal_persists?() :: boolean()

  @doc "Delete the draft (turn stopped, superseded, or errored)."
  @callback discard_draft(message(), stream_handle()) :: :ok | {:error, term()}

  @typedoc """
  Draft-rotation parameters (CHANNEL_LONGFORM_PRESENTATION §6): how this channel
  measures a message's rendered length, and the card size at which the streaming
  engine seals the live bubble and opens a fresh one.
  """
  @type rotation_spec :: %{
          measure: (String.t() -> non_neg_integer()),
          rotate_at: pos_integer()
        }

  @doc """
  Rotation parameters for a draft-capable channel. The gateway resolves this
  once per turn into plain data (a closure plus an integer) so the engine can
  rotate without ever knowing which channel it is writing to. A draft-capable
  channel without this callback simply never rotates: its draft freezes at the
  channel's own message limit.
  """
  @callback rotation_spec() :: rotation_spec()

  @typedoc """
  A draft-capable channel's own streaming throttle: the least time between two
  writes, the characters a draft needs before it opens, and the most writes a
  draft may take (`:infinity` for a transport with no edit budget).
  """
  @type draft_pacing :: %{
          edit_interval_ms: pos_integer(),
          min_draft_chars: pos_integer(),
          max_edits: pos_integer() | :infinity
        }

  @doc """
  The throttle `DraftStream` runs this channel's drafts at, read once when a
  turn's engine starts. A channel without it gets the engine's constants,
  tuned for chat platforms' edit-rate limits.
  """
  @callback draft_pacing() :: draft_pacing()

  @doc """
  Classify an inbound message for album coalescing (`Gateway.AlbumBuffer`).

  Only channels that deliver a multi-image album as several separate inbound
  messages (Telegram media groups, WhatsApp per-image webhooks) implement this;
  channels without it never run an album buffer.
  """
  @callback album_classify(message()) :: album_classification()

  @typedoc """
  Reaction support this channel offers (docs/design/EMOJI_REACTION_ACKS.md §5.2).

    * `:none` — no reactions (or the callback is unimplemented). The gateway
      never advertises the `react` tool for this channel.
    * `:any_emoji` — any single emoji is accepted (Discord, WhatsApp, Signal).
    * `{:restricted, set}` — a fixed allowed set (Telegram); the gateway builds
      the tool's emoji enum from it so the model can only pick a supported glyph.
  """
  @type reaction_capability :: :none | :any_emoji | {:restricted, [String.t()]}

  @doc """
  Place a single-emoji reaction on an inbound message. The full `message()` is
  passed so the adapter reads the exact platform reaction target from it
  (Telegram `message_id` + `chat_id`, Discord snowflake, …). Only channels that
  support reactions implement this; the gateway gates on `function_exported?`.
  """
  @callback react(message(), emoji :: String.t()) :: :ok | {:error, term()}

  @doc """
  The reaction capability the gateway resolves once per turn into plain data
  (the allowed emoji set) and hands to core — never the channel module itself.
  Unimplemented is treated as `:none`.
  """
  @callback reaction_capability() :: reaction_capability()

  @doc """
  Deliver an owner-approval prompt with a one-tap approve affordance
  (SANDBOX_ACCESS_APPROVAL_FLOW). `token` is the single-use confirmation token;
  the channel renders an affordance (Telegram: an inline "Approve" button whose
  callback data is the token) so a tap funnels back through the normal
  `/confirm <token>` path. Only channels that support one-tap approval implement
  it; `Delivery` gates on `function_exported?` and falls back to plain text
  (which already carries the tap-to-copy `/confirm` command) otherwise.
  """
  @callback send_approval(message(), text :: String.t(), token :: String.t()) ::
              :ok | {:error, term()}

  @typedoc """
  A rich approval card with an explicit kind, expiry, and command routes. A
  watcher's card (`:follow_up`, and a mandate's proposal, `:mandate`;
  `FermixCore.Cues.Card`) and a heal's proposal for a job (`:job_change`,
  `FermixCore.Jobs.HealCard`) also carry their visible `lines`, their
  expandable `detail` and their `actions`' words (a follow-up's card adds
  Always allow). A heal's card carries its send key (`proactive_key`), which
  the message the channel is handed carries in its metadata.
  """
  @type approval_spec :: %{
          required(:kind) => :sandbox | :soul | :follow_up | :mandate | :job_change,
          required(:text) => String.t(),
          required(:token) => String.t(),
          optional(:approval_id) => String.t(),
          optional(:detail) => String.t(),
          optional(:ttl_s) => pos_integer(),
          optional(:lines) => [String.t()],
          optional(:actions) => %{
            required(:confirm) => String.t(),
            required(:deny) => String.t(),
            optional(:always_allow) => String.t()
          },
          optional(:proactive_key) => String.t()
        }

  @doc "Deliver a structured approval card when the caller knows its approval kind."
  @callback send_approval(message(), approval_spec()) :: :ok | {:error, term()}

  @doc """
  Replace the watcher's card a tap came from (`message_id`, the platform's id
  of that message) with `text`, and take its buttons away
  (M60_WATCHER_CODING_RUNS.md §6.2): the one line the card becomes once
  answered. Only a channel whose taps carry the card's id implements it;
  `Delivery` sends `text` as a reply on every other.
  """
  @callback edit_approval(message(), message_id :: String.t(), text :: String.t()) ::
              :ok | {:error, term()}

  @doc """
  Reply with `text`, an answer that only repeats how an approval card ended,
  naming that card by `approval_id` (`FermixCore.Reply.approval_echo/0`), so
  the row stores it and an app that shows the card ended may hide the row.
  Only the Fermix apps' channels implement it; `Delivery` sends `text` as a
  reply on every other.
  """
  @callback send_approval_echo(message(), approval_id :: String.t(), text :: String.t()) ::
              :ok | {:error, term()}

  @doc """
  Deliver a skill-curation proposal with two-tap approve/deny affordances
  (MILESTONE_26_SKILL_CURATION §6.6). Target-addressed — proposals are
  proactive, there is no inbound message to reply to — with `target` carrying
  at least `:chat_id`. The adapter builds its own button row from the bare
  `token` via `ProposalButton.approve_payload/1` / `deny_payload/1`; a tap
  funnels back through the typed `/skills approve|deny <token>` path.
  `Delivery.ChannelSend` gates on `function_exported?`; channels without it
  get the same text with the typed commands spelled out.
  """
  @callback send_proposal(target :: map(), text :: String.t(), token :: String.t()) ::
              :ok | {:error, term()}

  @doc """
  Send text the sender is not notified about, answering with the platform ids
  of every message it created (CHANNEL_LONGFORM_PRESENTATION §5).

  This is how the streaming engine posts its 💭 thought stream: silent while the
  answer is being produced, then deleted through `delete_message/2` once the
  answer lands. A channel that cannot do both gets no thought stream at all
  (decision §9.2), so implement this only alongside `delete_message/2`.
  """
  @callback send_ephemeral(message(), text :: String.t()) ::
              {:ok, [String.t()]} | {:error, term()}

  @doc """
  Delete one previously sent message by its platform id (the ids
  `send_ephemeral/2` returned). Best-effort at the call site: the engine logs a
  failure and never retries it, so a refusal must be returned, never raised.
  """
  @callback delete_message(message(), message_id :: String.t()) :: :ok | {:error, term()}

  @doc """
  The owner's own inbox on a transport only the owner reaches (the Mac's chat
  socket, the paired phones): the destination `FermixCore.Delivery.OwnerInbox`
  answers for this channel (M56 §4.7), or `:unavailable` while the transport
  cannot deliver. A remote platform does not implement it: its inbox derives
  from the owner id configured for it.
  """
  @callback owner_inbox() :: {:ok, String.t()} | :unavailable

  @doc """
  Whether a phone whose pairing completed is paired with this engine: the
  question `FermixCore.Delivery.OwnerInbox` asks the phones' channel to put
  the Fermix app first in the owner's inbox order (M106 §8, D3). Only that
  channel implements it.
  """
  @callback phone_paired?() :: boolean()

  @doc """
  Whether a computer of this home is linked to this engine, connected now or
  not: the question `FermixCore.Delivery.OwnerInbox` asks the phones' channel
  to make the Mac chat the owner's inbox, last, on an engine that is no
  app's (M106 §8, D9). Only that channel implements it.
  """
  @callback computer_linked?() :: boolean()

  @doc """
  The conversation `message` runs in when this channel's turns join another
  transport's (M56 D9): the phone's turns run in the Mac's chat, so the one
  timeline both draw has one agent history and one queue lane. The gateway
  alone puts the answer on the message, over anything the message carried,
  and `FermixCore.Agents.ConversationKey.from/1` answers it from there. A
  channel that keeps conversations of its own does not implement it.
  """
  @callback joined_conversation(message()) :: FermixCore.Agents.ConversationKey.t()

  @optional_callbacks [
    owner_inbox: 0,
    phone_paired?: 0,
    computer_linked?: 0,
    joined_conversation: 1,
    start_typing: 1,
    download_attachment: 2,
    health_check: 1,
    stream_capability: 0,
    build_raw_stream_callback: 1,
    build_activity_callback: 1,
    build_turn_result: 1,
    terminal_error_capability: 0,
    open_draft: 2,
    edit_draft: 3,
    seal_draft: 3,
    seal_persists?: 0,
    discard_draft: 2,
    rotation_spec: 0,
    draft_pacing: 0,
    album_classify: 1,
    react: 2,
    reaction_capability: 0,
    send_approval: 3,
    send_approval: 2,
    edit_approval: 3,
    send_approval_echo: 3,
    send_proposal: 3,
    send_ephemeral: 2,
    delete_message: 2
  ]
end
