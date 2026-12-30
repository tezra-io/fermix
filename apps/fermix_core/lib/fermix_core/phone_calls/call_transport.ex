defmodule FermixCore.PhoneCalls.CallTransport do
  @moduledoc """
  What a phone call's worker (`PhoneCalls.Call`) does on the wire, as one
  seam: the callbacks below, the shapes they take and answer, the events a
  call's connection reports, and the one dispatch the Manager's cleanup
  needs. Each certified profile names its transport (`CarrierProfile`'s
  `transport`), and a worker reaches its engine only through the transport
  its row's profile names; `OpenAILive.Transport` is GPT-Live's and
  `Grok.Transport` Grok's. A test hands the worker a fake that implements the
  same callbacks and can reach no network.

  Every call through a transport is one attempt: `create_session/2` places
  at most one call and is never repeated, `hangup/3` sends one request, and
  a call's connection never reconnects. Whether another hangup follows one
  is its senders' one rule (`hangup_again?/1`), never a transport's.
  Credentials are arguments, resolved by
  the worker at the moment of the I/O; no transport reads or keeps them, and
  no word its engine says reaches the worker holding one.

  `opts` are the transports' wiring, decided once by the composition root
  (`FermixCore.Application.phone_call_transport_opts/2`) and handed whole to
  every call's worker and to the Manager's cleanup: one flat keyword, each
  transport taking its own keys from it. `refused: reason` applies to every
  transport: a build that must place no call (a test build, or a development
  build whose eval fixture origin is set and not honoured) sends nothing, so
  every create and hangup is `{:error, {:not_sent, reason}}` and every attach
  `{:error, reason}`, and the vendor is never the fallback. `wired/1` is that
  one check, for every transport to make before any I/O.

  An API key is sent as a bearer token, whatever the engine, so what such a
  header can carry is one rule here (`sendable_api_key?/1`), shared by every
  transport and by `PhoneCalls.Readiness`.

  ## Results

  A create (`t:create_result/0`) and a hangup (`t:hangup_result/0`) answer
  in one vocabulary: `{:rejected, status, vendor}` when the provider's own
  answer proves it did not act, `{:not_sent, reason}` when the request
  provably never left (and may be sent again), `{:unknown, reason}` for
  anything else, which may have reached the provider. `vendor` is the
  provider's own words (`t:vendor/0`), and `status` the HTTP status they came
  with, `nil` when they came with none (a voice vendor's error event on a
  socket, where a create answers from a process of Fermix's own). A created
  session is known by its `session_id` alone, kept exactly as the provider
  gave it; a transport that knows the carrier's own id for the call adds it
  as `carrier_call_id`, kept as the carrier gave it and never derived from
  the session id. A hangup that had nothing to end is `{:ok, {:already_ended,
  status, vendor}}` (`status` `nil` too when no provider answered it), which
  is not proof that the call ended. A hangup's two senders, the worker and
  the Manager's cleanup, take its answer in through `hangup_answer/1` and
  `cleanup_answer/1`: one outside this vocabulary is a transport's defect,
  read as `{:unknown, _}` and logged, never a crash of the process that
  holds the call.

  ## The call's connection

  `attach/3` starts the call's connection, linked to the worker, and returns
  at once. Every message it sends its owner is `t:message/0`,
  `{:phone_call_transport, connection_pid, payload}`:

    * `:attached` — the connection is up. Events follow.
    * `{:attach_failed, reason}` — it never came up.
    * `{:event, event}` — one event, in arrival order, each at most once.
    * `{:invalid_frame, description}` — something that was no event, with a
      bounded description and never the raw frame.
    * `{:closed, reason}` — the connection ended. Whether a `session_closed`
      event came before it is what tells a confirmed end from an unconfirmed
      one.

  The connection exits after `{:attach_failed, _}` or `{:closed, _}`, its
  message always arriving before the exit signal, so the worker traps exits
  and acts on the message. `stop/1` ends one that did not attach in time,
  with no exit signal after it.

  ## Events

  Each event is one tuple of the vocabulary below (`t:event/0`). A transport
  never reorders events, never fills a missing field with a made-up value (a
  missing offset is `nil`, never `0`) and never infers a transition the
  provider did not state: `answered` with no `ringing` before it stays
  exactly that. Every map carries the provider's `event_id`, `nil` when it
  gave none.

    * `{:ringing, %{session_id, event_id}}` — the carrier reports ringing or
      early media.
    * `{:answered, %{session_id, event_id}}` — the outbound leg answered and
      media is established. Answered says nothing about who answered (a
      person, a menu, voicemail).
    * `{:call_failed, %{session_id, code, message, param, event_id}}` — the
      call's setup failed after the session started, in the provider's words
      (on a transport that dials the carrier itself, the carrier's: its final
      status and its reason phrase). A transport that found the failure
      itself, with no answer in anyone's words, adds `reason`, one of this
      seam's words, and carries no `code` or `message`:
      `carrier_unanswered` (the call request left and the carrier never
      answered it), `carrier_connection_lost` (the connection to the carrier
      dropped before its answer), `encryption_not_agreed` and
      `audio_not_agreed` (the carrier answered with audio, or encryption for
      it, the call could not carry, so it was hung up at once). None proves
      the call is gone. Any other `reason` reads as the provider's own
      failure (`Call.Ending.failed_cause/1`).
    * `{:remote_speech_started, %{event_id}}` — the called party began to
      speak. It carries no words: theirs follow in `:remote` transcript
      fragments, which a transport whose engine transcribes an utterance only
      once it ends (Grok's) sends only then. A transport that knows when the
      called party starts speaking reports it once per utterance and never
      before `answered`; one whose transcript streams as they speak
      (GPT-Live's) never does.
    * `{:transcript, %{speaker, text, start_ms, end_ms, event_id}}` — one
      transcript fragment, verbatim: `:remote` for what the voice heard on the
      call, `:assistant` for what it said. A fragment is not a complete turn
      and may contain recognition mistakes.
    * `{:delegation, %{id, target, offset_ms, event_id}}` — the voice hands a
      request to Fermix. It carries no request text; the request is in the
      transcript. Only a `target` of `nil` or `"client"` is Fermix's to
      answer.
    * `{:finish, %{reason, event_id}}` — the voice itself ended the
      conversation, for one of the reasons a call ends on
      (`CallControls.finish_reasons/0`: `:done`, `:needs_owner`,
      `:cannot_proceed`, `:voicemail`), and whatever it said last has been
      played to the called party: the transport sends it only then. Any
      other `reason` is a malformed event.
    * `{:usage, %{seconds, cumulative: true, context_usage_ratio, event_id}}`
      — `seconds` is the running total: it replaces the previous value, never
      adds to it.
    * `{:dtmf_sent, %{key, client_event_id, event_id}}` — the acknowledgement
      of one keypad press; `client_event_id` is the id `send_dtmf/2` answered.
    * `{:dtmf_received, %{key, event_id}}` — the called party pressed a key.
    * `{:append_acked, %{kind, client_event_id, event_id}}` — the
      acknowledgement of something sent to the voice; `kind` is
      `:instructions`, `:thinking` or `:commentary`.
    * `{:session_started, %{session_id, expires_at, event_id}}` — the session
      started; `expires_at` is Unix seconds.
    * `{:session_closed, %{reason, seconds, event_id}}` — the provider closed
      the session, the only event that confirms the call ended. `seconds` is
      the final cumulative usage, `nil` when absent. `reason` is one of this
      seam's words, which `Call.Ending` reads: `remote_hangup` (the called
      party hung up), `close_requested` (Fermix asked), `expired` (the
      provider's own limit on a call), `connection_lost` (the provider lost
      the call) and `content` (closed for what was said); any other reason
      reads as a close the provider did not explain. A transport that
      carries the call's audio itself hangs up on its own for three causes,
      each with its own word: `voice_lost` (the voice's own connection
      dropped mid-call), `no_media` (the call was answered and no audio
      arrived from the carrier) and `voice_overrun` (the voice produced more
      speech than the call's play queue may hold); and it closes a call the
      carrier refused as `call_failed`, after the `call_failed` event that
      says why, and one whose called party's line was `busy`, or who
      `declined` it, under those words alone: the call ended unanswered, as
      it does when nobody picks up.
    * `{:vendor_error, %{type, code, message, param, client_event_id, event_id}}`
      — an error in the provider's words. `client_event_id` names what it
      refuses (a keypad press, something sent to the voice). A refusal that
      is no provider's words (a key a transport that carries the keypad
      itself could not send) names its reason in `type` and carries no
      `code` or `message`, so the words the worker keeps stay the provider's.
    * `{:malformed, type, event}` — an event of a known type without the field
      needed to act on it, or one with no type.
    * `{:unknown, type, event}` — every other event: kept observable, never a
      transition.

  ## What readiness asks

  `PhoneCalls.Readiness` asks the chosen profile's transport, before any call
  is asked for, the two things only the transport knows: whether everything
  a call dials would go around the network proxy (`c:route/1`, the very
  check its `create_session/2` makes before it sends), and whether this
  install carries the phone helper its calls run on (`c:phone_helper?/1`,
  `true` for a transport whose calls run on none).

  ## The Manager's cleanup

  `cleanup_hangup/2` is the `:hangup` function `PhoneCalls.Manager` runs for a
  row no live worker owns: the row's own profile names the transport, and
  that transport's `c:cleanup_hangup/2` sends one hangup of the known
  session, its credentials resolved when it runs. A row whose profile this
  engine does not know is refused, never sent through another transport.

  ## A transport's own processes

  A transport whose calls run in processes of its own (Grok's, which carries
  each call's audio) names them in the optional `c:children/1`, and
  `children/1` here is every certified profile's, which
  `PhoneCalls.Supervisor` starts with the phone-call subtree, over the same
  wiring `opts`.
  """

  require Logger

  alias FermixCore.PhoneCalls.Call.Printable
  alias FermixCore.PhoneCalls.CallControls
  alias FermixCore.PhoneCalls.CarrierProfile

  # A bearer token is printable ASCII with no space: the only bytes an HTTP/1
  # header value, and a WebSocket's unchecked upgrade request, can carry.
  @api_key_shape ~r/\A[\x21-\x7E]+\z/

  @typedoc "A call's credentials, as the worker resolves them for one I/O."
  @type credentials :: %{
          required(:api_key) => String.t(),
          required(:sip_password) => String.t(),
          optional(atom()) => term()
        }

  @typedoc """
  Everything one create needs, explicit: the key it authenticates with, the
  model and voice the row was admitted with, the telephone instructions, the
  texts the session knows from its start (`PhoneCalls.Prompt`'s `context`:
  on GPT-Live the brief, then how the call opens; none on Grok, whose
  instructions end with both), the number dialed and the owner's
  connection it is dialed through, and the call's telemetry identifiers
  (`session_id`, and `parent_session`, the turn that asked for the call), for
  a transport whose engine calls a model provider itself and reports each
  such call correlated to this one.
  """
  @type create_request :: %{
          api_key: String.t(),
          model: String.t(),
          voice: String.t(),
          instructions: String.t(),
          context: [String.t()],
          destination: String.t(),
          caller_number: String.t(),
          sip_username: String.t(),
          sip_password: String.t(),
          session_id: String.t(),
          parent_session: String.t() | nil
        }

  @typedoc """
  The provider's own words: each `nil` when it gave none, and `param`, the
  field it named, only when it named one.
  """
  @type vendor :: %{
          required(:message) => String.t() | nil,
          required(:code) => String.t() | nil,
          required(:type) => String.t() | nil,
          optional(:param) => String.t()
        }

  @type created :: %{
          required(:session_id) => String.t(),
          optional(:carrier_call_id) => String.t(),
          optional(atom()) => term()
        }

  @typedoc "The HTTP status a provider's words came with, `nil` when they came with none."
  @type status :: pos_integer() | nil

  @type create_result ::
          {:ok, created()}
          | {:error, {:rejected, status(), vendor()}}
          | {:error, {:not_sent, term()}}
          | {:error, {:unknown, term()}}

  @type hangup_result ::
          {:ok, :accepted}
          | {:ok, {:already_ended, status(), vendor()}}
          | {:error, {:rejected, pos_integer(), vendor()}}
          | {:error, {:not_sent, term()}}
          | {:error, {:unknown, term()}}

  @type cleanup_result ::
          :ok
          | {:error,
             {:not_sent, term()} | {:unknown, term()} | {:rejected, pos_integer(), vendor()}}

  @typedoc "`{:ok, event_id}` once sent; otherwise whether it provably never left."
  @type send_result :: {:ok, String.t()} | {:error, {:not_sent, term()} | {:unknown, term()}}

  @type event_id :: String.t() | nil
  @type speaker :: :remote | :assistant
  @type append_kind :: :instructions | :thinking | :commentary

  @type event ::
          {:ringing, %{session_id: String.t() | nil, event_id: event_id()}}
          | {:answered, %{session_id: String.t() | nil, event_id: event_id()}}
          | {:remote_speech_started, %{event_id: event_id()}}
          | {:call_failed, map()}
          | {:transcript,
             %{
               speaker: speaker(),
               text: String.t(),
               start_ms: non_neg_integer() | nil,
               end_ms: non_neg_integer() | nil,
               event_id: event_id()
             }}
          | {:delegation,
             %{
               id: String.t(),
               target: String.t() | nil,
               offset_ms: non_neg_integer() | nil,
               event_id: event_id()
             }}
          | {:finish, %{reason: CallControls.finish_reason(), event_id: event_id()}}
          | {:usage,
             %{
               seconds: number(),
               cumulative: true,
               context_usage_ratio: number() | nil,
               event_id: event_id()
             }}
          | {:dtmf_sent,
             %{key: String.t() | nil, client_event_id: event_id(), event_id: event_id()}}
          | {:dtmf_received, %{key: String.t() | nil, event_id: event_id()}}
          | {:append_acked,
             %{kind: append_kind(), client_event_id: event_id(), event_id: event_id()}}
          | {:session_started, map()}
          | {:session_closed,
             %{reason: String.t() | nil, seconds: number() | nil, event_id: event_id()}}
          | {:vendor_error, map()}
          | {:malformed, String.t() | nil, map()}
          | {:unknown, String.t(), map()}

  @type payload ::
          :attached
          | {:attach_failed, term()}
          | {:event, event()}
          | {:invalid_frame, term()}
          | {:closed, term()}

  @typedoc "What a call's connection sends its owner."
  @type message :: {:phone_call_transport, pid(), payload()}

  @doc "Places the call: one create, never retried."
  @callback create_session(create_request(), opts :: keyword()) :: create_result()

  @doc """
  Starts the call's connection to `session_id`, linked to the caller, which
  receives `t:message/0`s.
  """
  @callback attach(session_id :: String.t(), credentials(), opts :: keyword()) ::
              {:ok, pid()} | {:error, term()}

  @doc "The bound on a whole attach, which the worker times."
  @callback attach_deadline_ms() :: pos_integer()

  @doc "Presses one keypad key, once."
  @callback send_dtmf(connection :: pid(), key :: String.t()) ::
              send_result() | {:error, :invalid_dtmf_key}

  @doc "Something for the voice to say: a delegation's result, or with `nil` for the whole call."
  @callback send_commentary(connection :: pid(), delegation_id :: String.t() | nil, String.t()) ::
              send_result()

  @doc "Closes the connection normally. Not ending the call: that is `c:hangup/3`."
  @callback close(connection :: pid()) :: :ok

  @doc "Stops a connection that never attached in time; no exit signal follows."
  @callback stop(connection :: pid()) :: :ok

  @doc """
  Asks to end the call `session_id` names: one request, never retried here.
  Whether another follows it is `hangup_again?/1`'s, by its answer.
  """
  @callback hangup(session_id :: String.t(), credentials(), opts :: keyword()) ::
              hangup_result()

  @doc """
  One hangup of a known session no worker owns, its credentials resolved
  now: `:ok` when the provider accepted it or said there was nothing to hang
  up; otherwise the error.
  """
  @callback cleanup_hangup(session_id :: String.t(), opts :: keyword()) :: cleanup_result()

  @doc """
  Whether a call placed now could reach everything it dials directly, over
  `opts` (`:egress`, the active one by default): `:ok`, or `{:error,
  {:not_sent, :proxy_unsupported_transport}}` when the network proxy would
  carry one of them, which a call's connection cannot go through. The check
  `c:create_session/2` makes before it sends.
  """
  @callback route(opts :: keyword()) :: :ok | {:error, {:not_sent, :proxy_unsupported_transport}}

  @doc """
  Whether this install carries the phone helper this transport's calls run
  on, as the helper's own start plans it (`PhoneCalls.PhoneLeg.available?/1`);
  `true` for a transport whose calls run on none.
  """
  @callback phone_helper?(opts :: keyword()) :: boolean()

  @doc """
  The processes this transport's calls run in, as child specs the phone-call
  subtree starts over the wiring `opts` (the module doc's last section).
  """
  @callback children(opts :: keyword()) :: [Supervisor.child_spec()]

  @optional_callbacks children: 1

  @doc """
  Whether the composition root wired this transport to send at all: `:ok`,
  or `{:error, {:not_sent, reason}}` when `opts` carry `refused: reason` (see
  the module doc). Every transport asks it before any I/O, so a refused
  build sends nothing and reads no key.
  """
  @spec wired(keyword()) :: :ok | {:error, {:not_sent, term()}}
  def wired(opts) when is_list(opts) do
    case Keyword.fetch(opts, :refused) do
      {:ok, reason} -> {:error, {:not_sent, reason}}
      :error -> :ok
    end
  end

  @doc """
  Whether `key` can be sent as a bearer token at all: printable ASCII with no
  space. A stored key with a trailing line break is the common failure; every
  transport refuses such a key before any request (`{:not_sent, {:invalid,
  :api_key}}`, or before it dials) rather than have its HTTP or WebSocket
  client raise, whose error would quote it back, and `PhoneCalls.Readiness`
  names it before a call is asked for.
  """
  @spec sendable_api_key?(term()) :: boolean()
  def sendable_api_key?(key), do: is_binary(key) and Regex.match?(@api_key_shape, key)

  @doc """
  Whether another hangup request may follow `answer`, a worker's hangup's
  (`t:hangup_result/0`) or the Manager's cleanup's (`t:cleanup_result/0`):
  the one rule both senders keep, by the answer's kind and never by the
  engine.

    * Accepted (`{:ok, :accepted}`: OpenAI's 2xx; on Grok a bridge whose
      call is up, a repeat included) or already over (`{:ok,
      {:already_ended, _, _}}`: OpenAI's 404, 409 or 410 in its own
      envelope; on Grok a bridge that is gone). The cleanup's `:ok` is
      either. No: an accepted request is not repeated, and only the call's
      `session_closed` proves it ended.
    * Refused (`{:rejected, _, _}`: OpenAI's other 4xx, or a 5xx but 504 in
      its envelope; never on Grok), unknown (`{:unknown, _}`: OpenAI's 504, a
      5xx without its envelope, a lost answer or a timeout; on Grok a bridge
      that did not answer in time or went down meanwhile) or never left
      (`{:not_sent, _}`: a wiring that refuses, a key or an argument no
      request could carry, no connection to send it on, a count the store
      did not take). Yes.

  How many follow is `Limits.max_hangup_requests/0` in all, each counted on
  the row first. It takes an answer of the seam and nothing else: a sender
  reads what a transport answered through `hangup_answer/1` or
  `cleanup_answer/1` first.
  """
  @spec hangup_again?(hangup_result() | cleanup_result()) :: boolean()
  def hangup_again?(:ok), do: false
  def hangup_again?({:ok, :accepted}), do: false
  def hangup_again?({:ok, {:already_ended, _status, _vendor}}), do: false
  def hangup_again?({:error, {:rejected, _status, _vendor}}), do: true
  def hangup_again?({:error, {kind, _reason}}) when kind in [:unknown, :not_sent], do: true

  @doc """
  What a transport answered a worker's `c:hangup/3`, as the worker takes it
  in: the answer itself when it is one of `t:hangup_result/0`. Anything else
  is an answer no transport of this seam may give. What became of that
  request is not known, so it is read as unknown, `{:error, {:unknown,
  {:unexpected_answer, shape}}}` (`shape` the answer by its codes alone,
  `Call.Printable.reason/1`), and logged as an error: the worker holds the
  call, and a transport's defect must not be its crash.
  """
  @spec hangup_answer(term()) :: hangup_result()
  def hangup_answer({:ok, :accepted} = answer), do: answer

  def hangup_answer({:ok, {:already_ended, status, _vendor}} = answer)
      when is_integer(status) or is_nil(status),
      do: answer

  def hangup_answer(answer), do: failed_answer(answer)

  @doc """
  What the Manager's cleanup answered (`c:cleanup_hangup/2`), as the Manager
  takes it in: one of `t:cleanup_result/0`, or, as `hangup_answer/1` reads
  a worker's, unknown. The Manager holds every call.
  """
  @spec cleanup_answer(term()) :: cleanup_result()
  def cleanup_answer(:ok), do: :ok
  def cleanup_answer(answer), do: failed_answer(answer)

  defp failed_answer({:error, {:rejected, status, _vendor}} = answer)
       when is_integer(status) or is_nil(status),
       do: answer

  defp failed_answer({:error, {kind, _reason}} = answer) when kind in [:unknown, :not_sent],
    do: answer

  defp failed_answer(other) do
    shape = Printable.reason(other)
    Logger.error("phone call hang-up answered outside the transport seam: #{inspect(shape)}")
    {:error, {:unknown, {:unexpected_answer, shape}}}
  end

  @doc """
  The child specs of every certified profile's transport that names
  processes of its own (`c:children/1`), each transport once, over the
  wiring `opts`.
  """
  @spec children(keyword()) :: [Supervisor.child_spec()]
  def children(opts) when is_list(opts) do
    CarrierProfile.all()
    |> Enum.map(& &1.transport)
    |> Enum.uniq()
    |> Enum.filter(&(Code.ensure_loaded?(&1) and function_exported?(&1, :children, 1)))
    |> Enum.flat_map(& &1.children(opts))
  end

  @doc """
  The Manager's cleanup for `row`, a known session no worker owns: one
  hangup through the transport its own profile names (`CarrierProfile`),
  over the wiring `opts`. `:ok` when the provider accepted it or said there
  was nothing to hang up (which is not proof that the call ended); otherwise
  the error. A hangup that was never sent (a refused transport, a key that
  does not resolve, an argument no request could carry, a profile this
  engine does not know) is `{:error, {:not_sent, reason}}`; every other error
  may have reached the provider.
  """
  @spec cleanup_hangup(map(), keyword()) :: cleanup_result()
  def cleanup_hangup(%{carrier_profile: profile_id, provider_session_id: session_id}, opts)
      when is_binary(session_id) and session_id != "" and is_list(opts) do
    case CarrierProfile.fetch(profile_id) do
      {:ok, profile} -> profile.transport.cleanup_hangup(session_id, opts)
      :error -> {:error, {:not_sent, {:unknown_carrier_profile, profile_id}}}
    end
  end
end
