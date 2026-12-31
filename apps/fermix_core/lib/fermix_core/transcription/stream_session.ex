defmodule FermixCore.Transcription.StreamSession do
  @moduledoc """
  The caller-side API and message contract every transcription stream session
  implements — the chunked batch adapter and, in turn, each native streamer.

  This module is **not** a process: sessions are started by
  `FermixCore.Transcription.open_stream/2`, which dispatches on the backend's
  declared `streaming?` capability. What lives here is the vocabulary both sides
  agree on, so a consumer written against one backend works against all of them.

  ## Audio in

  s16le, mono, 16 000 Hz PCM (32 000 bytes per second) — the only format a
  session speaks. Callers convert before pushing. Any byte count is accepted,
  including odd ones: sessions carry a partial sample across pushes.

  ## Messages out

  A session sends `consumer` exactly these, and nothing else:

  | Message | When |
  |---|---|
  | `{:transcript_segment, session :: pid(), %Segment{}}` | each finalized segment, in `t0_ms` order; on a live stream, words not settled yet too |
  | `{:transcript_stream_closed, session :: pid(), close_summary()}` | after `finish/1`, all pending resolved |
  | `{:transcript_stream_error, session :: pid(), reason :: term()}` | fatal stream failure |

  The last two are terminal: the session exits `:normal` right after. A
  `:normal` exit following an error message is not a swallowed error — the error
  was delivered, and a consumer that also monitors the pid gets no second,
  contradictory signal.

  There is deliberately no `:started` message. `open_stream/2` returns only once
  the session can accept audio, so a connect failure is `{:error, reason}` from
  the open call rather than an asynchronous surprise.

  ## A live stream

  A session `FermixCore.Transcription.open_live/2` opened also sends words that
  are not settled yet (`final?: false`), so its segments are not a list to
  append to. The whole text is composed by one rule, which
  `FermixCore.Transcription.LiveText` holds:

    * a segment replaces every unsettled one that starts at or after its own
      `t0_ms`: a later guess at the same speech, or the settled words for it;
    * a settled segment (`final?: true`) is never replaced;
    * a segment with an empty text puts nothing in their place;
    * the text is what is left, in order, joined by a space, except before a
      segment with `join?: true`, whose first word goes on the word before it
      (a language written without spaces, or a word cut in two by a pause).

  What is still unsettled when the stream closes stands as it was last sent.

  A live session also answers every push with
  `{:transcript_audio_taken, session, bytes}` once it has it. A push is a cast,
  and a session can be busy (a connection being made again), so a consumer that
  counts what is not taken yet can bound it. And it never drops audio, which
  would be words missing with nobody told: a vendor too slow for its buffer
  ends the stream with `{:audio_backlog, bytes}`.

  ## A stream that waits

  A live session on a backend that declares `waits?`, opened with `wait?: true`,
  is connected and has sent its vendor nothing but what the connection is for. It
  waits for `begin/1`, and is an ordinary live stream from then on: its time
  counts from there. Until then it takes no audio, and:

    * it asks the vendor for a sign of life every 15 seconds, and sends the
      consumer `{:transcript_stream_alive, session}` for each one it gets. With
      none within 5 seconds of asking it fails as `:unanswered`;
    * any other failure is the same message as ever,
      `{:transcript_stream_error, session, reason}`;
    * `release/1` ends it without a word;
    * it cost nothing anybody asked for, so it ends without a provider call in
      the trace, whatever ended it.

  How long one may wait, and whether it may still be used, is the consumer's to
  say. A clock that a sleeping computer stops says nothing about a connection, so
  that consumer goes by the clock on the wall.

  ## Lifecycle

  Sessions are started unlinked (`GenServer.start/3`): a session is
  consumer-owned, not tree-owned, and must never take its consumer down. Each
  session monitors its consumer and exits silently when the consumer dies. A
  session terminates only after sending `closed` or `error`, or after its
  consumer died; consumers that want crash visibility monitor the returned pid.

  Fatal error reasons form a closed vocabulary consumers may match on:
  `{:reconnect_exhausted, last_status}`, `{:timeout, name, ms}` (the
  `FermixCore.Timeouts.expired/3` shape), `{:protocol_error, detail}`,
  `{:drain_interrupted, status}` — the connection died after `finish/1` and
  before the vendor's final results, so the tail is lost and the segments
  already delivered are all there will be — `{:refused, code}` — the vendor
  refused the key, inside an open connection or with a code only that vendor
  uses for it — `{:no_credit, code}` and `{:no_access, code}` — the vendor took
  the key, and its account has nothing left to spend or may not use the model —
  `{:vendor_error, code}` — the vendor ended the stream for a reason of its own,
  by its code for it and never by its words —
  `{:sidecar_exit, status}`,
  `{:sidecar_error, code, message}` — the local sidecar reported a terminal
  `error` frame of its own — `:unanswered` — a stream that waits lost its
  vendor — and `{:ws_start_failed, reason}`. `failure/1` says which of six kinds
  a hosted stream's reason is.
  """

  # A stop is a local shutdown of an already-connected session: generous enough
  # to cover cancelling in-flight segment work, short enough to fail loud.
  @stop_timeout_ms 10_000

  @typedoc "A running stream session process."
  @type session :: pid()

  @typedoc """
  What the terminal `closed` message reports about the stream. `dropped` counts
  the stretches of speech missing from it: the segments a batch backend gave up
  on, or the seconds of audio a native one had no room for.
  """
  @type close_summary :: %{segments: non_neg_integer(), dropped: non_neg_integer()}

  @typedoc "Why a hosted stream failed, as far as a person can act on it (`failure/1`)."
  @type failure :: :refused | :no_credit | :no_access | :unreachable | :lost | :failed

  @doc """
  The kind of a fatal `reason`: `:refused`, the vendor did not accept the key;
  `:no_credit` and `:no_access`, it did, and the account cannot pay or may not
  use the model;
  `:unreachable`, no connection was ever made; `:lost`, one was made and then
  cut or went silent, so the last words may be missing; `:failed`, anything
  else, the vendor's own error and a refusal that is not about the key among
  them.
  """
  @spec failure(term()) :: failure()
  def failure({kind, _code}) when kind in [:refused, :no_credit, :no_access], do: kind

  def failure({:ws_start_failed, %WebSockex.RequestError{code: code}}) when code in [401, 403],
    do: :refused

  def failure({:ws_start_failed, %WebSockex.RequestError{}}), do: :failed
  def failure({:ws_start_failed, _reason}), do: :unreachable
  def failure({:reconnect_exhausted, _status}), do: :lost
  def failure({:drain_interrupted, _status}), do: :lost
  def failure({:timeout, _name, _ms}), do: :lost
  def failure({:audio_backlog, _bytes}), do: :lost
  def failure(:unanswered), do: :lost
  def failure(_reason), do: :failed

  @doc "Push a chunk of s16le/16k/mono PCM. Any byte count; async; never blocks the caller."
  @spec push_pcm(session(), binary()) :: :ok
  def push_pcm(session, pcm) when is_pid(session) and is_binary(pcm),
    do: GenServer.cast(session, {:push_pcm, pcm})

  @doc """
  What a stream that waits was opened for starts now. Async; audio may follow at
  once. Only for one opened with `wait?: true`, and once: no other knows it.
  """
  @spec begin(session()) :: :ok
  def begin(session) when is_pid(session), do: GenServer.cast(session, :begin)

  @doc """
  A stream that waits is not wanted any more. It is gone, sending nothing. Async,
  unlike `stop/1`; it may be called for one that is gone already. Only for one
  opened with `wait?: true` that has not begun: any other is ended by `finish/1`
  or `stop/1`.
  """
  @spec release(session()) :: :ok
  def release(session) when is_pid(session), do: GenServer.cast(session, :release)

  @doc """
  No more audio. The session flushes, emits its remaining segments, sends the
  `closed` message and exits `:normal`.
  """
  @spec finish(session()) :: :ok
  def finish(session) when is_pid(session), do: GenServer.cast(session, :finish)

  @doc """
  Abort now: cancel in-flight work, release resources, send no `closed` message,
  exit `:normal`. Synchronous, so the caller knows the resources are gone.
  """
  @spec stop(session()) :: :ok
  def stop(session) when is_pid(session), do: GenServer.call(session, :stop, @stop_timeout_ms)
end
