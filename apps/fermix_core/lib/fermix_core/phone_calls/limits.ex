defmodule FermixCore.PhoneCalls.Limits do
  @moduledoc """
  Every bound on a phone call (M94 §10) and how long its record is kept
  (§11), in one place.

  Each is a constant, not a setting (decision D5): none is an owner's choice
  yet, and a constant becomes a setting only once owners need different
  values. Nothing here reads application environment or the process
  environment. Each bound's comment names what happens when it is reached.
  A bound the code's shape makes true has no number here and is said where
  it holds: one outcome extraction per call (`PhoneCalls.Call`'s
  `finalize/1`, the extraction's only caller, which runs once).

  Durations are milliseconds, for an injected monotonic clock and for the
  absolute deadlines a call persists; retention is in days. The local timers
  bound a call only while Fermix runs. Once Fermix is gone, the provider's
  documented limits are the only bound on a call (decision D2): they are each
  certified profile's (`CarrierProfile`), and the slot an unresolved call
  holds is built on them here.

  ## What lives here

  A number the feature chooses about how a call behaves (a wait, a deadline,
  a count, a retry or its backoff, a size of what is kept, sent or shown, a
  retention) lives here, and the code that enforces it reads it here: a
  bound nothing reads is deleted, and a bound that only documents is a
  comment. One class stays beside its code, named and documented there: a
  property of a vendor's interface, or a size derived from one, because it
  moves when the vendor's documentation does, not when the feature changes
  its mind. They are the field shapes and sizes OpenAI's create reference
  documents (`OpenAILive`), GPT-Live's event names (`OpenAILive.Controls`),
  how far back its sideband replays (`OpenAILive.Sideband`), xAI's wire for
  a phone call (`Grok.Voice`), the phone helper's protocol
  (`PhoneLeg.Protocol`), the instructions and context a call's prompt may
  send (`Prompt`, each prompt policy's, from its vendor's token caps), the
  reply a call speaks (`Disclosure`, under GPT-Live's 500-token append
  limit) and the provider's limits on a call's life (`CarrierProfile`). The
  keypad's keys are the telephone's (`Call.Keypad`). A parameter of an
  algorithm is no bound at
  all and stays beside its code: it shapes how a result is computed, never
  how long a call waits, how often it tries or how much it keeps, sends or
  shows. `Outcome.Record`'s fitting rounds (8) and smallest value (16 bytes)
  are how a report is fitted to the record's bounds, which are here, and
  `Outcome.Confirmed`'s two words allowed after a clock time are how a time
  is matched in what was said. Where a table CHECK holds a size as well (the
  record's text, a closure's reason), the CHECK is the store's and changes
  only by a migration.
  """

  alias FermixCore.PhoneCalls.CarrierProfile

  @minute 60 * 1000
  @hour 60 * @minute

  # -- external calls and attempts ---------------------------------------------

  # Reached: a new start is refused before dispatch, an uncertain dispatch
  # included. A mandate is dialed at most once: its row leaves `admitted` by
  # the one dispatch claim (`Ledger.claim_dispatch/4`), so a timeout or a lost
  # response never creates again.
  @spec max_outstanding_calls() :: pos_integer()
  def max_outstanding_calls, do: 1

  # Reached: a new start is refused before dispatch until the window frees an attempt.
  @spec max_attempts_per_day() :: pos_integer()
  def max_attempts_per_day, do: 20

  # The window `max_attempts_per_day/0` counts in: the 24 hours before a start.
  @spec attempt_window_ms() :: pos_integer()
  def attempt_window_ms, do: 24 * @hour

  # -- call, ringing and inactivity --------------------------------------------

  # Reached: the call's timer requests hangup.
  @spec call_deadline_ms() :: pos_integer()
  def call_deadline_ms, do: 10 * @minute

  # Reached: the call's timer requests hangup, and the outcome is no answer.
  @spec ringing_timeout_ms() :: pos_integer()
  def ringing_timeout_ms, do: 60 * 1000

  # Reached with no recipient transcript: the call's timer requests hangup.
  @spec recipient_silence_timeout_ms() :: pos_integer()
  def recipient_silence_timeout_ms, do: 120 * 1000

  # How long, once the call is answered, the voice waits for the recipient to
  # speak first. Reached with no recipient speech: the opening line is sent,
  # once; speech before it means the opening is never sent.
  @spec opening_wait_ms() :: pos_integer()
  def opening_wait_ms, do: 2 * 1000

  # -- delegation ----------------------------------------------------------------

  # Reached: a further delegation waits as the pending one.
  @spec max_active_delegations() :: pos_integer()
  def max_active_delegations, do: 1

  # Reached: a further delegation is answered with an honest limitation, not queued.
  @spec max_pending_delegations() :: pos_integer()
  def max_pending_delegations, do: 1

  # How often a call's end asks a delegation's lane to stop: once for each
  # turn it can hold (the one running and the one waiting), and once more.
  # Reached: a stop that still finds a turn is logged, never repeated.
  @spec max_delegation_stops() :: pos_integer()
  def max_delegation_stops, do: max_active_delegations() + max_pending_delegations() + 1

  # The transcript a backend turn reads of the call so far. Reached: the
  # oldest lines are left out.
  @spec max_backend_window_bytes() :: pos_integer()
  def max_backend_window_bytes, do: 8_192

  # Reached: no more Core turns; the call ends if the task cannot proceed without one.
  @spec max_core_turns_per_call() :: pos_integer()
  def max_core_turns_per_call, do: 8

  # Reached: the Core turn is stopped and its answer is an honest limitation.
  @spec core_turn_timeout_ms() :: pos_integer()
  def core_turn_timeout_ms, do: 30 * 1000

  # Reached: the Core turn stops stepping and answers with what it has.
  @spec max_agent_steps_per_core_turn() :: pos_integer()
  def max_agent_steps_per_core_turn, do: 12

  # The delegation ids and the finished turns' handles a call remembers, each.
  # Reached: the oldest is forgotten, so a repeat of that id would run as new
  # and that handle would read as a bad one rather than a stale one.
  @spec max_remembered_delegations() :: pos_integer()
  def max_remembered_delegations, do: 64

  # -- transcript and keypad -----------------------------------------------------

  # Reached when required evidence would be lost: the call ends with incomplete evidence.
  @spec max_transcript_bytes() :: pos_integer()
  def max_transcript_bytes, do: 64 * 1024

  # Reached: a further key is refused.
  @spec max_dtmf_keys() :: pos_integer()
  def max_dtmf_keys, do: 32

  # Each key waits for its acknowledgement before the next is sent. Reached:
  # the key is ambiguous and is never sent again.
  @spec dtmf_ack_timeout_ms() :: pos_integer()
  def dtmf_ack_timeout_ms, do: 3 * 1000

  # How long a delegation waits for late transcript words before its window is
  # cut. Reached: the backend turn starts with the words that have arrived.
  @spec transcript_settle_ms() :: pos_integer()
  def transcript_settle_ms, do: 1_000

  # Reached: a finish note is cut to whole characters.
  @spec max_finish_note_bytes() :: pos_integer()
  def max_finish_note_bytes, do: 500

  # Added to an in-call control's own bound (a key's acknowledgement wait),
  # so the worker's timers answer first. Reached: the turn hears `:timeout`.
  @spec control_reply_margin_ms() :: pos_integer()
  def control_reply_margin_ms, do: 2_000

  # -- cleanup and report --------------------------------------------------------

  # A reply counts as still being spoken while the voice carried words within
  # this window. Reached with no words: the hangup goes out.
  @spec speech_quiet_ms() :: pos_integer()
  def speech_quiet_ms, do: 1_500

  # Reached: the hangup goes out whether or not the reply has finished.
  @spec max_speech_checks() :: pos_integer()
  def max_speech_checks, do: 6

  # GPT-Live's hangup request has its own 15 s receive bound (`OpenAILive`);
  # Grok's is answered by its bridge at once, or not within
  # `bridge_control_wait_ms/0`. Reached: the request is stopped and its result
  # unknown, and the worker sends no other after it: `cleanup_window_ms/0`,
  # as long and counted from the first request, has passed by then.
  @spec hangup_wait_ms() :: pos_integer()
  def hangup_wait_ms, do: 30 * 1000

  # The worker's wait before its next hangup request, after one that did not
  # end the call or a count the store did not take. Reached: it is sent,
  # while `cleanup_window_ms/0` and `max_hangup_requests/0` allow (in the
  # engine's stop, while `shutdown_hangup_min_wait_ms/0` is still left).
  @spec hangup_resend_spacing_ms() :: pos_integer()
  def hangup_resend_spacing_ms, do: 2_000

  # The hangup requests a session gets in all, whoever sends them (its
  # worker, or the Manager's cleanup for a session no worker owns) and
  # whatever became of each. Each is counted on the row before it is sent,
  # so the count holds across a worker's death, a Manager's restart and both
  # senders. A request follows the one before only once that one answered,
  # or its own wait ran out, without ending the call or proving it over: it
  # never left, the provider refused it, or its answer is unknown
  # (`CallTransport.hangup_again?/1`). An accepted one is not repeated.
  # Reached: no further request; closure stays unconfirmed until the
  # provider's own close or its limit on a call. The vendor documents
  # nothing about repeating a hangup.
  @spec max_hangup_requests() :: pos_integer()
  def max_hangup_requests, do: 3

  # The Manager's wait before its next cleanup try for a session no worker
  # owns, doubling before each one after (2 s, then 4 s). Its tries are
  # `max_hangup_requests/0` in all, a count the store did not take and a row
  # it did not read among them.
  @spec cleanup_retry_ms() :: pos_integer()
  def cleanup_retry_ms, do: 2 * 1000

  # How long after its first try the worker may still start another. Reached:
  # no further hangup request from the worker; closure stays unconfirmed.
  @spec cleanup_window_ms() :: pos_integer()
  def cleanup_window_ms, do: 30 * 1000

  # Reached: the receiver closes and missing finalization is recorded.
  @spec terminal_drain_ms() :: pos_integer()
  def terminal_drain_ms, do: 5 * 1000

  # A ceiling to be reached rarely, the bound `Realtime.CallGist` gives the same
  # kind of call. Reached: the extraction is stopped and the outcome is unknown.
  @spec result_extraction_timeout_ms() :: pos_integer()
  def result_extraction_timeout_ms, do: 60 * 1000

  # The extraction bounds itself; past its timeout and this, the worker stops
  # the task. Reached: the outcome is unknown.
  @spec result_extraction_grace_ms() :: pos_integer()
  def result_extraction_grace_ms, do: 5_000

  # Reached: delivery stays visibly pending or uncertain; the call is never retried for it.
  @spec max_report_delivery_attempts() :: pos_integer()
  def max_report_delivery_attempts, do: 3

  # A terminal write the store refused (an error, a timeout) is tried this many
  # times in all, the end report kept meanwhile. Reached: the row is left to
  # the next boot's proof rules.
  @spec max_terminal_write_attempts() :: pos_integer()
  def max_terminal_write_attempts, do: 5

  # The wait before the second terminal write, doubling before each one after.
  @spec terminal_write_retry_ms() :: pos_integer()
  def terminal_write_retry_ms, do: 1_000

  # Every stop bound below fits the smallest window the engine gets to stop
  # before SIGKILL, 20 s: launchd's default `ExitTimeOut`, which applies under
  # the Mac app, because its launch agent sets none (fermix-macos
  # `scripts/render_launch_agent_plist.sh` writes KeepAlive, Label,
  # ProcessType and RunAtLoad only). The CLI's own service units ask 30 s
  # (`Fermix.CLI.Service.Templates`). Fermix enforces no such window, so it
  # is stated here, and `limits_test.exs` holds the bounds to it.

  # On the engine's orderly stop, how long a call's hangup requests are
  # waited for in all (their ordinary bounds are `hangup_wait_ms/0` and
  # `cleanup_window_ms/0`): the call's first, or one outstanding when the
  # stop comes, has all of it; a further one made in the stop has only what
  # is left of it from the call's first try. Reached: the request is stopped
  # and its result unknown, and none follows it; the call goes on to the
  # terminal drain and reports its closure unconfirmed.
  @spec shutdown_hangup_wait_ms() :: pos_integer()
  def shutdown_hangup_wait_ms, do: 3 * 1000

  # The least that must be left of `shutdown_hangup_wait_ms/0` for a further
  # hangup request to be made in the engine's stop: with less, a request
  # would be stopped before its answer could come, and its count spent.
  # Reached: none is counted or sent; the call goes on to the terminal drain.
  @spec shutdown_hangup_min_wait_ms() :: pos_integer()
  def shutdown_hangup_min_wait_ms, do: 500

  # An orderly stop of the engine waits this long for the call in progress to
  # end: the hangup wait above, the terminal drain and a second for the end
  # report. The sum holds for a call that asks again, since every hangup
  # request of a stop ends inside that one wait. It leaves the rest of the
  # tree 10 s of the smallest stop window (the 20 s above). Reached: nothing
  # is forced; the stop goes on, and the call's row is settled by what it
  # proves at the next boot.
  @spec shutdown_drain_ms() :: pos_integer()
  def shutdown_drain_ms, do: 10 * 1000

  # -- the Manager -----------------------------------------------------------------

  # How long a caller waits for the Manager's answer to a start, a stop, the
  # off switch or the owner's release: at most two ledger calls, each bounded
  # by the Repo's own 5 s, and a margin. Reached: the caller exits, as any
  # `GenServer.call/3` past its bound.
  @spec manager_reply_wait_ms() :: pos_integer()
  def manager_reply_wait_ms, do: 15 * 1000

  # The terminal write leases the report to the hand-off before the delivery
  # worker may select it: at most a continuation dispatch
  # (`continuation_dispatch_wait_ms/0`), one inline send
  # (`report_send_wait_ms/0`) and two ledger writes (5 s each), 85 s, and a
  # margin. Reached:
  # the delivery worker may send it too, the designed at-least-once duplicate.
  @spec handoff_lease_ms() :: pos_integer()
  def handoff_lease_ms, do: 120 * 1000

  # How much past `shutdown_drain_ms/0` the engine's stop waits for the
  # Manager's own answer. Reached: the stop goes on without it.
  @spec drain_reply_margin_ms() :: pos_integer()
  def drain_reply_margin_ms, do: 2 * 1000

  # How often the Manager prunes the ledger to its retention.
  @spec prune_interval_ms() :: pos_integer()
  def prune_interval_ms, do: 24 * @hour

  # -- the report's delivery -------------------------------------------------------

  # How often the delivery worker looks for a report due to send.
  @spec delivery_tick_ms() :: pos_integer()
  def delivery_tick_ms, do: 30 * 1000

  # The soonest the delivery worker looks again after a tick it cut short.
  @spec delivery_min_rearm_ms() :: pos_integer()
  def delivery_min_rearm_ms, do: 5 * 1000

  # Reached: the tick stops; the rest wait for the next one.
  @spec max_reports_per_tick() :: pos_integer()
  def max_reports_per_tick, do: 10

  # One send of the report to its frozen destination (`Delivery.FrozenSend`).
  # Reached: whether it arrived is unknown; the report stays pending.
  @spec report_send_wait_ms() :: pos_integer()
  def report_send_wait_ms, do: 60 * 1000

  # One hand-off of the result to the continuation dispatcher. Reached: the
  # report goes as text instead.
  @spec continuation_dispatch_wait_ms() :: pos_integer()
  def continuation_dispatch_wait_ms, do: 15 * 1000

  # The wait after a failed send, doubling with each attempt, never past the cap.
  @spec delivery_backoff_ms() :: pos_integer()
  def delivery_backoff_ms, do: 30 * 1000

  @spec delivery_backoff_cap_ms() :: pos_integer()
  def delivery_backoff_cap_ms, do: 30 * @minute

  # -- what a call's record keeps ---------------------------------------------------

  # The result extraction's whole reply. Reached: the reply is refused and the
  # outcome is unknown.
  @spec max_extraction_reply_bytes() :: pos_integer()
  def max_extraction_reply_bytes, do: 16_384

  # The corrections one extraction may list. Reached: the reply is refused and
  # the outcome is unknown.
  @spec max_claim_corrections() :: pos_integer()
  def max_claim_corrections, do: 12

  # The provider's closing words kept with a recorded closure. Reached: cut.
  # The table's CHECK on `closure_reason` holds the same 120.
  @spec max_closure_reason_bytes() :: pos_integer()
  def max_closure_reason_bytes, do: 120

  # The carrier's own id for a call, kept beside its session id. Reached: the
  # id is refused, never cut (a cut id would match no call in the carrier's
  # portal), so the session is not recorded and the call is hung up. A SIP
  # Call-ID or a carrier's call id is a fraction of it.
  @spec max_carrier_call_id_bytes() :: pos_integer()
  def max_carrier_call_id_bytes, do: 256

  # How many of the owner's calls a recent list shows. Reached: older ones
  # are left out of it.
  @spec max_recent_calls() :: pos_integer()
  def max_recent_calls, do: 20

  # Reached: the outcome's facts are fitted to it (`Outcome.Record`), else refused.
  @spec max_facts_json_bytes() :: pos_integer()
  def max_facts_json_bytes, do: 4_096

  # Reached: further evidence excerpts are left out.
  @spec max_evidence_excerpts() :: pos_integer()
  def max_evidence_excerpts, do: 8

  # Reached: an excerpt is cut, on a character, never mid-character.
  @spec max_excerpt_bytes() :: pos_integer()
  def max_excerpt_bytes, do: 400

  # The uncertainty note, the failure words, the vendor's words and a delivery
  # error, as kept and as shown. Reached: the text is cut. The table's CHECK on
  # `outcome_uncertainty` holds the same 500.
  @spec max_record_text_bytes() :: pos_integer()
  def max_record_text_bytes, do: 500

  # One fact's value as the owner's report shows it. Reached: the value is cut.
  @spec max_report_fact_bytes() :: pos_integer()
  def max_report_fact_bytes, do: 200

  # The vendor's own words as the owner's report shows them. Reached: cut.
  @spec max_report_vendor_bytes() :: pos_integer()
  def max_report_vendor_bytes, do: 300

  # -- GPT-Live's transport (`OpenAILive`, `OpenAILive.Sideband`) -----------------

  # The create request's wait for its response: the session initializes, and
  # answers, before anyone picks up; the vendor's own initialization timeout
  # (its 504) is undocumented in length. Reached: the dispatch is unknown, the
  # call may exist, and it is never sent again.
  @spec create_response_wait_ms() :: pos_integer()
  def create_response_wait_ms, do: 60 * 1000

  # The hangup request's wait for its response. Reached: whether it ended the
  # call is unknown, which another request may follow (`max_hangup_requests/0`).
  @spec hangup_response_wait_ms() :: pos_integer()
  def hangup_response_wait_ms, do: 15 * 1000

  # The sideband's TCP and TLS connect. Reached: the attach failed.
  @spec sideband_connect_ms() :: pos_integer()
  def sideband_connect_ms, do: 5 * 1000

  # Each read of the sideband's upgrade response. Reached: the attach failed.
  @spec sideband_handshake_read_ms() :: pos_integer()
  def sideband_handshake_read_ms, do: 5 * 1000

  # One frame written to the sideband. Reached: whether it was written is
  # unknown, and it is never sent again.
  @spec sideband_send_ms() :: pos_integer()
  def sideband_send_ms, do: 5 * 1000

  # How many server event ids the sideband remembers, to deliver a replayed
  # event once. Reached: the oldest id is forgotten.
  @spec max_seen_event_ids() :: pos_integer()
  def max_seen_event_ids, do: 1_024

  # -- the voice bridge ----------------------------------------------------------
  #
  # A call whose engine Fermix carries the audio for (Grok's: the phone
  # helper hands the bridge one 20 ms frame of the call every 20 ms, and the
  # bridge carries it to the voice and the voice's speech back). The helper
  # reports an answered call on which no audio has arrived from the carrier
  # for 5 s; the bridge hangs up the moment it does, so that wait is the
  # helper's alone and there is no second timer for it here.

  # How long the voice session may take to open, before anything is dialed.
  # Reached: the call fails with nothing dialed.
  @spec voice_session_open_ms() :: pos_integer()
  def voice_session_open_ms, do: 15 * 1000

  # How long the phone helper may take to report that the call request has
  # left. Reached: whether the call was placed is unknown, and it is never
  # dialed again.
  @spec dial_report_wait_ms() :: pos_integer()
  def dial_report_wait_ms, do: 15 * 1000

  # The create's own wait for the bridge's answer: the voice session's open
  # and the dial's report, each bounded by the bridge, and 5 s for a bridge
  # that stops answering. Reached: whether the call was placed is unknown,
  # and it is never dialed again.
  @spec max_place_wait_ms() :: pos_integer()
  def max_place_wait_ms, do: voice_session_open_ms() + dial_report_wait_ms() + 5 * 1000

  # The phone helper's own bound on a call from its request (its dial's
  # `max_call_ms`): a minute past the call's deadline, so the worker's
  # deadline, its wait for speech and its hangup always come first and the
  # helper's is only the backstop. Reached: the helper hangs up by itself.
  @spec helper_call_limit_ms() :: pos_integer()
  def helper_call_limit_ms, do: call_deadline_ms() + @minute

  # How long a bridge whose create has answered lives with nothing attached
  # to it. Reached: the bridge hangs up the call and ends.
  @spec unattached_bridge_ms() :: pos_integer()
  def unattached_bridge_ms, do: 10 * 1000

  # What a bridge with nothing attached yet holds for the worker, in
  # messages, in order. Reached: the bridge hangs up the call and ends, as
  # it does when nobody attaches in time.
  @spec max_unattached_messages() :: pos_integer()
  def max_unattached_messages, do: 1_024

  # The bound on attaching to a bridge, which the call's worker times.
  # Reached: the attach failed.
  @spec bridge_attach_ms() :: pos_integer()
  def bridge_attach_ms, do: 5 * 1000

  # How long a control of the call (a key to press, words for the voice, a
  # hangup) waits for its bridge's answer. A bridge answers each as soon as
  # it has handed it to the leg or to the voice's socket, never waiting for
  # what the carrier or the voice makes of it, so this is reached only by a
  # bridge that has stopped answering. Reached: what became of the control
  # is unknown (`{:unknown, :bridge_timeout}`).
  @spec bridge_control_wait_ms() :: pos_integer()
  def bridge_control_wait_ms, do: 5 * 1000

  # The speech the call's play queue may hold, in 20 ms frames: 120 s.
  # Reached: the voice outran the call, and the bridge hangs up rather than
  # drop speech unheard.
  @spec max_play_queue_frames() :: pos_integer()
  def max_play_queue_frames, do: 6_000

  # After the called party stops speaking, how long the voice's own reply may
  # take to start before Fermix asks it to continue with what it owes.
  # Counted in the helper's 20 ms audio ticks, never on a timer. Reached: the
  # continuation is asked for.
  @spec speech_end_grace_ms() :: pos_integer()
  def speech_end_grace_ms, do: 1_500

  # How long the voice's words, heard by the called party, wait for the
  # transcription of what the called party said just before them, so the
  # worker's transcript keeps the conversation's order: xAI may finish
  # transcribing an utterance after the reply to it has begun. Counted in
  # the helper's 20 ms audio ticks, never on a timer. Reached: the voice's
  # words go on, and a transcription that comes later follows them.
  @spec transcript_order_wait_ms() :: pos_integer()
  def transcript_order_wait_ms, do: 1_500

  # How long a continuation Fermix asked for may go unanswered before it is
  # asked again, at most twice (`Realtime.GrokTurn`'s own bound on attempts).
  # Counted in the helper's 20 ms audio ticks, never on a timer. Reached: the
  # continuation is asked for again, or given up once the attempts are spent.
  @spec continuation_wait_ms() :: pos_integer()
  def continuation_wait_ms, do: 5 * 1000

  # -- the provider's documented remote bounds -----------------------------------

  # The longest a create request can go unanswered before the worker stops
  # waiting for it (`PhoneCalls.Call`'s create watchdog): the latest a provider
  # session can start after the dispatch claim. Reached: the dispatch is
  # unknown, never sent again.
  @spec max_create_wait_ms() :: pos_integer()
  def max_create_wait_ms, do: 90 * 1000

  # Reached after the latest a session could have started (the dispatch claim
  # plus `max_create_wait_ms/0`): an unresolved call's slot may be released,
  # its outcome unknown. The provider ends a call still ringing, and a
  # connected one, at the ages its profile names, whether or not Fermix runs.
  @spec provider_lifetime_bound_ms(CarrierProfile.t()) :: pos_integer()
  def provider_lifetime_bound_ms(%CarrierProfile{} = profile),
    do: profile.provider_ringing_limit_ms + profile.provider_connected_limit_ms

  # How long an uncertain call holds the slot after its dispatch claim: the
  # latest its session could start, then the provider's own bound on it, so
  # the slot never frees while the provider could still hold the call.
  @spec slot_hold_ms(CarrierProfile.t()) :: pos_integer()
  def slot_hold_ms(%CarrierProfile{} = profile),
    do: max_create_wait_ms() + provider_lifetime_bound_ms(profile)

  # -- retention -----------------------------------------------------------------

  # Reached: a call's outcome and mandate audit are deleted, unless the owner deleted them earlier.
  @spec outcome_retention_days() :: pos_integer()
  def outcome_retention_days, do: 90

  # Reached: a call's confirmation excerpts are deleted, unless the owner deleted them earlier.
  @spec excerpt_retention_days() :: pos_integer()
  def excerpt_retention_days, do: 7
end
