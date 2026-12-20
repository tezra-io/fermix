defmodule FermixCore.Realtime.LiveFrames do
  @moduledoc """
  The companion frames a call on a task engine sends, GPT Live's and Grok's,
  built in one place.

  These payloads ARE the local wire contract (`Protocol` v3, exported in
  `priv/realtime/`), and `fermix-macos` vendors that contract by checksum. So
  every vocabulary word a Live call can emit — a `state` value, a `task` status,
  an `error` kind — is enumerated here and guarded: an undocumented word fails
  loud at the boundary instead of reaching a companion that renders it as
  nothing.

  Frames are compacted: a key whose value is `nil` is ABSENT, because the schema
  distinguishes "unknown" (no `provider_session_id` yet) from a null, and the
  companion decodes optional fields, not nullable ones.
  """

  alias FermixCore.Realtime.LiveText

  # Documented in PROTOCOL.md. The vocabulary is open and additive there, which
  # is exactly why a new value must be added deliberately rather than typed at a
  # call site: an unknown value renders as idle on every shipped companion.
  @states ~w(idle listening speaking muted thinking reconnecting)
  @task_statuses ~w(pending running completed failed cancelled)
  @speakers ~w(user assistant)
  @conversations ~w(chat private)
  # Why the daemon ended a call itself (v5, M96): a normal end, never a failure.
  @end_reasons [:goodbye]

  # The wire's own bound on `task.summary`.
  @summary_max_chars 240

  # The wire's own bound on `audio_delta.playback_id`, the one `Protocol` holds
  # a companion's `playback_progress` to.
  @playback_id_max_bytes 64

  @doc "Turn or session state."
  @spec state(String.t()) :: map()
  def state(value) when value in @states, do: %{type: "state", state: value}

  @doc "One chunk of generated speech, base64 as the provider sent it."
  @spec audio_delta(String.t()) :: map()
  def audio_delta(audio) when is_binary(audio), do: %{type: "audio_delta", audio: audio}

  @doc """
  One chunk of generated speech under its call-local playback id (v3, Grok):
  the id the companion reports `playback_progress` against. Bounded as the
  daemon bounds the id a companion echoes back, so it can never mint one it
  would then refuse.
  """
  @spec audio_delta(String.t(), String.t()) :: map()
  def audio_delta(audio, playback_id)
      when is_binary(audio) and is_binary(playback_id) and playback_id != "" and
             byte_size(playback_id) <= @playback_id_max_bytes,
      do: %{type: "audio_delta", audio: audio, playback_id: playback_id}

  @doc "Drop whatever is queued for playback right now."
  @spec playback_stop() :: map()
  def playback_stop, do: %{type: "playback_stop"}

  @doc "One verbatim transcript fragment."
  @spec caption(String.t(), String.t(), non_neg_integer(), non_neg_integer()) :: map()
  def caption(speaker, delta, start_ms, end_ms)
      when speaker in @speakers and is_binary(delta) and
             is_integer(start_ms) and start_ms >= 0 and
             is_integer(end_ms) and end_ms >= 0 do
    %{type: "caption", speaker: speaker, delta: delta, start_ms: start_ms, end_ms: end_ms}
  end

  @doc """
  The provider session is up and the call can carry audio.

  `call_uuid` is the call's durable identity, the key of its record; `call_id`
  stays the trace session id. Every frame of the call that names it carries
  the same UUID. `conversation` says whether the call's hand-offs join the
  chat (`"chat"`) or keep to a conversation of the call's own (`"private"`,
  M56 §5), so a client can say a private call is not kept in the chat.
  `tasks_outlive_call` follows from it (M56 §4.6): a task still running when a
  call in the chat ends finishes into the chat, and a private call's tasks
  end with the call. `seen_by` says who reads what a camera or a shared
  screen shows (Realtime v6, M117): `"agent"`, at a hand-off, on a task
  engine whose voice sees nothing; `"voice"` on a GPT-Live 1.2 call on the
  WebRTC connection, whose voice sees the stills itself and whose agent still
  reads the newest at a hand-off (M117 Stage 3). It is absent (`nil`) on a
  call that can show nothing, so a client shows its camera and screen
  controls only when it is there. `window_control` is `true` when the call
  offers window control (Realtime v7, M119, `Realtime.WindowControl`), and
  absent (`nil`) otherwise, so a client shows its picker only when it is
  there and an older client's frame stays as it was.
  """
  @spec call_ready(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          integer() | nil,
          String.t() | nil,
          true | nil
        ) :: map()
  def call_ready(
        engine,
        call_id,
        call_uuid,
        conversation,
        provider_session_id,
        expires_at,
        seen_by,
        window_control \\ nil
      )
      when is_binary(engine) and is_binary(call_id) and is_binary(call_uuid) and
             conversation in @conversations and seen_by in [nil, "agent", "voice"] and
             window_control in [nil, true] do
    compact(%{
      type: "call_ready",
      engine: engine,
      call_id: call_id,
      call_uuid: call_uuid,
      conversation: conversation,
      tasks_outlive_call: conversation == "chat",
      provider_session_id: provider_session_id,
      expires_at: expires_at,
      captions: true,
      seen_by: seen_by,
      window_control: window_control
    })
  end

  @doc """
  One backend delegation's lifecycle. `summary` is bounded to the wire's
  limit. `server_seq` names the chat row its result was shown at (M56 §4.5),
  absent when nothing was shown. `detached?` marks the one frame the session
  sends, as its call ends, for a task that is still `running` and will
  finish into the chat instead (M56 §4.6); absent on every other frame.
  """
  @spec task(
          String.t(),
          String.t(),
          pos_integer(),
          String.t(),
          String.t() | nil,
          pos_integer() | nil,
          boolean()
        ) :: map()
  def task(
        call_uuid,
        delegation_id,
        revision,
        status,
        summary,
        server_seq \\ nil,
        detached? \\ false
      )
      when is_binary(call_uuid) and is_binary(delegation_id) and delegation_id != "" and
             is_integer(revision) and revision >= 1 and status in @task_statuses and
             (is_nil(server_seq) or (is_integer(server_seq) and server_seq > 0)) do
    compact(%{
      type: "task",
      call_uuid: call_uuid,
      delegation_id: delegation_id,
      revision: revision,
      status: status,
      summary: LiveText.summary(summary, @summary_max_chars),
      server_seq: server_seq,
      detached: detached(detached?, status)
    })
  end

  # Only a task still running is handed over; the flag is absent otherwise.
  defp detached(false, _status), do: nil
  defp detached(true, "running"), do: true

  @doc """
  The call's spend, from `LiveLedger.usage_payload/1`.

  `status` overrides the ledger's own `"live"` for the one frame that reports a
  ceiling kill, so the companion can tell a routine update from the reason the
  call is ending.
  """
  @spec usage(String.t(), map(), String.t() | nil) :: map()
  def usage(call_uuid, payload, status \\ nil) when is_binary(call_uuid) and is_map(payload) do
    payload
    |> Map.put(:type, "usage")
    |> Map.put(:call_uuid, call_uuid)
    |> put_status(status)
  end

  @doc """
  The daemon ended the call itself, normally (v5, M96 §6): the owner said
  goodbye. A companion treats it as its own hang-up: no error, and the
  connection stays open for a fresh call.
  """
  @spec call_ended(atom()) :: map()
  def call_ended(reason) when reason in @end_reasons,
    do: %{type: "call_ended", reason: Atom.to_string(reason)}

  @doc """
  A terminal failure the companion should show.

  Deliberately NOT sent for a recoverable provider error: the companion treats
  `error` as the end of the call.

  `reason` is a `term()`, not an atom: the terminal reasons a caller names are
  atoms, but a transport failure arrives as whatever the library raised, and
  this frame is the LAST thing the companion hears — raising while building it
  costs the operator the call and the explanation both. `LiveText.reason/1`
  renders anything; `detail` is the vendor's own bounded sentence.
  """
  @spec error(term(), String.t() | nil) :: map()
  def error(reason, detail \\ nil) do
    compact(%{
      type: "error",
      reason: LiveText.reason(reason),
      kind: error_kind(reason),
      detail: LiveText.summary(detail, @summary_max_chars)
    })
  end

  @doc """
  The published `error.kind` for a terminal reason, or `nil` when the reason has
  no documented kind (the companion then falls back to `reason` alone).
  """
  @spec error_kind(term()) :: String.t() | nil
  def error_kind(:voice_bridge_unavailable), do: "bridge_unavailable"
  def error_kind(:bridge_unavailable), do: "bridge_unavailable"
  def error_kind(:cost_limit), do: "cost_limit"
  def error_kind(:session_expired), do: "session_expired"
  def error_kind(:close_timeout), do: "close_timeout"
  def error_kind(:max_session_duration), do: "max_session_duration"
  def error_kind(:provider_disconnected), do: "provider_disconnected"
  def error_kind(:provider_refused), do: "provider_refused"
  def error_kind(_reason), do: nil

  defp put_status(payload, nil), do: payload
  defp put_status(payload, status) when is_binary(status), do: Map.put(payload, :status, status)

  defp compact(frame) do
    Enum.reduce(frame, %{}, fn
      {_key, nil}, acc -> acc
      {key, value}, acc -> Map.put(acc, key, value)
    end)
  end
end
