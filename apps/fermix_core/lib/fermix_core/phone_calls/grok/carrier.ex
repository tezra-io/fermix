defmodule FermixCore.PhoneCalls.Grok.Carrier do
  @moduledoc """
  What the phone leg's events (`PhoneCalls.PhoneLeg`) mean on a Grok call,
  pure: before the call request has left, the create's answer; after it,
  the seam's events (`PhoneCalls.CallTransport`). `Grok.Voice` is the same
  for the voice's side.

  Before `trying` nothing is placed but what the leg proves. A `failed`
  whose request never left, or a leg gone before its dial was written
  (`{:dialed, _}` not yet said), placed no call: `{:not_sent, reason}`.
  Anything else (a failure of a request that left, an end, a leg gone after
  its dial was written) may have placed one: `{:unknown, reason}`.

  After `trying`, a final answer that the called party's line was busy (SIP
  486 or 600) or that they declined the call (603) is no failure: the call
  ended as one nobody answered does (M108 §08), and is the confirmed end
  alone, a `session_closed` for `busy` or `declined`. Every other `failed` is
  the seam's `call_failed`, with the carrier's status and its own words, and
  the failures that prove no call exists (`rejected`, `unauthorized`,
  `unreachable`: the carrier's final answer, or a request that never left)
  are followed by a `session_closed`, so the worker records a confirmed end.
  The others (no final answer at all, a connection lost before one, a call
  answered whose audio the helper could not carry and ended at once) prove
  nothing about the carrier's side and close nothing: the worker settles
  them as unconfirmed.

  An `ended` closes the session only where the carrier confirmed it:
  `remote` is `remote_hangup`; `local` acknowledged is the word of whoever
  asked for the hang-up (`close_requested` for the worker, or the bridge's
  own cause); `limit` acknowledged, the helper's own bound, is `expired`.
  An end the carrier did not acknowledge, and a lost signalling connection,
  close nothing.
  """

  alias FermixCore.PhoneCalls.CallTransport
  alias FermixCore.PhoneCalls.PhoneLeg
  alias FermixCore.PhoneCalls.PhoneLeg.Protocol

  # The failures whose answer proves the carrier holds no call.
  @no_call [:rejected, :unauthorized, :unreachable]
  # The carrier's final answers that end a call the called party did not
  # take: Busy Here and Busy Everywhere, then Decline.
  @busy [486, 600]
  @declined [603]

  @typedoc "The word a session closed for, as the seam's `session_closed` carries it."
  @type closed_reason :: String.t()

  @doc """
  The create's answer for a leg event before `trying`; `dialed?` says
  whether the leg had said `{:dialed, _}`.
  """
  @spec unplaced(PhoneLeg.event(), boolean()) :: {:not_sent, term()} | {:unknown, term()}
  def unplaced({:failed, %{sent: false, reason: reason}}, dialed?) when is_boolean(dialed?),
    do: {:not_sent, {:carrier, reason}}

  def unplaced({:down, reason}, false), do: {:not_sent, {:phone_leg_down, reason}}
  def unplaced({:down, reason}, true), do: {:unknown, {:phone_leg_down, reason}}

  def unplaced({:failed, %{reason: reason}}, dialed?) when is_boolean(dialed?),
    do: {:unknown, {:carrier, reason}}

  def unplaced({:ended, %{by: by}}, dialed?) when is_boolean(dialed?),
    do: {:unknown, {:ended_before_trying, by}}

  @doc "The seam's progress event for the leg's `:ringing` or `:answered`."
  @spec progress(:ringing | :answered, String.t()) :: CallTransport.event()
  def progress(kind, session_id) when kind in [:ringing, :answered] and is_binary(session_id),
    do: {kind, %{session_id: session_id, event_id: nil}}

  @doc """
  The seam's events for a `failed` after `trying`: a busy line or a declined
  call's `session_closed` alone; else `call_failed`, then `session_closed`
  when the failure proves no call exists. `seconds` is how long the voice
  session was connected.
  """
  @spec failed(String.t(), Protocol.failed(), number()) :: [CallTransport.event(), ...]
  def failed(session_id, %{reason: :rejected, status: status}, seconds)
      when is_binary(session_id) and status in @busy,
      do: [closed("busy", seconds)]

  def failed(session_id, %{reason: :rejected, status: status}, seconds)
      when is_binary(session_id) and status in @declined,
      do: [closed("declined", seconds)]

  def failed(session_id, %{reason: reason, status: status, detail: detail}, seconds)
      when is_binary(session_id) and is_number(seconds) do
    failure =
      {:call_failed,
       %{
         session_id: session_id,
         code: code(status, reason),
         message: words(status, detail),
         param: nil,
         event_id: nil
       }}

    if reason in @no_call, do: [failure, closed("call_failed", seconds)], else: [failure]
  end

  @doc """
  The word an `ended` closes the session for, or `nil` when the carrier did
  not confirm the end. `asked` is the word of whoever asked the leg to hang
  up (`nil` when nobody did).
  """
  @spec closed_reason(Protocol.ended(), closed_reason() | nil) :: closed_reason() | nil
  def closed_reason(%{by: :remote, acknowledged: true}, _asked), do: "remote_hangup"

  def closed_reason(%{by: :local, acknowledged: true}, asked) when is_binary(asked),
    do: asked

  def closed_reason(%{by: :limit, acknowledged: true}, _asked), do: "expired"
  def closed_reason(%{acknowledged: false}, _asked), do: nil

  @doc "The seam's `session_closed` for `reason`, after `seconds` of the voice session."
  @spec closed(closed_reason(), number()) :: CallTransport.event()
  def closed(reason, seconds) when is_binary(reason) and is_number(seconds) and seconds >= 0,
    do: {:session_closed, %{reason: reason, seconds: seconds, event_id: nil}}

  @doc "The seam's acknowledgement of the key the leg sent as `id`."
  @spec key_sent(String.t(), String.t()) :: CallTransport.event()
  def key_sent(id, key) when is_binary(id) and is_binary(key),
    do: {:dtmf_sent, %{key: key, client_event_id: id, event_id: nil}}

  @doc """
  The seam's refusal of the key the leg could not send as `id`, naming it as
  `Call.Keypad` matches a refusal: the helper's reason is its code.
  """
  @spec key_failed(String.t(), Protocol.key_failure()) :: CallTransport.event()
  def key_failed(id, reason) when is_binary(id) and is_atom(reason) do
    {:vendor_error,
     %{
       type: "key_failed",
       code: Atom.to_string(reason),
       message: nil,
       param: nil,
       client_event_id: id,
       event_id: nil
     }}
  end

  # The carrier's final status where it gave one, else the helper's word for
  # what happened.
  defp code(status, _reason) when is_integer(status), do: Integer.to_string(status)
  defp code(nil, reason), do: Atom.to_string(reason)

  # The carrier's own words, its status before them as a status line puts it.
  defp words(nil, ""), do: nil
  defp words(nil, detail), do: detail
  defp words(status, ""), do: Integer.to_string(status)
  defp words(status, detail), do: "#{status} #{detail}"
end
