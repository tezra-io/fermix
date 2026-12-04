defmodule FermixCore.PhoneCalls.Ledger do
  @moduledoc """
  Public face over the `phone_calls` table (M94 §09), the `Harness.Ledger`
  shape: it owns call-id generation, reads `PhoneCalls.Limits`, validates and
  encodes what it writes in its caller's process, decodes what it reads, and
  hands every persistence step to `FermixCore.Memory.Repo`, the single
  serialized SQLite writer (`Memory.Repo.PhoneCallsSql`).

  A call id is `"pc_"` followed by 12 lowercase hex characters.

  ## The state vocabulary

      Call:    admitted → dispatching → connecting → ringing → active → closing → ended
                           ↘ dispatch_unknown      ↘ failed          ↘ closure_unconfirmed
      Outcome: pending | confirmed | unavailable | options | needs_owner | finished | unknown
      Usage:   provisional | voice_duration_confirmed | incomplete
      Report:  pending | written | delivery_unconfirmed

  `ended`, `failed`, `dispatch_unknown` and `closure_unconfirmed` are terminal;
  the last two are uncertain (the remote call is not proven gone).

  `carrier_call_id` is the carrier's own id for the call, written once, with
  the session id (`record_session/4`), when the transport knows it, so a
  refusal in the log can be matched to the call in the carrier's portal. It
  is never derived from the provider session id: a transport that does not
  know it (GPT-Live's) leaves it `nil`.

  ## Admission (`admit/3`)

  One `BEGIN IMMEDIATE`, in order: the same originating request with the same
  mandate (`request_id`, the owner request's own identity,
  `Agents.RequestIdentity`, and `mandate_hash`) answers the call it already
  made, as `{:existing, row}`, while the same request with another brief is a
  new mandate and goes on; the one-call slot; the day's attempts; the insert.
  A refusal writes nothing and so consumes nothing.

    * **The slot** (`Limits.max_outstanding_calls/0` calls at once) is held
      by every non-terminal row, and by an uncertain row
      until it is released on the owner's word (`release_slot/4`) or the
      provider's own bound on one call (`Limits.provider_lifetime_bound_ms/1`
      of the call's profile: its ringing limit plus its connected limit) has
      passed since the latest moment its session could have started, the
      dispatch claim plus `Limits.max_create_wait_ms/0`
      (`Limits.slot_hold_ms/1`, written as `slot_expires_at`), so it never
      frees early. Neither release touches its
      outcome: a `dispatch_unknown` row's is always `unknown`, and a
      `closure_unconfirmed` row keeps what was read.
    * **The day** is the rolling window `Limits.attempt_window_ms/0` ending at
      the admission's `now`, never a calendar day: no zone to choose, and never
      more than `Limits.max_attempts_per_day/0` attempts in any such window.
      An attempt is a row that may have dialed: one still on its way to a
      dial or in it (`admitted`, `dispatching`), one the provider gave a
      session (its id on the row, or the row `closure_unconfirmed`, which
      only a call that had a session ends as, so a session whose id the
      store refused counts too), and one whose dispatch answer is unknown. A
      row that ended with nothing sent or with the provider's refusal does
      not count.

  ## A store that does not answer

  Every function answers `{:error, :timeout}` when the Repo does not answer
  within its call bound, never exits its caller (`Repo`'s `on_timeout:
  :error`, the periodic callers' pattern). A late request can still run when
  the Repo reaches it, so a caller treats a timed-out write as one that may or
  may not have landed, and a write that guards a side effect as not made.

  ## Transitions

  The per-call worker writes its own non-terminal steps, each a guarded
  forward-only reducer: `claim_dispatch/4` (only from `admitted`, and durable
  before any network I/O), `record_session/4`,
  `advance/4` (ringing is optional; a delayed event never regresses a row),
  `consume/3`, `record_usage/4`, and `record_closure/3`, the provider's own
  word that the call ended, the moment it arrives, so a restart before the
  end report cannot lose a verified end. `PhoneCalls.Manager` is the single terminal
  writer: `terminalize/4` (once only, `:already_terminal` after) and
  `fail_undispatched/4` (only from `admitted`). `ended` never implies
  `confirmed`: an outcome defaults to `unknown`, and `confirmed` needs evidence.
  `finished`, a call that was answered, read and hung up with nothing
  established (`PhoneCalls.Outcome`), is only an `ended` call's, with
  evidence or none: a call whose end was never confirmed has not been shown
  to finish.
  """

  alias FermixCore.Memory.Repo
  alias FermixCore.Memory.Repo.PhoneCallsSql
  alias FermixCore.Memory.Repo.TemporalSql
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Limits
  alias FermixCore.Text

  @id_prefix "pc_"
  @id_bytes 6
  # A carrier's call id is printable ASCII with no space, a SIP Call-ID's own
  # alphabet: what every surface that shows it can print as it is.
  @carrier_call_id_shape ~r/\A[\x21-\x7E]+\z/

  @timestamp_columns ~w(created_at dispatch_claimed_at connecting_at ringing_at answered_at
                        closing_at ended_at call_deadline_at ringing_deadline_at slot_expires_at
                        cancel_requested_at evidence_pruned_at slot_released_at next_delivery_at
                        delivered_at closed_at)a
  @json_columns %{
    origin_conversation: :origin_conversation,
    send_opts_json: :send_opts,
    mandate_json: :mandate,
    outcome_facts_json: :outcome_facts,
    evidence_json: :evidence,
    usage_json: :usage,
    backend_usage_json: :backend_usage
  }

  @type row :: map()
  @type server_opts :: keyword()
  @type admission :: {:admitted, row()} | {:existing, row()}

  @doc "A fresh call id: `\"pc_\"` + 12 lowercase hex characters."
  @spec generate_id() :: String.t()
  def generate_id do
    @id_prefix <> Base.encode16(:crypto.strong_rand_bytes(@id_bytes), case: :lower)
  end

  @doc "Whether `id` has the shape of a call id."
  @spec call_id?(term()) :: boolean()
  def call_id?(id) when is_binary(id), do: Regex.match?(~r/^pc_[0-9a-f]{12}$/, id)
  def call_id?(_id), do: false

  # --- admission ---------------------------------------------------------------

  @doc """
  Admits a call `admitted` in one transaction (see the moduledoc), assigning a
  fresh id when `attrs` has none. `attrs` carries the evidence and snapshot
  columns: `request_id` (the owner request's identity), `owner_id`,
  `authorization` (`direct` | `confirmed`), `access_intent`, `parent_session`
  (the requesting turn's session, the trace's parent), `origin_kind`, `origin_conversation`, `delivery_mode`,
  `platform`, `destination`, `thread`, `send_opts`, `mandate` (a JSON-safe map)
  and its `mandate_hash`, and `model`, `voice`, `prompt_version`,
  `carrier_profile`.
  """
  @spec admit(map(), DateTime.t(), server_opts()) ::
          {:ok, admission()}
          | {:error,
             {:slot_held, String.t()}
             | {:daily_attempts_exhausted, non_neg_integer()}
             | {:invalid, atom(), term()}
             | term()}
  def admit(attrs, %DateTime{} = now, opts \\ []) when is_map(attrs) and is_list(opts) do
    with {:ok, row} <- admission_row(Map.put_new_lazy(attrs, :id, &generate_id/0), now) do
      window_start = DateTime.add(now, -Limits.attempt_window_ms(), :millisecond)

      bounds = %{
        now: stamp(now),
        window_start: stamp(window_start),
        max_attempts: Limits.max_attempts_per_day(),
        max_outstanding: Limits.max_outstanding_calls()
      }

      # Turned away unrun when the Repo reaches it late, so a timed-out
      # admission rarely leaves a row no worker owns.
      {:admit, row, bounds}
      |> call(Keyword.put(opts, :skip_when_late, true))
      |> decode_admission()
    end
  end

  # --- the worker's non-terminal steps ---------------------------------------

  @doc """
  The dispatch claim: `admitted` → `dispatching`, with the call's absolute
  deadline (`Limits.call_deadline_ms/0` from the claim) and the slot's
  expiry (`Limits.slot_hold_ms/1` of `profile`, the call's own), written
  before any network I/O. The ring window is the session's, stamped by
  `record_session/4`. A row no
  longer `admitted` (cancelled, disabled, already claimed) answers
  `{:error, {:not_admitted, status}}` and must not be dialed.
  """
  @spec claim_dispatch(String.t(), CarrierProfile.t(), DateTime.t(), server_opts()) ::
          {:ok, row()} | {:error, {:not_admitted, String.t()} | :not_found | term()}
  def claim_dispatch(id, %CarrierProfile{} = profile, %DateTime{} = now, opts \\ [])
      when is_binary(id) and is_list(opts) do
    fields = %{
      dispatch_claimed_at: stamp(now),
      call_deadline_at: stamp(DateTime.add(now, Limits.call_deadline_ms(), :millisecond)),
      slot_expires_at: stamp(DateTime.add(now, Limits.slot_hold_ms(profile), :millisecond))
    }

    {:claim_dispatch, id, fields} |> call(opts) |> decode_one()
  end

  @doc """
  Records the provider's session id exactly as the provider returned it, once:
  a dispatching row becomes `connecting`, and its ring window starts now
  (`ringing_deadline_at`, `Limits.ringing_timeout_ms/0` on), so a slow create
  never eats it; the same id again answers the row
  unchanged; another id is `{:error, :session_mismatch}`, and a row never
  dispatched is `{:error, :not_dispatched}`.

  `opts[:carrier_call_id]`, when the transport knows it, is the carrier's own
  id for the call, written in the same step and as given: printable ASCII
  with no space, at most `Limits.max_carrier_call_id_bytes/0` bytes, else
  `{:error, {:invalid, :carrier_call_id, id}}` and nothing is written.
  Recorded once like the session id, so the same session again with another
  carrier id is `:session_mismatch` too.
  """
  @spec record_session(String.t(), String.t(), DateTime.t(), keyword()) ::
          {:ok, row()}
          | {:error,
             :session_mismatch
             | :not_dispatched
             | :not_found
             | {:invalid, :carrier_call_id, term()}
             | term()}
  def record_session(id, session_id, %DateTime{} = now, opts \\ [])
      when is_binary(id) and is_binary(session_id) and session_id != "" and is_list(opts) do
    ring_until = stamp(DateTime.add(now, Limits.ringing_timeout_ms(), :millisecond))

    with {:ok, carrier_call_id} <- carrier_call_id(Keyword.get(opts, :carrier_call_id)) do
      {:record_session, id, session_id, carrier_call_id, stamp(now), ring_until}
      |> call(opts)
      |> decode_one()
    end
  end

  # Kept exactly as the carrier wrote it, so never cut: an id that does not
  # fit is refused whole.
  defp carrier_call_id(nil), do: {:ok, nil}

  defp carrier_call_id(id) do
    if is_binary(id) and byte_size(id) <= Limits.max_carrier_call_id_bytes() and
         Regex.match?(@carrier_call_id_shape, id),
       do: {:ok, id},
       else: {:error, {:invalid, :carrier_call_id, id}}
  end

  @doc """
  Takes one forward step (`"ringing"`, `"active"` or `"closing"`) from any
  lower step after the session is known. A step at or below the row's answers
  the row unchanged, so a late event never regresses it.
  """
  @spec advance(String.t(), String.t(), DateTime.t(), server_opts()) ::
          {:ok, row()} | {:error, :not_found | term()}
  def advance(id, step, %DateTime{} = now, opts \\ [])
      when is_binary(id) and is_binary(step) and is_list(opts) do
    if step in PhoneCallsSql.steps(),
      do: {:advance, id, step, stamp(now)} |> call(opts) |> decode_one(),
      else: {:error, {:invalid, :step, step}}
  end

  @doc """
  Consumes one unit of a bounded counter before the side effect it pays for:
  `:core_turns`, `:dtmf_keys` or `:cleanup_attempts`, each capped by
  `PhoneCalls.Limits`. At the cap it is `{:error, {:cap_reached, counter}}`
  and the side effect must not happen.
  """
  @spec consume(String.t(), :core_turns | :dtmf_keys | :cleanup_attempts, server_opts()) ::
          {:ok, row()} | {:error, {:cap_reached, atom()} | :not_found | term()}
  def consume(id, counter, opts \\ []) when is_binary(id) and is_list(opts) do
    case cap(counter) do
      {:ok, cap} -> {:consume, id, counter, cap} |> call(opts) |> decode_one()
      :error -> {:error, {:invalid, :counter, counter}}
    end
  end

  @doc """
  Replaces the row's cumulative usage snapshot while the call runs; never sums.
  A snapshot reporting less voice time than the row holds is older and leaves
  the row unchanged.
  """
  @spec record_usage(String.t(), map(), non_neg_integer() | nil, server_opts()) ::
          {:ok, row()} | {:error, term()}
  def record_usage(id, usage, voice_seconds, opts \\ [])
      when is_binary(id) and is_map(usage) and
             (is_nil(voice_seconds) or (is_integer(voice_seconds) and voice_seconds >= 0)) and
             is_list(opts) do
    with {:ok, json} <- encode(:usage, usage) do
      {:record_usage, id, json, voice_seconds} |> call(opts) |> decode_one()
    end
  end

  @doc """
  Keeps the provider's own word that the call ended (the transport's
  `session_closed`): when
  (`at`), why (`reason`, at most `Limits.max_closure_reason_bytes/0`) and the final voice time
  (`voice_seconds`, `whole_voice_seconds/1`), written the moment it arrives, before any
  outcome is read. Guarded and idempotent: only on a live row whose session is
  known (`{:error, {:not_connected, status}}` otherwise), never on a terminal
  one (`{:error, :already_terminal}`), and a second closure answers the row
  unchanged. It changes no status: the Manager's terminal write still ends the
  call, and a row that carries a closure is settled `ended`, never as an
  unconfirmed one.
  """
  @spec record_closure(
          String.t(),
          %{at: DateTime.t(), reason: String.t() | nil, voice_seconds: number() | nil},
          server_opts()
        ) ::
          {:ok, row()}
          | {:error,
             :already_terminal
             | {:not_connected, String.t()}
             | {:invalid, :closure, term()}
             | term()}
  def record_closure(id, closure, opts \\ []) when is_binary(id) and is_list(opts) do
    case closure_fields(closure) do
      {:ok, {at, reason, seconds}} ->
        {:record_closure, id, at, reason, seconds} |> call(opts) |> decode_one()

      :error ->
        {:error, {:invalid, :closure, closure}}
    end
  end

  defp closure_fields(%{at: %DateTime{} = at} = closure) do
    reason = Map.get(closure, :reason)
    seconds = Map.get(closure, :voice_seconds)

    if (is_nil(reason) or is_binary(reason)) and
         (is_nil(seconds) or (is_number(seconds) and seconds >= 0)),
       do:
         {:ok,
          {stamp(at), reason && bound(reason, Limits.max_closure_reason_bytes()),
           seconds && whole_voice_seconds(seconds)}},
       else: :error
  end

  defp closure_fields(_closure), do: :error

  @doc "Marks that the owner, or the off switch, asked a live call to stop."
  @spec mark_cancel_requested(String.t(), DateTime.t(), server_opts()) ::
          {:ok, row()} | {:error, term()}
  def mark_cancel_requested(id, %DateTime{} = now, opts \\ []) when is_binary(id) do
    {:mark_cancel_requested, id, stamp(now)} |> call(opts) |> decode_one()
  end

  # --- the Manager's terminal writes ------------------------------------------

  @doc """
  Ends a row that never dispatched as `failed`, nothing dialed, only while it
  is still `admitted`: a row the worker claimed meanwhile answers
  `{:error, {:dispatched, status}}`, and one already terminal
  `{:error, :already_terminal}`. `reason` names why; `opts` may carry the
  hand-off lease (`next_delivery_at`), which counts the hand-off's attempt
  as `terminalize/4`'s does.
  """
  @spec fail_undispatched(String.t(), String.t(), DateTime.t(), keyword()) ::
          {:ok, row()} | {:error, :already_terminal | {:dispatched, String.t()} | term()}
  def fail_undispatched(id, reason, %DateTime{} = now, opts \\ [])
      when is_binary(id) and is_binary(reason) and reason != "" and is_list(opts) do
    fields = %{
      outcome: "unknown",
      usage_state: "voice_duration_confirmed",
      voice_seconds: 0,
      failure_reason: bound(reason),
      ended_at: stamp(now)
    }

    fields = put_lease(fields, Keyword.get(opts, :next_delivery_at))
    {:fail_undispatched, id, fields} |> call(opts) |> decode_one()
  end

  @doc """
  The once-only terminal write. `status` is `ended`, `failed`,
  `dispatch_unknown` or `closure_unconfirmed`; `fields` may carry `outcome`
  (default `unknown`), `outcome_facts`, `evidence` (excerpts), `usage`,
  `voice_seconds`, `usage_state`, `backend_usage`, `failure_reason`,
  `vendor_message`, `uncertainty` (the outcome's own note on what stays
  uncertain, stored bounded as `outcome_uncertainty`) and `next_delivery_at`
  (the hand-off lease). A leased report's first attempt is the hand-off's,
  and it is counted here, in the write that leases it (`delivery_attempts`
  is 1), so the count stands whatever the store answers the hand-off's own
  mark. The provider's session id is never set here: it is
  written once, by its own guarded step. `confirmed` needs at least one
  evidence excerpt and an `ended` or `closure_unconfirmed` call; `finished`
  needs an `ended` call, with evidence or none; `dispatch_unknown` is always
  `unknown`.
  """
  @spec terminalize(String.t(), String.t(), map(), server_opts()) ::
          {:ok, row()}
          | {:error, :already_terminal | :not_found | {:invalid, atom(), term()} | term()}
  def terminalize(id, status, fields, opts \\ [])
      when is_binary(id) and is_binary(status) and is_map(fields) and is_list(opts) do
    with :ok <- check_terminal_status(status),
         {:ok, encoded} <- terminal_fields(status, fields) do
      {:terminalize, id, status, encoded} |> call(opts) |> decode_one()
    end
  end

  @doc "Records the vendor's words when a cleanup request (hangup) failed."
  @spec record_cleanup_error(String.t(), String.t(), server_opts()) ::
          {:ok, row()} | {:error, term()}
  def record_cleanup_error(id, text, opts \\ []) when is_binary(id) and is_binary(text) do
    {:record_cleanup_error, id, bound(text)} |> call(opts) |> decode_one()
  end

  @doc """
  Releases the slot of an uncertain row on the owner's word that they saw the
  call end in their Telnyx portal (`:owner_confirmed`,
  `Management.PhoneCalls.confirm_ended/2`, M94 §12), recorded with its reason
  and time. Its outcome is untouched. No other reason exists: nothing verifies
  a termination, and a model-supplied flag, an absent search result or a
  local process exit is none.
  """
  @spec release_slot(
          String.t(),
          :owner_confirmed,
          DateTime.t(),
          server_opts()
        ) ::
          {:ok, row()} | {:error, {:not_releasable, String.t()} | term()}
  def release_slot(id, reason, %DateTime{} = now, opts \\ [])
      when is_binary(id) and reason == :owner_confirmed do
    {:release_slot, id, Atom.to_string(reason), stamp(now)} |> call(opts) |> decode_one()
  end

  @doc """
  When the owner's word may first release `row`'s slot, while that is still
  after `now`; else `nil`. Only a call whose placement is unknown can still be
  placed, until its claim plus `Limits.max_create_wait_ms/0`, create or none.
  The one rule the release's guard and what is said of the call both read.
  """
  @spec release_waits_until(row(), DateTime.t()) :: DateTime.t() | nil
  def release_waits_until(%{status: "dispatch_unknown"} = row, %DateTime{} = now) do
    opens_at = DateTime.add(row.dispatch_claimed_at, Limits.max_create_wait_ms(), :millisecond)
    if DateTime.compare(opens_at, now) == :gt, do: opens_at
  end

  def release_waits_until(%{status: status}, %DateTime{}) when is_binary(status), do: nil

  @doc """
  Updates a terminal row's report state: `report_status`, `delivery_attempts`,
  `next_delivery_at`, `last_delivery_error`, `delivered_at`.
  """
  @spec mark_report(String.t(), map(), server_opts()) :: {:ok, row()} | {:error, term()}
  def mark_report(id, fields, opts \\ [])
      when is_binary(id) and is_map(fields) and map_size(fields) > 0 do
    with {:ok, encoded} <- report_fields(fields) do
      {:mark_report, id, encoded} |> call(opts) |> decode_one()
    end
  end

  # --- reads -------------------------------------------------------------------

  @spec get(String.t(), server_opts()) :: {:ok, row()} | {:error, :not_found | term()}
  def get(id, opts \\ []) when is_binary(id), do: {:get, id} |> call(opts) |> decode_one()

  @doc "One call, only if it is `owner_id`'s: another owner's id is `:not_found`."
  @spec get_for_owner(String.t(), String.t(), server_opts()) ::
          {:ok, row()} | {:error, :not_found | term()}
  def get_for_owner(id, owner_id, opts \\ []) when is_binary(id) and is_binary(owner_id),
    do: {:get_for_owner, id, owner_id} |> call(opts) |> decode_one()

  @doc "The owner's most recent calls, newest first (`opts[:limit]`, at most #{Limits.max_recent_calls()})."
  @spec list_recent(String.t(), keyword()) :: {:ok, [row()]} | {:error, term()}
  def list_recent(owner_id, opts \\ []) when is_binary(owner_id) and is_list(opts) do
    max = Limits.max_recent_calls()
    limit = opts |> Keyword.get(:limit, max) |> min(max) |> max(1)
    {:list_recent, owner_id, limit} |> call(opts) |> decode_many()
  end

  @doc "The rows holding the one-call slot at `now` (normally zero or one)."
  @spec outstanding(DateTime.t(), server_opts()) :: {:ok, [row()]} | {:error, term()}
  def outstanding(%DateTime{} = now, opts \\ []),
    do: {:outstanding, stamp(now)} |> call(opts) |> decode_many()

  @doc "Every non-terminal row: what boot reconciliation settles."
  @spec unsettled(server_opts()) :: {:ok, [row()]} | {:error, term()}
  def unsettled(opts \\ []), do: {:unsettled} |> call(opts) |> decode_many()

  @doc "The uncertain rows still holding the slot at `now`: the recovery view's rows."
  @spec unresolved(DateTime.t(), server_opts()) :: {:ok, [row()]} | {:error, term()}
  def unresolved(%DateTime{} = now, opts \\ []),
    do: {:unresolved, stamp(now)} |> call(opts) |> decode_many()

  @doc "Terminal rows whose report is pending and due at `now`, oldest first."
  @spec pending_reports(DateTime.t(), pos_integer(), server_opts()) ::
          {:ok, [row()]} | {:error, term()}
  def pending_reports(%DateTime{} = now, limit, opts \\ [])
      when is_integer(limit) and limit > 0,
      do: {:pending_reports, stamp(now), limit} |> call(opts) |> decode_many()

  @doc """
  Retention (M94 §11): deletes terminal rows older than
  `Limits.outcome_retention_days/0` that no longer hold the slot, and clears
  the excerpts of rows that ended longer ago than
  `Limits.excerpt_retention_days/0`.
  """
  @spec prune(DateTime.t(), server_opts()) ::
          {:ok, %{deleted: non_neg_integer(), excerpts_cleared: non_neg_integer()}}
          | {:error, term()}
  def prune(%DateTime{} = now, opts \\ []) do
    audit = DateTime.add(now, -Limits.outcome_retention_days() * 86_400, :second)
    excerpts = DateTime.add(now, -Limits.excerpt_retention_days() * 86_400, :second)
    call({:prune, stamp(now), stamp(audit), stamp(excerpts)}, opts)
  end

  @doc """
  What a finished call's record keeps of its outcome, the bounds every writer
  of one fits it to (`Outcome.Record`, `Outcome`): the facts' encoded JSON
  (`facts_json_bytes`), how many evidence excerpts (`excerpts`) of how many
  bytes each (`excerpt_bytes`), and the uncertainty note and failure words
  (`text_bytes`). A terminal write past one is refused, or cut where it says so.
  """
  @spec report_bounds() :: %{
          facts_json_bytes: pos_integer(),
          excerpts: pos_integer(),
          excerpt_bytes: pos_integer(),
          text_bytes: pos_integer()
        }
  def report_bounds,
    do: %{
      facts_json_bytes: Limits.max_facts_json_bytes(),
      excerpts: Limits.max_evidence_excerpts(),
      excerpt_bytes: Limits.max_excerpt_bytes(),
      text_bytes: Limits.max_record_text_bytes()
    }

  @doc """
  Voice time as the ledger keeps it: whole seconds, a part rounded up, so a
  call is never recorded shorter than it ran. The one rule for every writer
  of `voice_seconds` (a closure here, a usage snapshot, an end report).
  """
  @spec whole_voice_seconds(number()) :: non_neg_integer()
  def whole_voice_seconds(seconds) when is_integer(seconds) and seconds >= 0, do: seconds
  def whole_voice_seconds(seconds) when is_float(seconds) and seconds >= 0, do: ceil(seconds)

  @doc "Whether `row` holds the one-call slot at `now` (the SQL rule, for a row in hand)."
  @spec holds_slot?(row(), DateTime.t()) :: boolean()
  def holds_slot?(%{status: status} = row, %DateTime{} = now) do
    cond do
      status in PhoneCallsSql.non_terminal_statuses() -> true
      status not in PhoneCallsSql.uncertain_statuses() -> false
      not is_nil(Map.get(row, :slot_released_at)) -> false
      true -> unexpired?(Map.get(row, :slot_expires_at), now)
    end
  end

  @doc "Whether `status` is terminal."
  @spec terminal?(String.t()) :: boolean()
  def terminal?(status) when is_binary(status), do: status in PhoneCallsSql.terminal_statuses()

  # --- admission row -----------------------------------------------------------

  defp admission_row(attrs, now) do
    with {:ok, id} <- fetch_id(attrs),
         {:ok, required} <- required_text(attrs),
         :ok <- check_enum(:authorization, attrs[:authorization], ~w(direct confirmed)),
         :ok <- check_enum(:origin_kind, attrs[:origin_kind], ~w(chat voice)),
         :ok <- check_enum(:delivery_mode, attrs[:delivery_mode], ~w(origin channel)),
         :ok <- check_hash(attrs[:mandate_hash]),
         {:ok, mandate} <- encode(:mandate, Map.get(attrs, :mandate)),
         {:ok, conversation} <- encode_optional(:origin_conversation, attrs[:origin_conversation]),
         {:ok, send_opts} <- encode_optional(:send_opts, attrs[:send_opts]) do
      {:ok,
       Map.merge(required, %{
         id: id,
         operation: "phone_call.start",
         authorization: attrs.authorization,
         access_intent: optional_text(attrs[:access_intent]),
         parent_session: optional_text(attrs[:parent_session]),
         origin_kind: attrs.origin_kind,
         origin_conversation: conversation,
         delivery_mode: attrs.delivery_mode,
         thread: optional_text(attrs[:thread]),
         send_opts_json: send_opts,
         mandate_json: mandate,
         mandate_hash: attrs.mandate_hash,
         status: "admitted",
         created_at: stamp(now)
       })}
    end
  end

  @required_text ~w(request_id owner_id platform destination model voice prompt_version
                    carrier_profile)a

  defp required_text(attrs) do
    Enum.reduce_while(@required_text, {:ok, %{}}, fn key, {:ok, acc} ->
      case Map.get(attrs, key) do
        value when is_binary(value) and value != "" -> {:cont, {:ok, Map.put(acc, key, value)}}
        other -> {:halt, {:error, {:invalid, key, other}}}
      end
    end)
  end

  defp fetch_id(%{id: id}) do
    if call_id?(id), do: {:ok, id}, else: {:error, {:invalid, :id, id}}
  end

  defp check_enum(key, value, allowed) do
    if value in allowed, do: :ok, else: {:error, {:invalid, key, value}}
  end

  defp check_hash(hash) when is_binary(hash) do
    if Regex.match?(~r/^[0-9a-f]{64}$/, hash),
      do: :ok,
      else: {:error, {:invalid, :mandate_hash, hash}}
  end

  defp check_hash(hash), do: {:error, {:invalid, :mandate_hash, hash}}

  # --- terminal fields ---------------------------------------------------------

  defp check_terminal_status(status) do
    if terminal?(status), do: :ok, else: {:error, {:invalid, :status, status}}
  end

  defp terminal_fields(status, fields) do
    outcome = Map.get(fields, :outcome) || "unknown"
    evidence = fields |> Map.get(:evidence, []) |> List.wrap() |> bound_excerpts()

    with {:ok, ended_at} <- fetch_ended_at(fields),
         :ok <- check_outcome(status, outcome, evidence),
         :ok <-
           check_enum(:usage_state, usage_state(status, fields), PhoneCallsSql.usage_states()),
         {:ok, encoded} <- encode_terminal_json(fields, evidence) do
      {:ok,
       fields
       |> Map.take([:voice_seconds])
       |> Map.merge(encoded)
       |> Map.merge(%{
         outcome: outcome,
         usage_state: usage_state(status, fields),
         failure_reason: optional_bound(Map.get(fields, :failure_reason)),
         vendor_message: optional_bound(Map.get(fields, :vendor_message)),
         outcome_uncertainty: optional_bound(Map.get(fields, :uncertainty)),
         ended_at: stamp(ended_at)
       })
       |> put_lease(Map.get(fields, :next_delivery_at))
       |> reject_nil()}
    end
  end

  defp fetch_ended_at(%{ended_at: %DateTime{} = at}), do: {:ok, at}
  defp fetch_ended_at(fields), do: {:error, {:invalid, :ended_at, Map.get(fields, :ended_at)}}

  defp check_outcome(status, outcome, evidence) do
    cond do
      outcome not in PhoneCallsSql.terminal_outcomes() ->
        {:error, {:invalid, :outcome, outcome}}

      outcome == "finished" ->
        check_status_admits(status, ~w(ended), :finished_on)

      status == "dispatch_unknown" and outcome != "unknown" ->
        {:error, {:invalid, :outcome, outcome}}

      outcome == "confirmed" and evidence == [] ->
        {:error, {:invalid, :outcome, :no_evidence}}

      outcome == "confirmed" ->
        check_status_admits(status, ~w(ended closure_unconfirmed), :confirmed_on)

      true ->
        :ok
    end
  end

  # `finished` is only a call's that ended, `confirmed` one's that ended or
  # whose closure is unconfirmed.
  defp check_status_admits(status, admitted, refusal) do
    if status in admitted, do: :ok, else: {:error, {:invalid, :outcome, {refusal, status}}}
  end

  # An uncertain end never had its final usage confirmed.
  defp usage_state(status, _fields) when status in ["dispatch_unknown", "closure_unconfirmed"],
    do: "incomplete"

  defp usage_state(_status, fields), do: Map.get(fields, :usage_state) || "incomplete"

  defp encode_terminal_json(fields, evidence) do
    with {:ok, facts} <- encode_facts(Map.get(fields, :outcome_facts)),
         {:ok, evidence} <- encode_optional(:evidence, nil_if_empty(evidence)),
         {:ok, usage} <- encode_optional(:usage, Map.get(fields, :usage)),
         {:ok, backend} <- encode_optional(:backend_usage, Map.get(fields, :backend_usage)) do
      {:ok,
       %{
         outcome_facts_json: facts,
         evidence_json: evidence,
         usage_json: usage,
         backend_usage_json: backend
       }}
    end
  end

  defp encode_facts(nil), do: {:ok, nil}

  defp encode_facts(facts) when is_map(facts) do
    with {:ok, json} <- encode(:outcome_facts, facts) do
      if byte_size(json) <= Limits.max_facts_json_bytes(),
        do: {:ok, json},
        else: {:error, {:invalid, :outcome_facts, :too_large}}
    end
  end

  defp encode_facts(other), do: {:error, {:invalid, :outcome_facts, other}}

  # Bounded evidence: at most `Limits.max_evidence_excerpts/0` excerpts, each a
  # speaker label and at most `Limits.max_excerpt_bytes/0` bytes of what was said, stored under string keys
  # whichever keys it came with. An excerpt with no text is no evidence.
  defp bound_excerpts(excerpts) do
    excerpts
    |> Enum.flat_map(&excerpt/1)
    |> Enum.take(Limits.max_evidence_excerpts())
  end

  defp excerpt(%{} = excerpt) do
    text = Map.get(excerpt, :text) || Map.get(excerpt, "text")
    speaker = Map.get(excerpt, :speaker) || Map.get(excerpt, "speaker")

    if is_binary(text) and String.trim(text) != "",
      do: [
        %{
          "speaker" => to_string(speaker || "unknown"),
          "text" => bound(text, Limits.max_excerpt_bytes())
        }
      ],
      else: []
  end

  defp excerpt(_other), do: []

  defp nil_if_empty([]), do: nil
  defp nil_if_empty(list), do: list

  # --- report fields -------------------------------------------------------------

  defp report_fields(fields) do
    with :ok <- check_report_status(Map.get(fields, :report_status)) do
      {:ok,
       fields
       |> Map.take([
         :report_status,
         :delivery_attempts,
         :next_delivery_at,
         :last_delivery_error,
         :delivered_at
       ])
       |> Map.new(fn
         {key, %DateTime{} = at} -> {key, stamp(at)}
         {:last_delivery_error, text} when is_binary(text) -> {:last_delivery_error, bound(text)}
         pair -> pair
       end)}
    end
  end

  defp check_report_status(nil), do: :ok

  defp check_report_status(status),
    do: check_enum(:report_status, status, PhoneCallsSql.report_statuses())

  # --- counters ------------------------------------------------------------------

  defp cap(:core_turns), do: {:ok, Limits.max_core_turns_per_call()}
  defp cap(:dtmf_keys), do: {:ok, Limits.max_dtmf_keys()}

  defp cap(:cleanup_attempts),
    do: {:ok, Limits.max_immediate_termination_requests() + Limits.max_cleanup_retries()}

  defp cap(_counter), do: :error

  # --- decoding ------------------------------------------------------------------

  defp decode_admission({:ok, {kind, raw}}) when kind in [:admitted, :existing],
    do: {:ok, {kind, decode_row(raw)}}

  defp decode_admission({:error, reason}), do: {:error, reason}

  defp decode_one({:ok, raw}) when is_map(raw), do: {:ok, decode_row(raw)}
  defp decode_one({:error, reason}), do: {:error, reason}

  defp decode_many({:ok, rows}) when is_list(rows), do: {:ok, Enum.map(rows, &decode_row/1)}
  defp decode_many({:error, reason}), do: {:error, reason}

  # The table's CHECKs admit only valid JSON and fixed-width stamps, so a value
  # that fails to decode here is a corrupted store: it raises in the caller's
  # process, never in the Repo's.
  defp decode_row(raw) do
    raw
    |> Map.new(fn {key, value} -> decode_column(key, value) end)
  end

  defp decode_column(key, value) when key in @timestamp_columns, do: {key, parse_stamp(value)}

  defp decode_column(key, value) when is_map_key(@json_columns, key),
    do: {Map.fetch!(@json_columns, key), value && Jason.decode!(value)}

  defp decode_column(key, value), do: {key, value}

  defp parse_stamp(nil), do: nil

  defp parse_stamp(value) when is_binary(value) do
    {:ok, at, 0} = DateTime.from_iso8601(value)
    at
  end

  # --- helpers ---------------------------------------------------------------------

  defp encode(key, value) when is_map(value) or is_list(value) do
    case Jason.encode(value) do
      {:ok, json} -> {:ok, json}
      {:error, reason} -> {:error, {:invalid, key, {:not_json, Exception.message(reason)}}}
    end
  end

  defp encode(key, value), do: {:error, {:invalid, key, value}}

  defp encode_optional(_key, nil), do: {:ok, nil}
  defp encode_optional(key, value), do: encode(key, value)

  defp optional_text(value) when is_binary(value) and value != "", do: value
  defp optional_text(_value), do: nil

  defp optional_bound(value) when is_binary(value) and value != "", do: bound(value)
  defp optional_bound(_value), do: nil

  defp bound(text), do: bound(text, Limits.max_record_text_bytes())

  # The engine's one byte cut, never inside a codepoint (`FermixCore.Text`).
  defp bound(text, max) when is_binary(text), do: Text.truncate_utf8(text, max)
  defp bound(_text, _max), do: ""

  # The lease hands the report's first attempt to the hand-off, and counts it.
  defp put_lease(fields, %DateTime{} = at),
    do: Map.merge(fields, %{next_delivery_at: stamp(at), delivery_attempts: 1})

  defp put_lease(fields, nil), do: fields

  defp unexpired?(%DateTime{} = expires_at, now), do: DateTime.compare(expires_at, now) == :gt
  defp unexpired?(_absent, _now), do: false

  defp reject_nil(map), do: map |> Enum.reject(fn {_key, value} -> is_nil(value) end) |> Map.new()

  defp stamp(%DateTime{} = at) do
    {:ok, value} = TemporalSql.timestamp(at)
    value
  end

  # A store that does not answer is an error, never an exit (see the moduledoc).
  defp call(request, opts) do
    repo_opts =
      opts
      |> Keyword.take([:server, :timeout, :skip_when_late])
      |> Keyword.put(:on_timeout, :error)

    case Repo.phone_calls_call(request, repo_opts) do
      {:error, :repo_timeout} -> {:error, :timeout}
      other -> other
    end
  end
end
