defmodule FermixChannels.Channels.Companion do
  @moduledoc """
  Channel adapter for the local companion socket (`FERMIX_HOME/companion.sock`),
  the Mac app's chat.

  Trust comes from the transport, a 0600 socket owned by the daemon's user, so
  the registry marks this channel `:local_operator` and a turn from it runs the
  ordinary agent loop as the owner, with history keyed on the `companion`
  channel. Its durable timeline is the companion timeline the phone shares.

  The adapter owns no socket. It writes to the timeline through
  `Companion.Output` (the same writes and events the mobile adapter makes) and
  broadcasts the logical events to every connection watching the profile,
  through the `registry/0` those connections join after their handshake. A row
  it writes reaches the phones too (`Companion.Fanout`), and a delivery is
  pushed to them while their channel runs; an approval a turn here raised
  stays on this socket, the only transport its token resolves from, and one
  asked in the owner's inbox when that is the app goes to the phones too
  (`send_approval/2`). A turn's replies
  and its ending go through `Companion.Turns`, which writes and announces them
  only once the queue fires the turn's outcome, and every event of a turn
  names it by the id `Turns.turn_id/1` gives, the one it ends by. A turn
  Fermix started itself (`Turns.own?/1`, a finished run's report) is shown to
  no client as a turn: nothing of it is streamed here, and its reply arrives
  as the row `Turns` writes when it completes.

  The stream tier is `:raw`: the gateway hands the turn `build_raw_stream_callback/1`
  verbatim. The loop's stream events are cumulative snapshots, so the callback
  relays each snapshot and every connection sends its own client the suffix it
  has not written yet; a client that connects mid-turn gets the text so far as
  its first delta. `turn_started` goes out when the loop starts. The model's
  summary of a step of its reasoning, where the provider writes one, goes out
  as `reasoning` to the connections on version 6, and a tool's start carries
  the engine's sentence for the step (`activity`).

  A message may carry files the owner attached (companion protocol 7): the
  connection took each into the media store the phone's uploads use, and the
  request path declared them on the message as it declares a phone's
  (`Companion.Requests`), so the gateway's attachment pipeline fetches each
  through `download_attachment/2`, the phone's own, from that store.

  During a Live call in the chat a turn may end with no reply (M56 §4.4): a
  snapshot that could still become the sentinel is held back, so such a turn
  never shows a draft, and the runner's `:silent_reply` tells `Turns` the turn
  ends that way.

  A Live call writes rows of its own through `write_call_row/3` (M56 §4.2,
  §4.5, §4.6), the one write for them: a result shown in the chat while the
  voice says the short version, the call's one row when it ends, its gist or
  its task list, and the two rows of a task that outlives its call, what is
  still running and how it ended. Core reaches it through `Voice.Bridge`, and
  the owner of those tasks through the same bridge, never by name.
  """

  @behaviour FermixChannels.Gateway.Channel

  require Logger

  alias FermixChannels.Channels.Mobile
  alias FermixChannels.Companion.Approvals
  alias FermixChannels.Companion.Fanout
  alias FermixChannels.Companion.Output
  alias FermixChannels.Companion.Turns
  alias FermixChannels.Gateway.Channel
  alias FermixChannels.Gateway.Message
  alias FermixChannels.LinkPreviews
  alias FermixChannels.Mobile.Supervisor, as: MobileSupervisor
  alias FermixChannels.Telemetry, as: ChannelTelemetry
  alias FermixCore.Agents.LiveCallTurn
  alias FermixCore.Capabilities.Activity
  alias FermixCore.Companion.Protocol
  alias FermixCore.Companion.Timeline
  alias FermixCore.Reply
  alias FermixCore.ReplyBlocks
  alias FermixCore.SkillCuration.AppCard
  alias FermixCore.Telemetry
  alias FermixCore.Text

  @channel "companion"
  @profile "main"
  @registry FermixChannels.Companion.Registry

  # A call row is shown whole, so its text is bounded: a runaway result is cut
  # at the end, behind a marker, rather than refused (M56 §4.5).
  @call_row_max_bytes 32_768
  @call_row_cut_marker "\n\n(The rest was cut for length.)"

  @typedoc """
  A decoded `msg` or `command`. `:caller` is who connected, as
  `Companion.Connection` placed the socket's peer: absent on the phone's
  requests and on a request recovered at boot.
  """
  @type event :: %{
          required(:type) => String.t(),
          required(:payload) => map(),
          optional(:caller) => FermixCore.SocketPeer.caller()
        }

  @doc "The channel string this adapter answers to."
  @spec channel() :: String.t()
  def channel, do: @channel

  @doc "The duplicate-keys Registry each connection joins under its profile."
  @spec registry() :: atom()
  def registry, do: @registry

  @doc "The Gateway conversation a profile's companion turns run in."
  @spec conversation_key(String.t()) :: {String.t(), String.t(), :root}
  def conversation_key(profile_id) when is_binary(profile_id), do: {@channel, profile_id, :root}

  @doc """
  The owner's chat: the conversation the Mac app's turns run in, and the one a
  Live call's hand-offs join unless the call is private (M56 §4.1). Named here,
  where the channel and its profile live, so Core never spells either.
  """
  @spec chat_conversation_key() :: {String.t(), String.t(), :root}
  def chat_conversation_key, do: conversation_key(chat_profile())

  @doc "The owner's chat's profile: the timeline a Live call in the chat writes its rows to."
  @spec chat_profile() :: String.t()
  def chat_profile, do: @profile

  @doc """
  The owner's inbox on this channel (M56 §4.7): the chat itself. The socket
  is the owner's alone and the row is the delivery, so it is there whether or
  not the app is connected.
  """
  @impl true
  @spec owner_inbox() :: {:ok, String.t()}
  def owner_inbox, do: {:ok, @profile}

  @doc """
  Whether every client watching the owner's chat now reads server event
  `type`, each connection known by the version its hello declared; true with
  none attached. A turn may end with no reply (`turn_done`) only while this
  holds, or a version 1 client would show it as thinking (M56 §6).
  """
  @spec every_client_reads?(String.t()) :: boolean()
  def every_client_reads?(type) when is_binary(type) do
    needs = Protocol.server_event_version(type)

    @registry
    |> Registry.lookup(@profile)
    |> Enum.all?(fn {_connection, version} -> is_integer(version) and version >= needs end)
  end

  @doc "Normalize a decoded `msg` or `command` into a gateway message."
  @spec parse_event(event()) :: {:ok, [Message.t()]} | {:error, term()}
  def parse_event(event) do
    {result, duration_us} = Telemetry.timed_us(fn -> do_parse_event(event) end)
    ChannelTelemetry.emit_parse(:companion, result, duration_us)
    result
  end

  defp do_parse_event(%{type: "msg", payload: payload} = event) when is_map(payload) do
    with {:ok, profile} <- profile(payload),
         {:ok, client_id} <- required(payload, "client_msg_id"),
         {:ok, text} <- binary(payload, "text") do
      {:ok, [message(client_id, profile, text, "msg", event)]}
    end
  end

  defp do_parse_event(%{type: "command", payload: payload} = event) when is_map(payload) do
    with {:ok, profile} <- profile(payload),
         {:ok, client_id} <- required(payload, "client_msg_id"),
         {:ok, command} <- command_text(payload) do
      {:ok, [message(client_id, profile, command, "command", event)]}
    end
  end

  defp do_parse_event(%{type: type}) when is_binary(type),
    do: {:error, {:unsupported_event, type}}

  defp do_parse_event(_event), do: {:error, :invalid_event}

  @doc """
  Send one logical event to every connection watching `profile_id` in
  `registry` (the one connections join by default). A profile nobody is
  watching is not an error: the timeline already holds what matters.
  """
  @spec broadcast(String.t(), map(), atom()) :: :ok
  def broadcast(profile_id, event, registry \\ @registry)
      when is_binary(profile_id) and is_map(event) and is_atom(registry) do
    dispatch(registry, profile_id, {:companion_event, event})
  end

  @impl true
  def parse_webhook(_params), do: {:error, :unsupported_transport}

  @impl true
  def verify_webhook(_conn), do: {:error, :unsupported_transport}

  # A file the owner attached sits in the phone's media store under its attach
  # id, so it is fetched exactly as a phone's attachment is (moduledoc).
  @impl true
  def download_attachment(message, attachment),
    do: Mobile.download_attachment(message, attachment)

  @impl true
  def stream_capability, do: :raw

  @impl true
  def terminal_error_capability, do: :turn_result

  @impl true
  def build_raw_stream_callback(%Message{} = message) do
    if Turns.own?(message), do: fn _unshown -> :ok end, else: turn_stream(message)
  end

  defp turn_stream(%Message{chat_id: profile_id} = message) do
    turn_id = turn_id(message)
    started = Output.turn_started(profile_id, turn_id, client_message_id(message))

    fn
      {:session_started, _session_id} ->
        broadcast(profile_id, started)

      {:iteration_started, _iteration} ->
        stream(profile_id, turn_id, :reset)

      {kind, text} when kind in [:text_delta, :text_done] ->
        relay(profile_id, turn_id, text)

      :silent_reply ->
        Turns.silent(message)

      {:reasoning_done, summary} when is_binary(summary) ->
        reason(profile_id, turn_id, summary)

      _reasoning_delta_or_other ->
        :ok
    end
  end

  # A step's reasoning summary reaches the connections on version 6 as it
  # completes (`reasoning`); a blank one says nothing.
  defp reason(profile_id, turn_id, summary) do
    if String.trim(summary) == "",
      do: :ok,
      else: broadcast(profile_id, Output.reasoning(turn_id, summary))
  end

  @impl true
  def build_text_reply(%Message{} = message) do
    fn text -> Turns.reply(message, text) end
  end

  @impl true
  def build_media_reply(%Message{reply_target: profile_id} = message) do
    opts = reply_opts(message)
    fn media -> send_media(profile_id, media, opts) end
  end

  @doc """
  Reply with `text`, an answer that only repeats how the card `approval_id`
  ended, as `build_text_reply/1`'s reply is written, with the card named on
  its row and its history message (`echoes_approval`), so a client that
  shows the card ended may hide the row.
  """
  @impl true
  @spec send_approval_echo(Message.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def send_approval_echo(%Message{} = message, approval_id, text)
      when is_binary(approval_id) and approval_id != "" and is_binary(text),
      do: Turns.reply(message, text, echoes_approval: approval_id)

  # A provider call is not a tool: `tool_event` is a tool's lifecycle, named,
  # never the model call that picks it. The turn's thinking state already
  # reaches the client through `turn_started` and the first `text_delta`. A
  # tool's start says what the step is in a person's words (`activity`,
  # `Capabilities.Activity`), which the client shows instead of the tool's name.
  @impl true
  def build_activity_callback(%Message{} = message) do
    if Turns.own?(message), do: fn _unshown -> :ok end, else: turn_activity(message)
  end

  defp turn_activity(%Message{} = message) do
    turn_id = turn_id(message)

    fn
      :provider_start ->
        :ok

      :provider_response ->
        :ok

      {:tool_start, tool} ->
        broadcast(message.chat_id, Output.tool_start(turn_id, tool, Activity.sentence(tool)))

      event ->
        broadcast(message.chat_id, Output.tool_event(turn_id, event))
    end
  end

  @impl true
  def build_turn_result(%Message{} = message) do
    fn outcome ->
      with {:ok, _settled} <- Turns.outcome(message, outcome), do: :ok
    end
  end

  @impl true
  def send_approval(%Message{} = message, text, token)
      when is_binary(text) and is_binary(token) do
    send_approval(message, %{kind: :sandbox, text: text, token: token})
  end

  @doc """
  Deliver a kind-aware approval card with exact approve and deny routes.

  A card a turn on this socket raised goes to this socket's connections
  alone: its token resolves only from here (M19 §9.5). It is kept until it
  resolves or expires, for a client that connects later.

  A card asked in the owner's inbox when that is the Fermix app (M106 §8,
  D12; the message `Gateway.OwnerInboxApproval` hands over, marked
  `owner_inbox`) is answered from the Mac chat or a paired phone, so it goes
  to both, and the paired phones are pushed (`Mobile.push_approval/4`), for
  as long as the card lives: an access confirmation that had no chat of its own, kept as a
  turn's card is, and a heal's proposal for a job (`:job_change`), offered
  and never kept, since its record offers it again after every hello.
  """
  @impl true
  @spec send_approval(Message.t(), map()) :: :ok | {:error, term()}
  def send_approval(%Message{} = message, %{kind: :job_change, text: text, token: token} = spec)
      when is_binary(text) and is_binary(token) do
    %{"approval_id" => approval_id, "ttl_s" => ttl_s} = card = Output.approval(spec)
    :ok = Approvals.offer(Approvals.server(), message.chat_id, card)
    push_approval(message.chat_id, approval_id, ttl_s)
  end

  def send_approval(
        %Message{metadata: %{owner_inbox: true}} = message,
        %{kind: kind, text: text, token: token} = spec
      )
      when kind in [:sandbox, :soul] and is_binary(text) and is_binary(token) do
    %{"approval_id" => approval_id, "ttl_s" => ttl_s} = card = Output.approval(spec)
    :ok = Approvals.announce(Approvals.server(), message.chat_id, card, :all)
    push_approval(message.chat_id, approval_id, ttl_s)
  end

  def send_approval(%Message{} = message, %{kind: kind, text: text, token: token} = spec)
      when kind in [:sandbox, :soul] and is_binary(text) and is_binary(token) do
    Approvals.announce(Approvals.server(), message.chat_id, Output.approval(spec), :companion)
  end

  @doc """
  Deliver a skill proposal to the owner's inbox when that is the Fermix app
  (M106 §8; MILESTONE_26 §6.6): its message as a row of one line that names
  the skill (`SkillCuration.AppCard.row_text/1`), written, announced and
  pushed as any delivery is, then its approval card (kind `skill`), offered to the Mac and
  the phones and never kept, since the proposal's record offers it again
  after every hello. A tap sends the route the card names, the typed
  `/skills approve|deny <token>` path. A row that cannot be written sends no
  card, and the card is not pushed apart from its row: the row's push is the
  proposal's one notification.
  """
  @impl true
  @spec send_proposal(map(), String.t(), String.t()) :: :ok | {:error, term()}
  def send_proposal(%{chat_id: profile_id}, text, token)
      when is_binary(profile_id) and is_binary(text) and text != "" and is_binary(token) and
             token != "" do
    with :ok <- send_message(profile_id, AppCard.row_text(text)) do
      card = text |> AppCard.spec(token) |> Output.approval()
      Approvals.offer(Approvals.server(), profile_id, card)
    end
  end

  # A card in the owner's inbox is pushed to the paired phones while phones
  # are served, as a delivered row is (`push_delivered/4`).
  defp push_approval(profile_id, approval_id, ttl_s) do
    if MobileSupervisor.serving_phones?(),
      do: Mobile.push_approval(profile_id, approval_id, ttl_s),
      else: :ok
  end

  @doc """
  Write one reply or delivery to the timeline and announce it. A request's
  output is fenced by its attempt, a proactive delivery is deduplicated by its
  key, and anything else (a scheduled job's result) is a plain row; whether or
  not a client is connected, the row is the delivery. A delivery, one that
  answers no request, is pushed to the phones as well while their channel
  runs (M56 D9), as one through the phone's own channel is. A reply's
  `:blocks` (M72) are stored and announced with its row, and the links they
  do not draw are previewed, as every row's are. A scheduled job's or a
  cue's message names where it came from in its row's `metadata.origin`
  (`:origin`, `Output.persist_output/5`).
  """
  @impl true
  @spec send_message(String.t(), String.t()) :: :ok | {:error, term()}
  @spec send_message(String.t(), String.t(), Channel.send_opts()) :: :ok | {:error, term()}
  def send_message(profile_id, text, opts \\ [])
      when is_binary(profile_id) and is_binary(text) and is_list(opts) do
    {result, duration_us} =
      Telemetry.timed_us(fn ->
        with :ok <- validate_profile(profile_id),
             {:ok, {status, row}} <-
               Output.persist_text(store(), profile_id, text, Map.new(opts)) do
          announce_written(status, profile_id, row)
          push_delivered(status, profile_id, row, opts)
          preview_written(status, profile_id, row, text, opts)
          {:ok, status}
        end
      end)

    emit_outbound(result, duration_us)
  end

  @doc """
  Write one row of a GPT-Live call to `profile_id`'s timeline (M56 §4.2,
  §4.5): `text` as an assistant text row with no media, its `metadata.call`
  the `call` map (`Protocol.validate_call_metadata/1` is its shape, checked
  here before anything is written). The row is keyed by what it is about, a
  result shown for one task revision being
  `"voice:<uuid>:<task_id>:<revision>"`, the rows of a task that outlives its
  call that key with `:running` or `:done` after it (M56 §4.6), and the call's
  row when it ends `"voice:<uuid>:ended"`, so a repeated write answers the row
  already written
  and announces nothing; a new row is announced to the Mac and the phones like
  any other, and a new task's end (`task_done`, a task that outlived its call:
  nobody is on the call to hear it) is pushed as a delivered row is
  (`Mobile.push_row/3`). `text` past 32 KB is cut at the end, on a character,
  behind `call_row_cut_marker/0`.

  Answers the row, whose `server_seq` the realtime wire's `task` names.
  """
  @spec write_call_row(String.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def write_call_row(profile_id, text, call)
      when is_binary(profile_id) and is_binary(text) and is_map(call) do
    {result, duration_us} =
      Telemetry.timed_us(fn ->
        with :ok <- validate_profile(profile_id),
             :ok <- Protocol.validate_call_metadata(call),
             {:ok, key} <- call_row_key(call),
             attrs = %{proactive_key: key, call: call},
             {:ok, {status, row}} <-
               Output.persist_text(store(), profile_id, call_row_text(text), attrs) do
          announce_written(status, profile_id, row)
          :ok = push_task_end(status, profile_id, call, row)
          {:ok, {status, row}}
        end
      end)

    with {:ok, {status, row}} <- result do
      emit_outbound({:ok, status}, duration_us)
      {:ok, row}
    end
  end

  @doc "What stands at the end of a call row's text that was cut for length."
  @spec call_row_cut_marker() :: String.t()
  def call_row_cut_marker, do: @call_row_cut_marker

  # A task's result shown during its call is keyed by its revision, the two
  # rows of a task that outlives its call by its revision and the event, and
  # the call's one row when it ends by the call alone.
  defp call_row_key(%{"event" => "shared"} = call), do: {:ok, task_row_key(call)}

  defp call_row_key(%{"event" => "task_running"} = call),
    do: {:ok, task_row_key(call) <> ":running"}

  defp call_row_key(%{"event" => "task_done"} = call), do: {:ok, task_row_key(call) <> ":done"}
  defp call_row_key(%{"event" => "ended"} = call), do: {:ok, "voice:#{call["uuid"]}:ended"}

  defp task_row_key(call), do: "voice:#{call["uuid"]}:#{call["task_id"]}:#{call["revision"]}"

  # The one call row a push is for; a repeated write was decided when created.
  defp push_task_end(:created, profile, %{"event" => "task_done"}, row),
    do: Mobile.push_row(profile, row.server_seq, store: store())

  defp push_task_end(_status, _profile, _call, _row), do: :ok

  defp call_row_text(text) when byte_size(text) <= @call_row_max_bytes, do: text

  defp call_row_text(text) do
    Text.truncate_utf8(text, @call_row_max_bytes - byte_size(@call_row_cut_marker)) <>
      @call_row_cut_marker
  end

  @doc """
  Write one picture or file Fermix sends into the timeline and announce it. The
  Mac draws it from the row's media ref, whose bytes it fetches with
  `media_fetch` (protocol 3), and the phones get it as they get one sent through
  their own channel: `Mobile.write_media/4` is the one write for a media reply,
  here through this channel's store, counted as this channel's delivery.
  """
  @impl true
  @spec send_media(String.t(), Reply.media_part()) :: :ok | {:error, term()}
  @spec send_media(String.t(), Reply.media_part(), Channel.send_opts()) :: :ok | {:error, term()}
  def send_media(profile_id, media, opts \\ [])
      when is_binary(profile_id) and is_map(media) and is_list(opts) do
    {result, duration_us} =
      Telemetry.timed_us(fn -> Mobile.write_media(store(), profile_id, media, opts) end)

    emit_outbound(result, duration_us)
  end

  # A row written here is no turn's completion (a slash command's answer, a
  # delivery), so it is announced as a `row`, not a `text_done`, to every
  # watcher of the profile, each wire in its own shape; a row the store
  # deduplicated was announced when it was created.
  defp announce_written(:created, profile, row),
    do: Fanout.announce(profile, Output.row(profile, row))

  defp announce_written(:existing, _profile, _row), do: :ok

  # The phone and the Mac draw one timeline (M56 D9), so a delivery written
  # here reaches the phones as one through the phone's own channel does: its
  # row is pushed while phones are served, and never once it was written with
  # the phone channel switched off (`Mobile.push_row/3`), and the phone's rule
  # decides from there (`Mobile.Push`: nobody for a row already read, and no
  # phone whose connection acknowledged it), so an owner who reads it on the
  # Mac within the wait is not pinged. A reply to a request (a slash
  # command's answer) is its client's, and a row the store deduplicated was
  # pushed when it was written: neither is pushed.
  defp push_delivered(:created, profile, row, opts) do
    if is_nil(Keyword.get(opts, :in_reply_to)),
      do: Mobile.push_row(profile, row.server_seq, store: store()),
      else: :ok
  end

  defp push_delivered(:existing, _profile, _row, _opts), do: :ok

  # A row the store deduplicated was previewed when it was written. A send that
  # asks for no previews (every message a cue run causes, M60 §9.5) fetches
  # nothing it names: the Mac app draws only the previews fetched here.
  defp preview_written(:created, profile, row, text, opts) do
    if Keyword.get(opts, :link_previews) == false do
      :ok
    else
      links = ReplyBlocks.links(text, Keyword.get(opts, :blocks, []))
      LinkPreviews.schedule(profile, row.server_seq, links, store: store())
    end
  end

  defp preview_written(:existing, _profile, _row, _text, _opts), do: :ok

  # One durable timeline row is one delivered outbound message; a row the store
  # deduplicated was counted when it was created.
  defp emit_outbound({:ok, :created}, duration_us) do
    ChannelTelemetry.emit_message(:companion, :outbound, 1, duration_us)
  end

  defp emit_outbound({:ok, :existing}, _duration_us), do: :ok
  defp emit_outbound({:error, reason}, _duration_us), do: {:error, reason}

  # A snapshot that could still become the sentinel waits for the next one: a
  # turn that ends silently never shows a draft, and one that does not loses
  # nothing, since the next snapshot, or its `text_done`, carries the text.
  defp relay(profile_id, turn_id, text) when is_binary(text) do
    if LiveCallTurn.sentinel_prefix?(text),
      do: :ok,
      else: stream(profile_id, turn_id, {:snapshot, text})
  end

  defp stream(profile_id, turn_id, update),
    do: dispatch(@registry, profile_id, {:companion_stream, turn_id, update})

  defp dispatch(registry, profile_id, message) do
    Registry.dispatch(registry, profile_id, fn entries ->
      Enum.each(entries, fn {pid, _value} -> send(pid, message) end)
    end)
  end

  defp message(client_id, profile, text, request_type, event) do
    metadata = %{
      client_msg_id: client_id,
      companion_request_type: request_type,
      turn_id: "turn-" <> client_id
    }

    # What the connection that carried the turn draws, read off the
    # connection, never the payload: each stamp its queued request carries
    # (`ReplyBlocks.draws_stamps_in/1`), its lists and trips once it pulled
    # each index (M85 §07, M89 §06), its events from version 8, and each
    # type sent by name its hello named.
    Message.new!(%{
      id: client_id,
      content: text,
      sender: "Companion owner",
      channel: @channel,
      chat_id: profile,
      reply_target: profile,
      metadata: metadata |> put_caller(event) |> Map.merge(ReplyBlocks.draws_stamps_in(event)),
      attachments: declared_attachments(event)
    })
  end

  # What the request path declared for a `msg`'s `attach_ids`; a `command`
  # and a message with none declare nothing.
  defp declared_attachments(%{payload: payload}), do: Map.get(payload, "attachments", [])

  # Who connected, as the connection read it off the socket's peer
  # (`FermixCore.SocketPeer`), never from the client's payload: a process the
  # daemon started is the agent, and nobody watches a detached one, so
  # `TurnRunner.computer_use_origin/1` labels either turn unattended (SIDE-V1).
  defp put_caller(metadata, %{caller: caller})
       when caller in [:daemon_descendant, :detached, :independent],
       do: Map.put(metadata, :caller, caller)

  defp put_caller(_metadata, %{caller: other}),
    do: raise(ArgumentError, "unknown companion caller #{inspect(other)}")

  defp put_caller(metadata, _event), do: metadata

  @doc "The send options a reply to `message` carries: its turn, request and attempt."
  @spec reply_opts(Message.t()) :: keyword()
  def reply_opts(%Message{} = message),
    do: [
      turn_id: turn_id(message),
      in_reply_to: client_message_id(message),
      attempt: request_attempt(message)
    ]

  defp turn_id(%Message{} = message), do: Turns.turn_id(message)

  defp client_message_id(%Message{} = message),
    do: Map.get(message.metadata, :client_msg_id) || message.id

  defp request_attempt(%Message{metadata: metadata}), do: Map.get(metadata, :companion_attempt)

  defp profile(payload) do
    with {:ok, profile} <- required(payload, "profile_id"),
         :ok <- validate_profile(profile) do
      {:ok, profile}
    end
  end

  defp validate_profile(@profile), do: :ok
  defp validate_profile(_profile), do: {:error, :unsupported_profile}

  defp command_text(payload) do
    with {:ok, name} <- required(payload, "name"),
         true <- Regex.match?(~r/^[a-z][a-z0-9_]*$/, name) do
      args = Map.get(payload, "args", "")

      if is_binary(args),
        do: {:ok, String.trim("/#{name} #{args}")},
        else: {:error, :invalid_command}
    else
      _other -> {:error, :invalid_command}
    end
  end

  defp required(payload, key) do
    case Map.get(payload, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _other -> {:error, {:missing_field, key}}
    end
  end

  defp binary(payload, key) do
    case Map.get(payload, key) do
      value when is_binary(value) -> {:ok, value}
      _other -> {:error, {:invalid_field, key}}
    end
  end

  @doc "The timeline this channel writes through (a test injects another)."
  @spec store() :: module()
  def store, do: Application.get_env(:fermix_channels, :companion_store, Timeline)
end
