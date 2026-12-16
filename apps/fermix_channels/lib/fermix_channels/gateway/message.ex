defmodule FermixChannels.Gateway.Message do
  @moduledoc """
  Normalized inbound message from any channel.

  Every channel adapter parses platform-specific payloads into this struct,
  giving the agent a uniform interface regardless of source.

  `thread_scope` is a root/thread presence marker derived from `thread_ts`.
  The actual platform thread identifier lives in `thread_ts`, and that value is
  what the shared runtime uses for thread-aware conversation identity.
  """

  @enforce_keys [:id, :content, :sender, :channel, :chat_id, :reply_target]
  defstruct [
    :id,
    :content,
    :sender,
    :channel,
    :chat_id,
    :reply_target,
    :thread_ts,
    # Filesystem working directory of the request's origin, set ONLY by the
    # local CLI bridge (never populated from remote channel user input). A
    # trusted operator turn threads it into the sandbox's standard-mode roots so
    # the agent can work where the owner ran the command.
    :request_cwd,
    # Stamped by the authenticated app transport only. Neither field can
    # enter a persisted request or be supplied by the payload.
    :app_owner,
    :private_reply,
    # Environment overlay for the client session this request arrived on, set
    # ONLY by the local ACP transport (never populated from remote channel user
    # input), already filtered to the daemon's allowlist. A trusted operator turn
    # merges it over the sandbox's shell-command env so the agent can run the
    # client's own CLI with the credentials and PATH it was spawned with
    # (MILESTONE_29_ACP_AGENT_SURFACE.md §8.3).
    :session_env,
    # The conversation this message runs in when its channel's turns join
    # another transport's (M56 D9: the phone's turns run in the Mac's chat),
    # set ONLY by `Gateway.ingest/2`, from the adapter's `joined_conversation/1`
    # and over anything the message carried. `ConversationKey.from/1` answers
    # it; `nil` keys the message on its own channel, chat and thread.
    :conversation_key,
    # What a request re-run after the owner's `/confirm` had read before it
    # parked (`FermixCore.Capabilities.UntrustedContent.resume_provenance/1`),
    # set ONLY by that re-ingest (`Commands.Sandbox`), never from channel input;
    # the turn seeds it as its starting outside sources. Turn-local: the
    # message's metadata, not this, is stored.
    :resumed_sources,
    # `false` when the reply to this message must preview no link it names (a
    # phone call's report, M94 D23), set ONLY by the continuation dispatcher
    # from core's notice, never from channel input. `nil` keeps the channel's
    # own default. An adapter's text reply passes it on as the send option of
    # the same name (`reply_preview_opts/1`). Turn-local, never stored.
    :link_previews,
    thread_scope: :root,
    metadata: %{},
    # What the channel declared (`FermixCore.Attachments.declared/0`).
    attachments: [],
    # What the gateway pipeline made of them (M67): rendered
    # `FermixCore.Attachments`, bytes included. NOT persisted — turn-local; the
    # turn persists only the manifest it composes from them.
    inbound_attachments: []
  ]

  @type thread_scope :: :root | :thread
  @type thread_id :: String.t() | integer()

  @type t :: %__MODULE__{
          id: String.t(),
          content: String.t(),
          sender: String.t(),
          channel: String.t(),
          chat_id: String.t(),
          reply_target: String.t(),
          thread_ts: thread_id() | nil,
          request_cwd: String.t() | nil,
          app_owner: :desktop | {:phone, String.t()} | nil,
          private_reply: (map() -> term()) | nil,
          session_env: %{String.t() => String.t()} | nil,
          conversation_key: FermixCore.Agents.ConversationKey.t() | nil,
          resumed_sources: MapSet.t() | nil,
          link_previews: false | nil,
          thread_scope: thread_scope(),
          metadata: map(),
          attachments: [FermixCore.Attachments.declared()],
          inbound_attachments: [FermixCore.Attachments.t()]
        }

  @spec new!(map()) :: t()
  def new!(attrs) when is_map(attrs) do
    attrs
    |> Map.put(:thread_scope, thread_scope(attrs))
    |> then(&struct!(__MODULE__, &1))
  end

  @doc """
  The send options a reply to `message` adds for its link previews:
  `link_previews: false` when the message asks that its reply preview none
  (`link_previews`), and none otherwise, so the channel keeps its own default.
  Takes the struct or the map the gateway hands a turn's agent.
  """
  @spec reply_preview_opts(t() | map()) :: keyword()
  def reply_preview_opts(%{link_previews: false}), do: [link_previews: false]
  def reply_preview_opts(message) when is_map(message), do: []

  @forwarded_label "[forwarded message]"

  @doc """
  Record that the platform marked `message` forwarded (`forwarded?`, the
  channel's one reading of its own markers: Telegram's `forward_*` fields,
  WhatsApp's `context.forwarded`). Someone else wrote it, so:
  `metadata.forwarded` is set (stored with the message, so a replay still knows
  it), each declared attachment is marked `forwarded?`, and non-blank text
  gains a `[forwarded message]` line the model reads, as a forwarded
  recording's transcript arrives under its own forwarded label. The turn counts
  such a message as outside content
  (`FermixCore.Capabilities.UntrustedContent.message_sources/1`). A message the
  owner wrote is returned unchanged.
  """
  @spec mark_forwarded(t(), boolean()) :: t()
  def mark_forwarded(%__MODULE__{} = message, false), do: message

  def mark_forwarded(%__MODULE__{} = message, true) do
    %{
      message
      | metadata: Map.put(message.metadata, :forwarded, true),
        attachments: Enum.map(message.attachments, &Map.put(&1, :forwarded?, true)),
        content: label_forwarded(message.content)
    }
  end

  defp label_forwarded(content) when is_binary(content) do
    if String.trim(content) == "", do: content, else: @forwarded_label <> "\n" <> content
  end

  @doc """
  Whether the message carries something the agent can act on: non-blank text, or
  an attachment that reached the model (M67), its sound included. A captionless picture is
  actionable (the attachment carries the turn); a poll or blank text with no
  attachment is not. This is the one shared definition of "empty inbound" the
  gateway guards on — replying and not scheduling a turn when a message is not
  actionable.
  """
  @spec actionable?(t()) :: boolean()
  def actionable?(%__MODULE__{content: content, inbound_attachments: attachments})
      when is_binary(content) and is_list(attachments) do
    String.trim(content) != "" or Enum.any?(attachments, &usable?/1)
  end

  @doc """
  Whether the message carried attachments and none of them is usable, with no
  text to run a turn on (D4): the gateway answers it, naming each attachment and
  its reason, and never calls it empty.
  """
  @spec unusable_only?(t()) :: boolean()
  def unusable_only?(%__MODULE__{inbound_attachments: attachments} = message),
    do: attachments != [] and not actionable?(message)

  # A video whose pictures could not be read still reached the model when its
  # sound did (M67 D5).
  defp usable?(%FermixCore.Attachments{sound: {:transcript, _text}}), do: true
  defp usable?(%FermixCore.Attachments{status: status}), do: status in [:ready, :transcribed]

  defp thread_scope(%{thread_ts: nil}), do: :root
  defp thread_scope(%{thread_ts: _thread_ts}), do: :thread
  defp thread_scope(_attrs), do: :root
end
