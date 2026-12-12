defmodule FermixCore.Jobs.HealRun do
  @moduledoc """
  One heal's conclusion (M106 §5.4, §5.5, §5.8, §5.9): for a job's heal of a
  kind a model could help with, one diagnosis and the move it may make; for
  every heal, the one message code builds and sends.

  The Scheduler claims a heal under a lease (`Memory.Repo.JobHealsSql`, the
  heal `diagnosing`) and starts this process under `Jobs.RunnerSupervisor`,
  one at a time in the engine; it monitors it as it does a runner.
  `restart: :temporary`, and `init/1` does no work (it defers to
  `handle_continue/2`), so the Scheduler never waits on a model or a send.

  The run, every write holding the lease:

    1. resolves the owner's inbox once, if the heal holds none, with
       `Delivery.OwnerInbox.for_approval/2` for an approval card (the Fermix
       app first while a phone is paired, M106 §8), and stores it; a stored
       inbox never moves; with no inbox the delivery is a dead letter, the
       heal waits, and nothing else is tried;
    2. diagnoses a heal on its first conclusion whose subject is its job and
       whose kind a model could help with (`Jobs.Failure.model_cannot_help?/1`
       false) and that holds no decision yet: one isolated loop
       (`Jobs.HealDiagnosis`) whose decision code checks (`Jobs.HealDecision`)
       against the job as read before the diagnosis. A raised limit or a
       pause and the decision's record (its note, what the run read, the
       exact change and the version of the job it was resolved against) are
       ONE write (`Jobs.Registry.heal_write/5`, `Memory.Repo.heal_job_write/5`):
       prepared as an owner's edit or pause is, fenced on this run's lease and
       on the job still being that version, both committed or neither. A job
       the owner changed while the diagnosis ran gets no move, and the
       decision is recorded as `tell`, refused as `job_changed`, so the
       message never claims a move; any other decision is recorded alone,
       under the lease. A proposal is offered only on its card (stage S4b,
       `Jobs.HealCard`): its short ask is built from the facts with the
       decision, and kept as `tell` when the inbox has no chat a card's
       answer can come from (`Delivery.OwnerInbox.answer_origin/1`) or the
       whole card would pass its bound (`Jobs.HealDecision.fit_card/3`);
       otherwise the short ask is stored with the decision, so what was
       held to the bound is what is sent. A provider's heal, a plugin's
       (M106 §6), a kind no model can help with, and a verdict run no model;
    3. builds the message once with `Jobs.HealMessage` from the store's facts
       and stores it, so every later attempt sends the same text;
    4. sends it once: a proposal on its first conclusion as its card, bound
       first to the inbox's chat under a `cp_` token that every retry of the
       send carries (`{:bind_card, ...}`), through the answer rail's one card
       sender (`Cues.Proposals.send_card/3`); in the Fermix app the message
       goes first as a row, as a told one does, and then its card, routed by
       the heal's id (`Jobs.HealCard`: a card the app is offered again from
       the record); anything else through
       `Delivery.ChannelSend`, naming the job as its origin, link previews
       off. Each send carries its message's key (`HealMessage.send_key/1`):
       `job_heal:<id>` for the first message, its card form and every retry
       of it, `job_heal:<id>:verdict` for the verdict and its retries, so a
       channel that answers a repeated key as already sent never takes the
       verdict for the first (never `job:`, the prefix
       `Companion.OriginBackfill` reads as a run). Each send, the app's row
       and its card each, follows a read of the heal: a clean run of the job
       closes its heal whatever this run is doing, so a heal found closed,
       or held by a later claim, gets no send, no delivered mark, no history
       row and no rerun, and counts no attempt, as a write refused for a
       lost lease counts none. A read cannot close the window, since a send
       is outside any transaction: a close can still land between the read
       and the channel taking the message;
    5. on a confirmed send, FIRST marks the delivery delivered, which takes
       the heal where its decision says (watching after a rerun or a raised
       limit, waiting otherwise, closed still failing on a verdict), THEN
       writes the message to that conversation's history (for a card, its
       lines and its detail), every line of it but the note, which a model
       wrote after reading outside content (`HealMessage.history_copy/2`),
       only for an inbox keyed as a turn there is
       (`OwnerInbox.history_conversation/1`: a DM, or the app's
       conversation), and THEN asks for
       a rerun's one run through the path "run now" takes, once per heal (the
       ask stamped by that same write), recording what came of it
       (`rerun_outcome/2`): started, already running, refused (only what
       proves no run will come; the heal then waits on the owner) or
       unanswered (anything that leaves a run possible; the heal keeps
       watching). A history write that exits is logged and the run still
       ends normally. A send that went out and that the run then cannot
       conclude is one rule's, whichever step finds it: a mark refused, for
       a lost lease or by the store itself; in the app, a row whose card
       was stopped, when the read before the card finds the lease lost, or
       the count of the attempt does after that read could not be answered
       or the card's send failed. The heal is read once more. One found
       closed, whatever its outcome, keeps what went out in history as a
       delivered message is kept (the owner was sent it; only the mark was
       refused), at once, and one a clean run closed healed then gets one
       line after it (`HealMessage.recovered/4`: what the close proved, for
       a job's heal that it has since run without an error, or with its
       tool working, for a provider's that it has since answered, for a
       plugin's that it has since worked, its tool working, and when; for a
       job's, when it runs next or that it is paused; and after a proposal
       that the change is closed):
       sent once, to the inbox the heal holds, under
       `job_heal:<id>:recovered`, one attempt and no ladder, traced as
       `delivered` or `delivery_failed` with `outcome` `healed`, and kept in
       history after a confirmed send. An app's card that went out is told
       it ended again first: the clean run's settle told the app when it
       closed the heal, which can be before the card arrived;
    6. on a failed send, counts the attempt and sets the next by the harness
       ladder (30 s doubling to a 30 min cap, a rate limit's wait the floor),
       the heal open again; an error no wait clears, the 20th attempt or a
       message a day old makes the delivery a dead letter, which concludes
       the heal as a delivered send does. A run that ends before its send
       is an attempt that did not deliver, counted and decided the same way,
       so one that recurs ends at the 20th attempt or a day on as a dead
       letter: a step that returns an error is counted here; one whose lease
       was lost, or whose card's send was already concluded, counts nothing,
       since another run or a close holds the heal, and neither does one
       whose job was removed, since the heal went with it.

  A heal run that ends abnormally (a raise, a store call past its bound or
  another exit, a kill) is counted by the Scheduler at its DOWN, under the
  lease it held, through the same count (`count_ended_run/3`), so the heal is
  open again on the ladder; one that dies with no Scheduler to see it leaves
  its lease to run out, and a later pass claims the heal again. So the owner
  can get the message twice: a run that dies after its send landed and before
  its delivered mark, or whose mark was refused while the heal stayed open
  (the store refusing it, or a later claim holding the lease), leaves a heal
  a later run sends again; a heal found closed is sent no more. The
  delivered mark comes before the history row so a death between those two
  never resends. A job
  write and the decision's record are one transaction, so no death leaves a
  job Fermix changed with no record of the change: a run that dies before it
  leaves the heal undecided and the job as it was, and the run that claims it
  next diagnoses it again. A run that ends after a rerun's concluding write
  and before what came of its ask is recorded leaves the heal watching with
  no outcome, which no claim takes: the Scheduler asks for that rerun from
  the record, once, or records the run of the job created since the stamp as
  the one that started (`Jobs.Scheduler`, `settle_rerun/3`).
  """

  use GenServer, restart: :temporary

  require Logger

  alias FermixCore.Agents.SkillRegistry
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Cues.Proposals
  alias FermixCore.Delivery.ChannelSend
  alias FermixCore.Delivery.Error
  alias FermixCore.Delivery.OwnerInbox
  alias FermixCore.Jobs.Delivery
  alias FermixCore.Jobs.Failure
  alias FermixCore.Jobs.HealCard
  alias FermixCore.Jobs.HealDecision
  alias FermixCore.Jobs.HealDiagnosis
  alias FermixCore.Jobs.HealMessage
  alias FermixCore.Jobs.Registry
  alias FermixCore.Jobs.Scheduler
  alias FermixCore.Jobs.Telemetry, as: JobTelemetry
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.Repo

  @heal_id_key :fermix_job_heal_id
  @send_timeout_ms 60_000
  @backoff_base_ms 30_000
  @backoff_cap_ms 1_800_000
  @max_attempts 20
  @max_age_s 86_400
  # The job's recent runs a diagnosis reads, as the message counts them.
  @recent_runs 8
  # How long a rerun's "run now" is waited for: `run_job_now`'s own wait.
  @rerun_timeout_ms 5_000
  # The most of a stopped Scheduler's exit reason the trace and log say.
  @stop_reason_max 200

  @doc """
  The heal a live heal run holds, read from the process-dictionary key it
  publishes in its own start (`put_heal_id/1`), never by calling it.
  """
  @spec heal_id(pid()) :: String.t() | nil
  def heal_id(pid) when is_pid(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> Keyword.get(dictionary, @heal_id_key)
      nil -> nil
    end
  end

  @doc "Publishes the heal this process runs for `heal_id/1`."
  @spec put_heal_id(String.t()) :: :ok
  def put_heal_id(id) when is_binary(id) do
    Process.put(@heal_id_key, id)
    :ok
  end

  @doc """
  Starts the run for a claimed heal. `opts`: `:heal` (the claimed row),
  `:repo`, `:conversation_store`, `:delivery_opts` (`ChannelSend`'s `:adapter`
  or `:channels`), `:card_sender` (the card sender `Cues.Proposals.send_card/3`
  takes as `:proposal_sender`; the registered one otherwise), `:heal_card_opts`
  (`Jobs.HealCard.announce_ended/3`'s listener seam), `:inbox_opts`
  (`OwnerInbox.for_approval/2`'s seams), `:clock`
  and `:clock_opts` (`FermixCore.Clock`'s); for the diagnosis
  `:capability_registry`, `:skill_registry`, `:scheduler` (the name the
  Scheduler a rerun's "run now" asks is registered under, never a pid, so a
  heal run that outlives a Scheduler restart asks the one running then),
  `:adapter` and `:adapter_opts` (an injected model; the main route
  otherwise), `:bootstrap_dir`, and the test seams `:diagnosis_timeout_ms`
  (the watchdog) and `:rerun_timeout_ms` (the wait for "run now").
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    %{id: id, lease_token: token} = Keyword.fetch!(opts, :heal)
    true = is_binary(id) and is_binary(token)
    GenServer.start_link(__MODULE__, opts)
  end

  @impl true
  def init(opts) do
    heal = Keyword.fetch!(opts, :heal)
    :ok = put_heal_id(heal.id)

    state = %{
      heal: heal,
      repo: Keyword.fetch!(opts, :repo),
      conversation_store: Keyword.get(opts, :conversation_store, ConversationStore),
      delivery_opts: Keyword.get(opts, :delivery_opts, []),
      card_sender: Keyword.get(opts, :card_sender),
      heal_card_opts: Keyword.get(opts, :heal_card_opts, []),
      inbox_opts: Keyword.get(opts, :inbox_opts, []),
      clock: Keyword.get(opts, :clock, &DateTime.utc_now/0),
      clock_opts: Keyword.get(opts, :clock_opts, []),
      capability_registry: Keyword.get(opts, :capability_registry, CapabilityRegistry),
      skill_registry: Keyword.get(opts, :skill_registry, SkillRegistry),
      scheduler: Keyword.get(opts, :scheduler, Scheduler),
      adapter: Keyword.get(opts, :adapter),
      adapter_opts: Keyword.get(opts, :adapter_opts, []),
      bootstrap_dir: Keyword.get(opts, :bootstrap_dir),
      diagnosis_timeout_ms: Keyword.get(opts, :diagnosis_timeout_ms, HealDiagnosis.watchdog_ms()),
      rerun_timeout_ms: Keyword.get(opts, :rerun_timeout_ms, @rerun_timeout_ms)
    }

    {:ok, state, {:continue, :run}}
  end

  @impl true
  def handle_continue(:run, state) do
    case prepare(state) do
      {:ok, state, inbox, outgoing} -> deliver(state, inbox, outgoing)
      {:error, reason, state} -> unsent(state, reason)
    end

    {:stop, :normal, state}
  end

  # What comes before the send, each step under the lease: the inbox, the
  # diagnosis, the message and what goes out. A step that returns an error
  # ends the attempt unsent, with the heal as far as this run took it. A step
  # that raises or exits ends the run abnormally, and the Scheduler counts
  # that end at its DOWN (`count_ended_run/3`).
  defp prepare(state) do
    with {:ok, inbox} <- inbox(state),
         {:ok, state} <- diagnosis(state, inbox) do
      prepare_send(state, inbox)
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp prepare_send(state, inbox) do
    with {:ok, text} <- message(state),
         {:ok, outgoing} <- outgoing(state, inbox, text) do
      {:ok, state, inbox, outgoing}
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  # --- the inbox and the message, each settled once -----------------------------

  defp inbox(%{heal: %{inbox_platform: platform} = heal}) when is_binary(platform) do
    {:ok,
     %{
       platform: platform,
       destination: heal.inbox_destination,
       thread_scope: heal.inbox_thread_scope
     }}
  end

  defp inbox(state) do
    case OwnerInbox.for_approval(:approval_card, state.inbox_opts) do
      {:ok, inbox} ->
        with :ok <- write(state, {:put_inbox, state.heal.id, token(state), inbox, now(state)}),
             do: {:ok, inbox}

      :no_delivery_target ->
        state.heal
        |> dead_letter(:no_delivery_target, state.heal.delivery_attempts, count_opts(state, nil))
        |> after_attempt(state)

        {:error, :no_delivery_target}
    end
  end

  defp message(%{heal: %{message: text}}) when is_binary(text), do: {:ok, text}

  defp message(state) do
    with {:ok, facts} <- Repo.job_heals_call({:message_facts, state.heal.id}, server: state.repo) do
      text = HealMessage.build(facts, state.clock_opts)

      with :ok <- write(state, {:put_message, state.heal.id, token(state), text, now(state)}),
           do: {:ok, text}
    end
  end

  # --- the diagnosis (M106 §5.5) ---------------------------------------------------

  defp diagnosis(%{heal: heal} = state, inbox) do
    if diagnosable?(heal), do: diagnose(state, inbox), else: {:ok, state}
  end

  # A provider's heal is told without a model: the provider that failed is
  # the one that would be asked. So is a plugin's, which has no job of its
  # own to diagnose, a kind no model run can help with, a verdict, and a heal
  # decided by a run before this one.
  defp diagnosable?(%{conclusion: "first", decision: nil, subject_kind: "job"} = heal),
    do: not Failure.model_cannot_help?(heal.failure_kind)

  defp diagnosable?(_heal), do: false

  defp diagnose(state, inbox) do
    with {:ok, job} <- Repo.get_scheduled_job(state.heal.job_id, server: state.repo),
         {:ok, runs} <- recent_runs(state, job) do
      {ending, decision} = HealDiagnosis.run(diagnosis_args(state, job, runs))
      plan = HealDecision.resolve(decision, job, checks(state))

      with {:ok, plan} <- offer_card(plan, state, inbox),
           do: carry_out(plan, job, stored(ending), state)
    end
  end

  # A proposal is offered on its card only (stage S4b): its short ask built
  # from the facts as the decision will stand, held to the card's bound and
  # to an inbox whose chat can answer it, and then stored with the decision;
  # otherwise kept as tell with its own reason (`HealDecision.fit_card/3`).
  defp offer_card(%{decision: "propose", change: change} = plan, state, inbox) do
    with {:ok, facts} <- Repo.job_heals_call({:message_facts, state.heal.id}, server: state.repo) do
      facts = Map.merge(facts, %{decision: "propose", note: plan.note, change: change})
      lines = HealMessage.card_lines(facts, state.clock_opts)
      chars = lines |> HealCard.card(change) |> HealCard.chars()
      chat? = match?({:ok, _origin}, OwnerInbox.answer_origin(inbox))

      case HealDecision.fit_card(plan, chat?, chars) do
        %{decision: "propose"} = offered ->
          {:ok, Map.put(offered, :message, Enum.join(lines, "\n"))}

        refused ->
          {:ok, refused}
      end
    end
  end

  defp offer_card(plan, _state, _inbox), do: {:ok, plan}

  defp recent_runs(state, job),
    do: Repo.list_job_runs(%{job_id: job.id}, server: state.repo, limit: @recent_runs)

  defp diagnosis_args(state, job, runs) do
    %{
      heal: state.heal,
      job: job,
      runs: runs,
      parent_session: failed_session(state, runs),
      now: now(state),
      repo: state.repo,
      capability_registry: state.capability_registry,
      skill_registry: state.skill_registry,
      adapter: state.adapter,
      adapter_opts: state.adapter_opts,
      bootstrap_dir: state.bootstrap_dir,
      timeout_ms: state.diagnosis_timeout_ms
    }
  end

  # The failed run the heal last took, whose session the heal run's nests
  # under; nil once its row is gone.
  defp failed_session(%{heal: %{last_run_id: run_id}}, runs) do
    Enum.find_value(runs, fn run -> run.id == run_id && run.session_id end)
  end

  defp checks(state) do
    %{
      repo: state.repo,
      skill_registry: state.skill_registry,
      capability_registry: state.capability_registry,
      now: now(state)
    }
  end

  # A move on the job and the decision's record are one write
  # (`Registry.heal_write/5`, `Memory.Repo.heal_job_write/5`): fenced on this
  # run's lease and on the job still being the version the decision was
  # resolved against, prepared as an owner's edit or pause is (so the job's
  # pending retry is cleared as any edit clears it), and committed with the
  # record or not at all. A job that moved while the diagnosis ran is not
  # written, and the decision goes on as tell, refused as `job_changed`; a
  # write the registry refuses is never retried another way, and goes on as
  # tell too. A lost lease writes nothing to the job or the heal and records
  # no decision: a stale run must not act on either.
  defp carry_out(%{decision: "raise_limit", change: change} = plan, _job, stored, state) do
    %{"timeout_seconds" => %{"to" => seconds}} = change
    move(plan, {:update, %{timeout_seconds: seconds}}, stored, state)
  end

  defp carry_out(%{decision: "pause"} = plan, _job, stored, state),
    do: move(plan, :pause, stored, state)

  defp carry_out(plan, _job, stored, state), do: record(plan, stored, state)

  defp move(plan, job_move, stored, state) do
    kept = Map.merge(stored_plan(plan), stored)
    claim = {:heal_run, token(state), kept, now(state)}

    case Registry.heal_write(
           state.heal.id,
           state.heal.job_id,
           job_move,
           claim,
           registry_opts(state)
         ) do
      {:ok, {:written, _job, _heal}} ->
        recorded(plan, kept, state)

      {:ok, {:moved_on, _heal}} ->
        plan |> HealDecision.refuse(:job_changed) |> record(stored, state)

      {:error, :lease_lost} ->
        {:error, :lease_lost}

      {:error, reason} ->
        plan |> HealDecision.refuse({:move_failed, reason}) |> record(stored, state)
    end
  end

  defp registry_opts(state), do: [repo: state.repo, scheduler: state.scheduler, now: now(state)]

  # What the heal keeps of a plan, and of the run that made it.
  defp stored_plan(plan),
    do:
      Map.take(plan, [
        :decision,
        :note,
        :change,
        :change_job_version,
        :change_job_digest,
        :message
      ])

  defp stored(ending), do: %{read_outside: read_outside?(ending)}

  # A decision that wrote no job is recorded on the heal under the lease.
  defp record(plan, stored, state) do
    kept = Map.merge(stored_plan(plan), stored)

    with :ok <- write(state, {:decided, state.heal.id, token(state), kept, now(state)}),
         do: recorded(plan, kept, state)
  end

  # Traced with what was asked and why a check refused it; a refusal is
  # logged too.
  defp recorded(plan, kept, state) do
    log_refusal(state, plan)

    trace(state, "decided", %{
      decision: plan.decision,
      requested: plan.requested,
      refusal: plan.refusal,
      read_outside: kept.read_outside,
      error: plan.refusal_detail
    })

    {:ok, %{state | heal: Map.merge(state.heal, kept)}}
  end

  # Whether the run read content someone else could have written: its framed
  # failure or a tool's. A run the watchdog killed or that failed left no
  # record of what it read, and absence is no proof it read nothing.
  defp read_outside?({:finished, %MapSet{} = read}), do: MapSet.size(read) > 0
  defp read_outside?(_killed_or_failed), do: true

  defp log_refusal(_state, %{refusal: nil}), do: :ok

  defp log_refusal(state, plan) do
    Logger.warning(
      "Job heal #{state.heal.id}: its run asked #{plan.requested}, which Fermix carries out " <>
        "as #{plan.decision} (#{plan.refusal}#{detail_suffix(plan.refusal_detail)})"
    )
  end

  defp detail_suffix(nil), do: ""
  defp detail_suffix(detail), do: ": " <> detail

  # --- the one send ----------------------------------------------------------------

  # Each send follows a read of the heal (`held/1`). One that does not find
  # the heal this run's ends the attempt unsent (`unsent/2`): nothing is
  # sent, marked delivered, kept in history or asked for, and a lease that
  # was lost counts nothing. In the app the row can have gone out when its
  # card is stopped, which is told apart (`card_stopped/4`).
  defp deliver(state, inbox, outgoing) do
    case send_each(state, inbox, sends(state, outgoing), 0) do
      :ok -> delivered(state, inbox, outgoing)
      {:row_sent, stopped} -> card_stopped(state, inbox, outgoing, stopped)
      {:error, reason} -> attempt_failed(state, inbox, reason)
      {:unsent, reason} -> unsent(state, reason)
    end
  end

  # In the app the row went out and its card did not. The row is a confirmed
  # send, so whatever stopped the card, a lease then found lost leaves the
  # row overtaken, as a concluding write that finds it lost does
  # (`overtaken/4`): found by the read before the card, or by the count of
  # the attempt when that read could not be answered or the card's send
  # failed. With the lease still held it is an attempt that did not deliver,
  # counted as any, and the next attempt sends the card. A job removed
  # meanwhile took the heal with it.
  defp card_stopped(state, inbox, outgoing, {:unsent, :lease_lost}),
    do: overtaken(state, inbox, {outgoing, :row_sent}, :lease_lost)

  defp card_stopped(state, _inbox, _outgoing, {:unsent, :not_found}),
    do: log_job_removed(state)

  defp card_stopped(state, inbox, outgoing, stopped) do
    case attempt(state.heal, counted_as(stopped), count_opts(state, inbox)) do
      {:error, :lease_lost} -> overtaken(state, inbox, {outgoing, :row_sent}, :lease_lost)
      counted -> card_unsent(state, stopped, counted)
    end
  end

  # What a card stopped after its row is counted as: a failed send by its
  # error, a read the store could not answer as an end before the send.
  defp counted_as({:error, reason}), do: reason
  defp counted_as({:unsent, reason}), do: {:unsent, reason}

  # Said once the count has landed, so it is true: the row was sent.
  defp card_unsent(state, {:unsent, reason}, counted) when counted in [:retry, :dead_letter] do
    Logger.warning(
      "Job heal #{state.heal.id}: its row was sent, and its card was not " <>
        "(#{inspect(reason)}); the attempt is counted"
    )

    after_attempt(counted, state)
  end

  defp card_unsent(state, _stopped, counted), do: after_attempt(counted, state)

  # What goes to the channel, one send each, in order. In the app, the row
  # and then the card: a retry sends the row again under its key, which the
  # app's timeline answers as already sent. What a text carries is read
  # here, so nothing stands between the heal's read and a send.
  defp sends(state, {:text, text}), do: [{:text, text, text_opts(state, state.heal)}]
  defp sends(_state, {:card, _card, _spec} = card), do: [card]

  defp sends(state, {:app_card, card, row, spec}),
    do: [{:text, row, text_opts(state, state.heal)}, {:card, card, spec}]

  # At most two sends, `sent` of them gone out so far. The first whose read
  # does not find the heal this run's, or that fails, ends them; what stops
  # a send once one went out (the app's card, after its row) is told apart.
  defp send_each(_state, _inbox, [], _sent), do: :ok

  defp send_each(state, inbox, [next | rest], sent) do
    with :ok <- held(state),
         :ok <- send_once(state, inbox, next) do
      send_each(state, inbox, rest, sent + 1)
    else
      stopped when sent > 0 -> {:row_sent, stopped}
      stopped -> stopped
    end
  end

  # The heal as the store holds it just before a send. A clean run of the
  # job closes its heal whatever the heal run is doing (`JobHealsSql`'s
  # settle), and a send is outside any transaction, so the run's last write
  # under its lease does not say the heal is still its own when a send
  # starts, and a retried text makes no such write at all. This read does,
  # as far as a read can: a close can still land between it and the channel
  # taking the message.
  defp held(%{heal: %{id: id, lease_token: token}} = state) do
    case Repo.job_heals_call({:get, id}, server: state.repo) do
      {:ok, %{lease_token: ^token, state: "diagnosing"}} -> :ok
      {:ok, _closed_or_claimed_again} -> {:unsent, :lease_lost}
      {:error, reason} -> {:unsent, reason}
    end
  end

  # A proposal on its first conclusion goes as its card, bound to the chat its
  # answer must come from under the token every retry carries; a heal decided
  # before cards were (whose inbox no card's answer can come from) and every
  # other message go as text.
  defp outgoing(
         %{heal: %{conclusion: "first", decision: "propose", change: change}} = state,
         inbox,
         text
       )
       when is_map(change) do
    case OwnerInbox.answer_origin(inbox) do
      {:ok, origin} -> card_out(state, inbox, origin, text, change)
      :error -> {:ok, {:text, text}}
    end
  end

  defp outgoing(_state, _inbox, text), do: {:ok, {:text, text}}

  # The bind records the chat the card's answer must come from, by the
  # token's digest, for a chat's card and an app's alike. A chat's card
  # carries that token; an app's is routed by the heal's id (`app_out/4`).
  defp card_out(state, inbox, origin, text, change) do
    candidate = Proposals.new_token()
    card = %{token: candidate, digest: Proposals.digest(candidate), origin: origin}

    with {:ok, token} <- write_card(state, card) do
      shown = text |> String.split("\n") |> HealCard.card(change)

      if OwnerInbox.app?(inbox),
        do: app_out(state, shown, text, change),
        else: {:ok, {:card, shown, HealCard.spec(shown, token, state.heal)}}
    end
  end

  # In the Fermix app (M106 §8, D12) a card is no message that stays: it
  # vanishes when it resolves, and it is offered again from the record after
  # every hello and restart, where no token is kept. So the message goes as a
  # row, as a told one does, saying it waits on its card, and the card beside
  # it stands alone (its job by name, the change's lines) and is routed by the
  # heal's id, for its full seven days.
  defp app_out(state, shown, text, change) do
    with {:ok, job} <- Repo.get_scheduled_job(state.heal.job_id, server: state.repo) do
      card = HealCard.app_card(job.name, change)
      spec = HealCard.app_spec(card, state.heal.id, HealCard.card_ttl_s())
      {:ok, {:app_card, shown, HealCard.app_row(text), spec}}
    end
  end

  defp write_card(state, card),
    do:
      Repo.job_heals_call({:bind_card, state.heal.id, token(state), card, now(state)},
        server: state.repo
      )

  defp history_text({:text, text}), do: text
  defp history_text({:card, card, _spec}), do: HealCard.history_text(card)
  defp history_text({:app_card, card, _row, _spec}), do: HealCard.history_text(card)

  # The card through the answer rail's one sender, watched as a text is.
  defp send_once(state, inbox, {:card, _card, spec}) do
    sender = if state.card_sender, do: [proposal_sender: state.card_sender], else: []

    @send_timeout_ms
    |> ChannelSend.with_timeout(fn -> Proposals.send_card(inbox, spec, sender) end)
    |> Error.normalize()
  end

  defp send_once(state, inbox, {:text, text, send_opts}) do
    opts = Keyword.put(state.delivery_opts, :delivery_max_attempts, 1)

    @send_timeout_ms
    |> ChannelSend.with_timeout(fn ->
      ChannelSend.send(inbox.platform, inbox.destination, text, send_opts, opts)
    end)
    |> Error.normalize()
  end

  # What a text's send carries: the key of the message `keyed` sends (the
  # heal as claimed, or as a clean run closed it), link previews off, and the
  # job it is about as its origin.
  defp text_opts(state, keyed) do
    Delivery.put_origin(
      [proactive_key: HealMessage.send_key(keyed), link_previews: false],
      :job,
      job_name(state)
    )
  end

  # The origin a job's message carries names the job; a provider's or a
  # plugin's heal has no one job to name.
  defp job_name(%{heal: %{subject_kind: "job", job_id: job_id}} = state) do
    case Repo.get_scheduled_job(job_id, server: state.repo) do
      {:ok, job} ->
        job.name

      {:error, reason} ->
        Logger.warning(
          "Job heal #{state.heal.id}: its job could not be read (#{inspect(reason)}), " <>
            "so its message names no origin"
        )

        nil
    end
  end

  defp job_name(_state), do: nil

  defp delivered(state, inbox, outgoing) do
    case write(state, {:delivered, state.heal.id, token(state), now(state)}) do
      :ok ->
        trace(state, "delivered", %{platform: inbox.platform})
        trace_concluded(state.heal)
        record_history(state, inbox, history_text(outgoing))
        rerun_once(state)

      {:error, :not_found} ->
        log_job_removed(state)

      {:error, refusal} ->
        overtaken(state, inbox, {outgoing, :all_sent}, refusal)
    end
  end

  # A heal not found went with its job, and nothing is left to read.
  defp log_job_removed(state) do
    Logger.warning(
      "Job heal #{state.heal.id}: its message was sent, but its job was removed before the " <>
        "delivery was marked, so nothing sends it again"
    )
  end

  # --- a confirmed send the run could not conclude (HEAL-2) ------------------------
  #
  # A send went out and the run could not conclude it: its mark was refused,
  # for a lost lease or by the store itself, or in the app, once the row went
  # out, the read before the card or the count of an attempt whose card was
  # not sent found the lease lost (`card_stopped/4`). A clean run of the job
  # closes its heal whatever this run is doing, and no read before a send can
  # keep that close from landing between it and the channel taking the
  # message, so the owner may have been told of a failure that is over. This
  # is the one place that decides what follows, whichever step found it. The
  # heal is read once more. One that was closed, however, keeps its message
  # in history as a delivered one is (the owner was sent it, and only the
  # mark was refused), at once, before anything else is tried; one a clean
  # run closed healed then gets one line saying what holds now
  # (`follow_up/4`). One not closed gets nothing from this run: the run that
  # holds it now, or the pass that claims it once its lease runs out, sends
  # and marks, and that mark writes the row. A closed heal is never claimed
  # again, so no other run follows this one for it.
  defp overtaken(state, inbox, {outgoing, sent} = went_out, refusal) do
    case Repo.job_heals_call({:get, state.heal.id}, server: state.repo) do
      {:ok, %{state: "closed"} = closed} ->
        log_unmarked(state, refusal, :closed)
        record_history(state, inbox, sent_text(outgoing, sent))
        after_close(state, inbox, went_out, closed)

      {:ok, _open_or_claimed_again} ->
        log_unmarked(state, refusal, :open)

      {:error, reason} ->
        log_unmarked(state, refusal, {:unread, reason})
    end
  end

  # What the log says of a send whose mark did not land, once the heal was
  # read (`found`), so that it holds either way. A lease lost is a close,
  # after which nothing sends the message again (a clean run's close is
  # followed by one line), or a later claim, whose run may. A mark the store
  # refused leaves an open heal's lease to run out and a later pass to send
  # the message again, and a closed heal's message sent no more.
  defp log_unmarked(state, :lease_lost, found) do
    Logger.warning(
      "Job heal #{state.heal.id}: its message was sent, but its lease was lost before the " <>
        "delivery was marked: the heal was closed, and nothing sends it again, or a later " <>
        "claim holds it, whose run may send it again"
    )

    log_unread(state, found)
  end

  defp log_unmarked(state, refusal, :closed) do
    Logger.warning(
      "Job heal #{state.heal.id}: its message was sent, but the delivery could not be " <>
        "marked (#{inspect(refusal)}): the heal was closed, so nothing sends it again"
    )
  end

  defp log_unmarked(state, refusal, :open) do
    Logger.warning(
      "Job heal #{state.heal.id}: its message was sent, but the delivery could not be " <>
        "marked (#{inspect(refusal)}), so a later pass may send it again"
    )
  end

  defp log_unmarked(state, refusal, {:unread, reason}) do
    Logger.warning(
      "Job heal #{state.heal.id}: its message was sent, but the delivery could not be " <>
        "marked (#{inspect(refusal)}), and whether its heal was closed could not be read " <>
        "(#{inspect(reason)}): if it is still open a later pass may send it again, and if " <>
        "it was closed its message is not kept in history and no line follows"
    )
  end

  defp log_unread(state, {:unread, reason}) do
    Logger.warning(
      "Job heal #{state.heal.id}: whether its heal was closed could not be read " <>
        "(#{inspect(reason)}), so its message is not kept in history and no line follows"
    )
  end

  defp log_unread(_state, _closed_or_open), do: :ok

  # What went out, as history keeps it: in the app, the row alone when its
  # card was not sent; otherwise the whole message, as a delivered one is
  # kept (a card's lines and detail).
  defp sent_text({:app_card, _card, row, _spec}, :row_sent), do: row
  defp sent_text(outgoing, :all_sent), do: history_text(outgoing)

  # Only a clean run's close is followed by the line.
  defp after_close(state, inbox, {outgoing, sent}, %{outcome: "healed"} = healed) do
    card_ended(state, outgoing, sent)
    follow_up(state, inbox, outgoing, healed)
  end

  defp after_close(_state, _inbox, _sent, _closed_otherwise), do: :ok

  # The clean run's settle told the app the card ended when it closed the
  # heal (`Jobs.Runner`), which can come before the card reached the app,
  # and the app shows a card it is offered until it is told it ended: so it
  # is told again once the card went out. A chat's card is told nothing
  # (`HealCard.announce_ended/3`); the line tells the owner there.
  defp card_ended(state, {:app_card, _card, _row, _spec}, :all_sent),
    do:
      HealCard.announce_ended(
        [state.heal.id],
        :expired,
        [repo: state.repo] ++ state.heal_card_opts
      )

  defp card_ended(_state, _outgoing, _sent), do: :ok

  # One line, once: to the inbox the heal holds, through the one text send,
  # one attempt and no ladder (the attempts a ladder counts are the closed
  # heal's), under the line's own key (`HealMessage.send_key/1` of the heal
  # as closed), saying what the clean run's close proved for the heal's kind
  # (`HealMessage.recovered/4`).
  defp follow_up(state, inbox, outgoing, healed) do
    case recovered_line(state, outgoing, healed) do
      {:ok, line} ->
        send_follow_up(state, inbox, healed, line)

      {:error, reason} ->
        Logger.warning(
          "Job heal #{state.heal.id}: a clean run has since closed it, and the line saying " <>
            "so could not be built (#{inspect(reason)})"
        )
    end
  end

  defp recovered_line(state, outgoing, healed) do
    with {:ok, facts} <- Repo.job_heals_call({:message_facts, healed.id}, server: state.repo),
         do:
           {:ok,
            HealMessage.recovered(facts, healed.closed_at, card?(outgoing), state.clock_opts)}
  end

  # Whether the message that went out was a proposal's: a chat's card, or
  # the app's row and its card.
  defp card?({:text, _text}), do: false
  defp card?(_card_or_app_card), do: true

  # Traced as a delivery of the line (`outcome` healed); one that could not
  # be sent is traced and logged, and nothing sends it again.
  defp send_follow_up(state, inbox, healed, line) do
    facts = %{platform: inbox.platform, outcome: "healed"}

    case send_once(state, inbox, {:text, line, text_opts(state, healed)}) do
      :ok ->
        trace(state, "delivered", facts)
        keep_history(state, inbox, line)

      {:error, reason} ->
        trace(state, "delivery_failed", Map.merge(facts, %{dead_letter: false, error: reason}))

        Logger.warning(
          "Job heal #{state.heal.id}: a clean run has since closed it, and the line saying " <>
            "so could not be sent (#{inspect(reason)}); nothing sends it again"
        )
    end
  end

  # --- the history --------------------------------------------------------------------

  # The history holds the message without the heal run's note
  # (`HealMessage.history_copy/2`): the owner was sent it, and the main agent
  # reads it only through `get_job_run`, as outside content. Written after a
  # confirmed send whose mark landed, or whose mark found the heal closed.
  defp record_history(state, inbox, text),
    do: keep_history(state, inbox, HealMessage.history_copy(text, note(state)))

  # Only for an inbox keyed as a turn there is
  # (`OwnerInbox.history_conversation/1`: a DM, or the app's conversation).
  defp keep_history(state, inbox, text) do
    case OwnerInbox.history_conversation(inbox) do
      {:ok, key} -> add_history(state, key, text)
      :error -> :ok
    end
  end

  defp note(%{heal: heal}), do: Map.get(heal, :note)

  defp add_history(state, key, text) do
    :ok =
      ConversationStore.add_message(key, "assistant", text,
        kind: "chat_message",
        metadata: %{job_heal: state.heal.id},
        server: state.conversation_store
      )
  catch
    :exit, reason ->
      Logger.warning(
        "Job heal #{state.heal.id}: its message was delivered, but writing it to the " <>
          "conversation's history exited: #{inspect(reason)}"
      )
  end

  # A verdict's concluding write closed the heal still failing (§5.9).
  defp trace_concluded(%{conclusion: "verdict"} = heal),
    do: trace_heal(heal, "closed", %{outcome: "still_failing"})

  defp trace_concluded(_heal), do: :ok

  # A rerun's one run, asked for after the concluding write that stamped the
  # ask, so the run's settle finds the heal watching. Once per heal: a heal
  # whose rerun was stamped before asks for none, and a verdict never reruns.
  # The message said the run was asked for, which holds whatever comes of it;
  # what did is recorded on the heal before it is traced, and a refusal
  # leaves the heal waiting on the owner, since no run is coming.
  defp rerun_once(%{heal: %{conclusion: "first", decision: "rerun", rerun_at: nil}} = state) do
    settle_rerun(state.heal, start_rerun(state),
      repo_opts: [server: state.repo],
      now: now(state),
      timeout_ms: state.rerun_timeout_ms
    )
  end

  defp rerun_once(_state), do: :ok

  @doc """
  What came of a heal's rerun, from what its ask came back with (as
  `rerun_outcome/2` reads it): recorded on the heal by the one write of a
  rerun's outcome (`{:rerun_outcome, ...}`, which lands once only), then
  logged and traced as the `rerun` step. The heal run settles its own ask
  here; the Scheduler, the ask it makes for a heal whose run ended between
  its concluding write and this record (`Jobs.Scheduler`). `opts`:
  `:repo_opts` (the Repo call's options), `:now`, and `:timeout_ms`, how long
  the ask was waited for.
  """
  @spec settle_rerun(
          map(),
          {:ok, map()}
          | {:error, term()}
          | {:exit, term()}
          | {:not_asked, term()}
          | {:too_late, non_neg_integer()},
          keyword()
        ) :: :ok
  def settle_rerun(%{id: id} = heal, result, opts) when is_binary(id) and is_list(opts) do
    {outcome, facts} = rerun_outcome(result, Keyword.fetch!(opts, :timeout_ms))
    record_rerun(heal, outcome, Keyword.fetch!(opts, :repo_opts), Keyword.fetch!(opts, :now))
    log_rerun(heal, outcome, facts)
    trace_heal(heal, "rerun", Map.put(facts, :rerun_outcome, outcome))
  end

  # The path "run now" takes (`run_job_now`): the cue rule, then the
  # Scheduler's own claim and start, asked of the Scheduler registered under
  # its name now. The check is a read of the store before any ask, so what
  # stops it (a refusal, an error, an exit) is kept apart as `{:not_asked, _}`:
  # it is no answer of the Scheduler's. An exit of the call itself is kept as
  # it is. `rerun_outcome/2` reads both.
  defp start_rerun(state) do
    case check_rerun(state) do
      :ok -> ask_rerun(state)
      {:error, reason} -> {:not_asked, reason}
    end
  end

  defp check_rerun(%{heal: %{job_id: job_id}} = state) do
    Registry.check_run_now(job_id, repo: state.repo)
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp ask_rerun(%{heal: %{job_id: job_id}} = state) do
    Scheduler.run_now(state.scheduler, job_id, now: now(state), timeout: state.rerun_timeout_ms)
  catch
    :exit, reason -> {:exit, reason}
  end

  @doc """
  What came of a rerun's "run now", from what came back: the Scheduler's
  reply (`{:ok, run}` or `{:error, reason}`), the call's exit
  (`{:exit, reason}`), the check before the call that stopped it
  (`{:not_asked, reason}`), or the Scheduler's own finding that the rerun is
  too late to start, so many seconds after its stamp (`{:too_late, seconds}`),
  with how long the call was waited for. Returns the
  outcome `job_heals.rerun_outcome` records and what the trace and the log
  say of it.

  `refused`, which takes the heal to waiting, only for what proves no run will
  come of this ask; anything that leaves a run possible, or does not say, is
  `unanswered`, and the heal keeps watching, so a run that does start and
  fails still reaches the owner as the verdict.

  The replies `Scheduler.run_now/3` can give (`manual_run/3`,
  `manual_run_job/3`, `claim_manual_run/3`) are `{:ok, run}`,
  `{:error, :already_running}`, `:expired`, `:not_runnable`, `:not_found`
  and the store's own `:disabled`, `:repo_timeout`, `:busy` and any error a
  query returned; `Registry.check_run_now/2` gives `:ok`, the cue sentence,
  `:not_found`, a store error, or exits.
  """
  @spec rerun_outcome(
          {:ok, map()}
          | {:error, term()}
          | {:exit, term()}
          | {:not_asked, term()}
          | {:too_late, non_neg_integer()},
          pos_integer()
        ) :: {String.t(), map()}
  def rerun_outcome(result, timeout_ms) when is_integer(timeout_ms) and timeout_ms > 0,
    do: classify_rerun(result, timeout_ms)

  # The Scheduler claimed the job and started its run.
  defp classify_rerun({:ok, %{id: run_id}}, _timeout_ms), do: {"started", %{run_id: run_id}}

  # A run already holds the job (the Scheduler read it running, or the claim
  # found a run queued or running): its settle concludes the heal, as the
  # rerun's would.
  defp classify_rerun({:error, :already_running}, _timeout_ms), do: {"running", %{}}

  # Replies that prove no run comes of the ask, each read before any claim
  # or by a claim whose transaction rolled back: `:expired` (the job read past
  # its expiry never runs again), `:not_runnable` (read paused, disabled or
  # done, or the claim's own read of it found it so), `:not_found` (the job is
  # gone), `:disabled` (the store keeps nothing, so no claim can be written).
  defp classify_rerun({:error, reason}, _timeout_ms)
       when reason in [:expired, :not_runnable, :not_found, :disabled],
       do: {"refused", %{error: reason}}

  # Every other reply says only "I do not know": `:repo_timeout` (a claim the
  # store had started before its caller's deadline still finishes and can
  # commit late), `:busy` (a claim the store left open can commit with a
  # later write), and any error a query passed on. A run may follow it.
  defp classify_rerun({:error, reason}, _timeout_ms), do: {"unanswered", unclear(reason)}

  # The check before the call stopped it (the cue rule refused, the job is
  # gone, or the store could not be read): the Scheduler was never asked, so
  # no run can come of it, whatever the store does later with that read.
  defp classify_rerun({:not_asked, reason}, _timeout_ms),
    do: {"refused", %{error: {:not_asked, reason}}}

  # The Scheduler's recovery found the rerun past the freshness window and
  # asked for nothing: no run of this ask, but the job's next run is still
  # the one the heal watches, so it is no refusal.
  defp classify_rerun({:too_late, late_s}, _timeout_ms),
    do:
      {"unanswered",
       %{late_s: late_s, error: "concluded #{late_s}s ago, past the run freshness window"}}

  # No Scheduler was registered under the name at that instant: the call
  # reached nobody, so no run can come of it.
  defp classify_rerun({:exit, {:noproc, _call}}, _timeout_ms),
    do: {"refused", %{error: {:scheduler_unavailable, :noproc}}}

  # The call ran out of time: it is still in the Scheduler's queue and may
  # yet be served, so a run may still start.
  defp classify_rerun({:exit, {:timeout, _call}}, timeout_ms),
    do: {"unanswered", %{error: "run now gave no answer within #{timeout_ms}ms"}}

  # Any other exit (killed, shut down, restarted, stopped, crashed) means the
  # Scheduler had taken the call and stopped while it held it. Its claim may
  # already have landed, and the restarted Scheduler adopts or reaps that
  # run, so a run may still start: never a refusal, which would leave the
  # heal waiting while that run's failure joined it unheard.
  defp classify_rerun({:exit, {reason, _call}}, _timeout_ms), do: {"unanswered", stopped(reason)}

  # An exit of no known shape proves nothing either.
  defp classify_rerun({:exit, reason}, _timeout_ms), do: {"unanswered", stopped(reason)}

  defp unclear(reason) do
    said = reason |> inspect() |> String.slice(0, @stop_reason_max)

    %{
      error:
        "the Scheduler could not tell whether a run was claimed (#{said}); the run may " <>
          "still start"
    }
  end

  # A crash's reason can carry a whole state, so only its start is said.
  defp stopped(reason) do
    said = reason |> inspect() |> String.slice(0, @stop_reason_max)

    %{
      error: "the Scheduler stopped while it held the request (#{said}); the run may still start"
    }
  end

  defp record_rerun(heal, outcome, repo_opts, now) do
    case Repo.job_heals_call({:rerun_outcome, heal.id, outcome, now}, repo_opts) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Job heal #{heal.id}: what came of its rerun (#{outcome}) could not be " <>
            "recorded: #{inspect(reason)}"
        )
    end
  end

  defp log_rerun(_heal, "started", _facts), do: :ok

  defp log_rerun(heal, "running", _facts) do
    Logger.info(
      "Job heal #{heal.id}: its job was already running, so that run is the one the " <>
        "heal watches"
    )
  end

  defp log_rerun(heal, "unanswered", %{late_s: late_s}) do
    Logger.warning(
      "Job heal #{heal.id}: its rerun was concluded #{late_s}s ago and what came of it was " <>
        "never recorded; that is past the window a run of the Scheduler's own may start in, " <>
        "so none is asked for, and the heal watches the job's next run"
    )
  end

  defp log_rerun(heal, "unanswered", facts) do
    Logger.warning(
      "Job heal #{heal.id}: its rerun was asked for, and whether a run started is not " <>
        "known (#{facts.error}); the heal watches the job's next run"
    )
  end

  defp log_rerun(heal, "refused", %{error: {:not_asked, reason}}) do
    Logger.warning(
      "Job heal #{heal.id}: its rerun was never asked for: the check before it " <>
        "stopped it (#{inspect(reason)}); no run started, so the heal waits on the owner"
    )
  end

  defp log_rerun(heal, "refused", facts) do
    Logger.warning(
      "Job heal #{heal.id}: its rerun did not start (#{inspect(facts.error)}); the " <>
        "heal waits on the owner, and its record says so"
    )
  end

  # --- an attempt that did not deliver ------------------------------------------------

  # A run that ends before its send. With no inbox the delivery is already a
  # dead letter (`inbox/1`). A lost lease, or a card whose send was
  # concluded, leaves a heal another run or a close holds now, and a job not
  # found was removed with its heal: none is this run's to count. Any other
  # end is an attempt that did not deliver,
  # counted and decided as a failed send is, so one that recurs ends at the
  # attempt cap or a day on as a dead letter.
  defp unsent(_state, :no_delivery_target), do: :ok

  defp unsent(state, reason) when reason in [:lease_lost, :card_concluded, :not_found],
    do: log_unsent(state, reason)

  defp unsent(state, reason) do
    Logger.warning(
      "Job heal #{state.heal.id}: its message was not sent (#{inspect(reason)}); the attempt " <>
        "is counted"
    )

    attempt_failed(state, nil, {:unsent, reason})
  end

  # A failed send, or an end before it (`{:unsent, reason}`), counted on the
  # heal under this run's lease (`attempt/3`). A dead letter that landed
  # concluded the heal, so the rerun is this run's to ask for.
  defp attempt_failed(state, inbox, reason) do
    state.heal
    |> attempt(reason, count_opts(state, inbox))
    |> after_attempt(state)
  end

  defp after_attempt(:dead_letter, state), do: rerun_once(state)
  defp after_attempt(:retry, _state), do: :ok
  defp after_attempt({:error, reason}, state), do: log_write(state, {:error, reason})

  defp count_opts(state, inbox),
    do: [repo_opts: [server: state.repo], now: now(state), inbox: inbox]

  @doc """
  Counts the end of a heal run that ended abnormally (a raise, an exit, a
  kill), at its DOWN, in the Scheduler that monitored it: the attempt that
  run was making did not deliver, so it is counted on `heal` under the lease
  that run held (`heal.lease_token`), by the one count a failed send and an
  end before the send take (`attempt/3`). The write is guarded on that lease:
  a run that had concluded its send, counted its own end or lost its lease
  counts nothing, and neither does one whose job was removed, its heal with
  it. A dead letter it writes concludes the heal, and the
  Scheduler's recovery asks for its rerun (`Jobs.Scheduler`). The end is
  kept by its kind, never its words. A heal whose lease is not known (the
  Scheduler could not read it when it adopted the run) is not counted: its
  lease runs out and a later claim takes it. `opts`: `:repo_opts`, `:now`.
  """
  @spec count_ended_run(map(), term(), keyword()) :: :ok
  def count_ended_run(%{id: id} = heal, down_reason, opts)
      when is_binary(id) and is_list(opts) do
    case heal do
      %{lease_token: token} when is_binary(token) ->
        heal
        |> attempt({:heal_run_ended, end_kind(down_reason)}, opts)
        |> log_ended(heal)

      %{lease_token: nil} ->
        log_ended({:error, :lease_lost}, heal)

      _lease_unknown ->
        Logger.warning(
          "Job heal #{id}: its heal run ended abnormally with its lease unknown, so the " <>
            "attempt is not counted; the lease runs out and a later claim takes the heal"
        )
    end
  end

  defp log_ended(counted, _heal) when counted in [:retry, :dead_letter], do: :ok

  defp log_ended({:error, :lease_lost}, heal) do
    Logger.info(
      "Job heal #{heal.id}: its heal run no longer held its lease when it ended, so there " <>
        "is no attempt to count"
    )
  end

  # A dead letter's write reads the heal first (`conclude/5`), so a heal that
  # went with its job answers `:not_found` there: no row is left to count on,
  # and no claim comes for it.
  defp log_ended({:error, :not_found}, heal) do
    Logger.warning(
      "Job heal #{heal.id}: its job was removed before its heal run ended, so there is " <>
        "nothing to count"
    )
  end

  defp log_ended({:error, reason}, heal) do
    Logger.warning(
      "Job heal #{heal.id}: its heal run's end could not be counted (#{inspect(reason)}); " <>
        "the lease runs out and a later claim takes the heal"
    )
  end

  # What an abnormal end is kept as: an exception by its module, an exit of a
  # call by its reason, nothing more, since its words can carry the content
  # it was built over.
  defp end_kind({%{__exception__: true} = error, _stacktrace}), do: error.__struct__

  defp end_kind({reason, {module, function, _args}})
       when is_atom(reason) and is_atom(module) and is_atom(function),
       do: {:exit, reason}

  defp end_kind(reason) when is_atom(reason), do: reason
  defp end_kind(_reason), do: :other

  # The one count of an attempt that did not deliver, from the row as the
  # claim read it: the next attempt set by the harness ladder, the heal open
  # again with its lease let go; or, at the cap, a day after the heal became
  # due, or for a send's error no wait clears, a dead letter (`dead?/4`).
  # Traced once the write has landed. `{:error, :lease_lost}` when the lease
  # is gone, and nothing is written.
  defp attempt(heal, reason, opts) do
    attempts = heal.delivery_attempts + 1

    if dead?(reason, attempts, heal, Keyword.fetch!(opts, :now)),
      do: dead_letter(heal, reason, attempts, opts),
      else: retry_later(heal, reason, attempts, opts)
  end

  defp retry_later(heal, reason, attempts, opts) do
    now = Keyword.fetch!(opts, :now)
    next = DateTime.add(now, backoff_ms(attempts, reason), :millisecond)
    failure = %{attempts: attempts, next_delivery_at: next, error: inspect(reason)}
    request = {:delivery_failed, heal.id, heal.lease_token, failure, now}

    with :ok <- Repo.job_heals_call(request, Keyword.fetch!(opts, :repo_opts)) do
      trace_heal(heal, "delivery_failed", %{attempts: attempts, dead_letter: false, error: reason})

      :retry
    end
  end

  # A message is a day old from when it became due: the heal's opening, or
  # for a verdict the failure that reopened it. Only a send's error can be
  # one no wait clears; an end before the send waits for the cap or the day.
  defp dead?(reason, attempts, heal, now) do
    terminal?(reason) or attempts >= @max_attempts or
      DateTime.diff(now, due_since(heal), :second) >= @max_age_s
  end

  defp terminal?({:unsent, _reason}), do: false
  defp terminal?({:heal_run_ended, _kind}), do: false
  defp terminal?(reason), do: not Error.retryable?(reason)

  defp due_since(%{conclusion: "verdict", last_failed_at: %DateTime{} = at}), do: at
  defp due_since(%{opened_at: at}), do: at

  # The harness ladder (`Harness.DeliveryWorker`): 30 s after the first
  # failure, doubling to a 30 min cap, and never sooner than a rate limit's
  # own wait.
  defp backoff_ms(attempts, reason) do
    shift = min(attempts - 1, 20)
    ladder = min(@backoff_base_ms * Bitwise.bsl(1, shift), @backoff_cap_ms)

    case Error.retry_after_hint(reason) do
      {:ok, wait_ms} -> max(ladder, min(wait_ms, @backoff_cap_ms))
      :error -> ladder
    end
  end

  # A dead letter concludes the heal as a delivered send does, so a rerun
  # still starts and a verdict still closes.
  defp dead_letter(heal, reason, attempts, opts) do
    inbox = Keyword.get(opts, :inbox)
    failure = %{attempts: attempts, error: inspect(reason)}
    request = {:dead_letter, heal.id, heal.lease_token, failure, Keyword.fetch!(opts, :now)}

    with :ok <- Repo.job_heals_call(request, Keyword.fetch!(opts, :repo_opts)) do
      Logger.warning("Job heal #{heal.id}: its message is a dead letter: #{inspect(reason)}")

      trace_heal(heal, "delivery_failed", %{
        attempts: attempts,
        dead_letter: true,
        error: reason,
        platform: inbox && inbox.platform
      })

      trace_concluded(heal)
      :dead_letter
    end
  end

  # --- shared ------------------------------------------------------------------------

  defp write(state, request), do: Repo.job_heals_call(request, server: state.repo)

  defp log_write(state, {:error, reason}) do
    Logger.warning(
      "Job heal #{state.heal.id}: its delivery could not be recorded: #{inspect(reason)}"
    )
  end

  defp log_unsent(state, reason) do
    trace(state, "delivery_failed", %{dead_letter: false, error: reason})

    Logger.warning(
      "Job heal #{state.heal.id}: its message was not sent (#{inspect(reason)}); " <>
        unsent_said(reason)
    )
  end

  defp unsent_said(:not_found), do: "its job was removed, so there is nothing to count"

  defp unsent_said(_held_elsewhere),
    do: "another run or a close holds the heal now, so this run counts nothing"

  defp trace(state, phase, facts), do: trace_heal(state.heal, phase, facts)

  defp trace_heal(heal, phase, facts) do
    JobTelemetry.heal(
      phase,
      Map.merge(
        %{
          heal_id: heal.id,
          job_id: heal.job_id,
          subject_kind: heal.subject_kind,
          subject_id: heal.subject_id,
          failure_kind: heal.failure_kind,
          conclusion: heal.conclusion
        },
        facts
      )
    )
  end

  defp token(state), do: state.heal.lease_token
  defp now(state), do: state.clock.()
end
