defmodule FermixChannels.Gateway.Commands.Sandbox do
  @moduledoc false

  @behaviour FermixChannels.Gateway.Command

  require Logger

  alias FermixChannels.Companion.Output
  alias FermixChannels.Gateway
  alias FermixChannels.Gateway.ChannelRegistry
  alias FermixChannels.Gateway.Commands.Authorization
  alias FermixChannels.Gateway.Commands.Sandbox.Confirmations
  alias FermixChannels.Gateway.Message
  alias FermixCore.Capabilities.AccessGate
  alias FermixCore.Cues.Proposals
  alias FermixCore.Delivery.OwnerInbox
  alias FermixCore.Harness.Ledger
  alias FermixCore.Harness.Manager, as: RunManager
  alias FermixCore.Harness.RequestConfirmations
  alias FermixCore.Harness.RunQuestion
  alias FermixCore.Harness.SessionRun
  alias FermixCore.Memory.Scope
  alias FermixCore.Sandbox.Config
  alias FermixCore.Sandbox.ConfigMutation
  alias FermixCore.Sandbox.Mode

  @ttl_ms 60_000

  # What the owner is told when a deny or an Always allow found nothing waiting
  # (it ended, expired, is already running, or another answer took its token);
  # the confirm's twin is core's own sentence.
  @access_not_found "That request expired or was already handled."

  # `/always` answers a waiting follow-up's card, and a question waiting in its
  # call that offers it (`AccessGate.ask_in_call/4`); for anything else, this.
  @always_cards_only "Nothing waiting in this chat offers Always allow."

  # A question that offers Always allow, answered with it.
  @always_approved "Approved. Fermix will not ask this again."

  # What the owner is told when a confirmed access-sensitive run crashed.
  @access_outcome_unknown "Confirmed, but the command failed before it reported, so whether it " <>
                            "reached the device is unknown. Check it before sending it again."

  @typedoc "Where an agent-initiated grant request came from — binds the pending record to the owner's conversation."
  @type grant_origin :: %{
          optional(:ingress_context) => map(),
          channel: String.t(),
          chat_id: String.t(),
          thread_ts: term(),
          user_id: String.t() | nil,
          resume: grant_resume() | nil
        }

  @typedoc """
  Enough of the original inbound message to faithfully re-ingest it after the
  grant is confirmed, with what its parked turn had read (`provenance`,
  `FermixCore.Capabilities.UntrustedContent.resume_provenance/1`) so the re-run
  is the same request.
  """
  @type grant_resume :: %{
          required(:content) => String.t(),
          required(:reply_target) => String.t(),
          required(:sender) => String.t(),
          required(:provenance) => map()
        }

  @typedoc """
  What core passes to the injected approval closure: a directory grant from the
  `request_directory_access` tool, a coding run's vendor-config change for the
  owner to acknowledge before the next harness launch (GAP3-1), or an
  access-sensitive plugin command parked by `Capabilities.AccessGate` (its
  intent id; the call itself stays in core). The two that re-run a request
  hand what their turn had read (`provenance`). What the harness of a coding
  run asks comes from the run's own process (`Harness.RequestConfirmations`).
  """
  @type grant_request ::
          %{path: String.t(), reason: String.t(), diff: String.t(), provenance: map()}
          | %{acknowledge_vendor_config: String.t(), provenance: map()}
          | %{required(:access_sensitive) => String.t(), optional(:ttl_ms) => pos_integer()}
          | %{run_request: run_request(), ttl_ms: pos_integer()}

  @typedoc "One request of a coding run's harness, as it was when the chat was asked."
  @type run_request :: %{run_id: String.t(), decision_id: String.t(), digest: String.t()}

  # The longest window a request may name for its token (`AccessGate.Pending`'s
  # own bound): an effect whose owner reads a whole brief waits longer.
  @max_ttl_ms 15 * 60_000

  @impl true
  def name, do: "sandbox"

  @impl true
  def aliases, do: ["grant", "revoke", "confirm", "deny", "always"]

  @impl true
  def description, do: "Inspect or update sandbox policy."

  # Directory-grant subcommands demand strict operator role. The
  # `command_allowlist` (which admits a trusted guest for /new, /compact) must
  # never reach sandbox mutation: a guest's own /grant binds the pending record
  # to their origin, so `same_origin?` would otherwise let them self-approve
  # (SANDBOX_ACCESS_APPROVAL_FLOW). Read-only /sandbox status|explain and the
  # remaining /sandbox subcommands keep the owner-or-allowlist gate. Every
  # subcommand is in the approval family, so a process Fermix started cannot
  # answer or mint a prompt (`Authorization.in_person/1`).
  @operator_subcommands ["grant", "revoke", "confirm", "deny", "always"]

  @impl true
  def authorize(message, metadata, context) do
    with :ok <- Authorization.in_person(metadata) do
      if invoked_command(metadata) in @operator_subcommands do
        Authorization.operator_only(message, metadata, context)
      else
        Authorization.owner_only(message, metadata, context)
      end
    end
  end

  defp invoked_command(metadata) when is_map(metadata),
    do: Map.get(metadata, :command_name, "sandbox")

  @impl true
  def execute(message, reply_fn, context) do
    dispatch(command_name(message), args(message), message, reply_fn, context)
  end

  defp dispatch("sandbox", ["status"], _message, reply_fn, _context),
    do: reply(reply_fn, status_text())

  defp dispatch("sandbox", ["explain"], _message, reply_fn, _context),
    do: reply(reply_fn, explain_text())

  defp dispatch("sandbox", ["mode", mode], message, reply_fn, _context),
    do: propose({:set_mode, mode}, message, reply_fn)

  defp dispatch("sandbox", ["env", "allow", name], message, reply_fn, _context),
    do: propose({:add_env_passthrough, name, [source: :env, name: name]}, message, reply_fn)

  defp dispatch(
         "sandbox",
         ["env", "set", name, "--", command | args],
         message,
         reply_fn,
         _context
       ),
       do:
         propose(
           {:add_env_passthrough, name, [source: :command, command: command, args: args]},
           message,
           reply_fn
         )

  defp dispatch("sandbox", ["env", command, name], _message, reply_fn, _context)
       when command in ["deny", "unset"],
       do: apply_now({:remove_env_passthrough, name}, reply_fn)

  defp dispatch("sandbox", ["commands", "profile", profile], message, reply_fn, _context),
    do: propose({:set_command_profile, profile}, message, reply_fn)

  defp dispatch("sandbox", ["commands", "enable", preset], message, reply_fn, _context),
    do: propose({:enable_preset, preset}, message, reply_fn)

  defp dispatch("sandbox", ["commands", "disable", preset], _message, reply_fn, _context),
    do: apply_now({:disable_preset, preset}, reply_fn)

  defp dispatch("grant", ["path", path], message, reply_fn, _context),
    do: propose({:add_allowed_root, path}, message, reply_fn)

  defp dispatch("revoke", ["path", path], _message, reply_fn, _context),
    do: apply_now({:remove_allowed_root, path}, reply_fn)

  # A card of core's answer rail (a mandate's proposal, M60 §10.9, a
  # follow-up's card, or a heal's proposal, M106 §5.7) is core's, by its `cp_`
  # token or its id: durable in `memory.db`, and core checks the message's
  # origin against the chat it was sent to. Every other token is this store's.
  # `/always` answers a follow-up's card: Run, and no card for its later items
  # (the 2026-10-31 revision of M60_WATCHER_CODING_RUNS.md §3.4). In this
  # store it takes only a question waiting in its call that offers it.
  defp dispatch("confirm", [token], message, reply_fn, context) do
    if Proposals.answerable?(token),
      do: confirm_proposal(token, message, reply_fn, context),
      else: confirm(token, message, reply_fn, context)
  end

  defp dispatch("deny", [token], message, reply_fn, context) do
    if Proposals.answerable?(token),
      do: deny_proposal(token, message, reply_fn, context),
      else: deny(token, message, reply_fn, context)
  end

  defp dispatch("always", [token], message, reply_fn, context) do
    if Proposals.answerable?(token),
      do: always_allow_proposal(token, message, reply_fn, context),
      else: always(token, message, reply_fn, context)
  end

  defp dispatch(command, [], message, reply_fn, context)
       when command in ["confirm", "deny", "always"],
       do: answer_bare(command, message, reply_fn, context)

  defp dispatch(_name, _args, _message, reply_fn, _context),
    do:
      reply(
        reply_fn,
        "Usage: /sandbox status, /sandbox explain, /sandbox mode MODE, " <>
          "/sandbox env allow NAME, /sandbox env deny NAME, /sandbox env set NAME -- CMD [ARGS...], " <>
          "/sandbox env unset NAME, /sandbox commands enable PRESET, " <>
          "/sandbox commands disable PRESET, /grant path PATH, /revoke path PATH, " <>
          "/confirm [TOKEN], /deny [TOKEN], /always [TOKEN]"
      )

  defp propose(mutation, message, reply_fn) do
    current = Config.current()

    with {:ok, proposed} <- ConfigMutation.apply(current, mutation, dry_run: true) do
      if ConfigMutation.requires_confirmation?(current, proposed) do
        token = store_pending(mutation, message)
        diff = ConfigMutation.diff(current, proposed)

        reply_approval(
          reply_fn,
          %{
            kind: :sandbox,
            text: "Confirm sandbox change with /confirm #{token}\n#{diff}",
            lines: ["Change the sandbox settings?"],
            detail: diff,
            token: token,
            ttl_s: div(@ttl_ms, 1_000)
          }
        )
      else
        persist(proposed, reply_fn)
      end
    else
      {:error, reason} -> reply(reply_fn, "Sandbox change rejected: #{format_error(reason)}")
    end
  end

  defp apply_now(mutation, reply_fn) do
    current = Config.current()

    with {:ok, config} <- ConfigMutation.apply(current, mutation, dry_run: true),
         :ok <- ConfigMutation.persist(config) do
      reply(reply_fn, "Sandbox updated.\n#{ConfigMutation.diff(current, config)}")
    else
      {:error, reason} -> reply(reply_fn, "Sandbox change rejected: #{format_error(reason)}")
    end
  end

  @doc """
  Store (or dedupe) an agent-initiated grant request as a pending confirmation,
  bound to the owner's conversation origin. This is the channels-side seam the
  gateway's injected `approval_fn` closure calls from inside an operator turn
  (the `request_directory_access` tool, and a coding-harness launch waiting on a
  vendor-config acknowledgment). Returns `{:ok, token, :existing}` when a live
  pending record for the same mutation + origin already exists (no second owner
  prompt), otherwise stores a new record and returns `{:ok, token, :new}`. An
  access-sensitive request may name its token's window (`ttl_ms`, at most 15
  minutes), and what a coding run asks names the time that the run has left;
  every other lives for 60 seconds.
  """
  @spec store_pending_grant(grant_request(), grant_origin()) ::
          {:ok, String.t(), :new | :existing}
  def store_pending_grant(request, %{} = origin) when is_map(request) do
    mutation = grant_mutation(request)

    case find_live_pending(mutation, origin) do
      {:ok, token} ->
        {:ok, token, :existing}

      :error ->
        token = token()
        record = grant_pending_record(mutation, origin, grant_ttl_ms(request))
        :ok = Confirmations.store(token, record)
        {:ok, token, :new}
    end
  end

  defp grant_ttl_ms(%{access_sensitive: _intent, ttl_ms: ttl_ms})
       when is_integer(ttl_ms) and ttl_ms > 0 and ttl_ms <= @max_ttl_ms,
       do: ttl_ms

  # A run's harness waits for its answer, so that can take as long as the run.
  defp grant_ttl_ms(%{run_request: _request, ttl_ms: ttl_ms}) do
    longest = SessionRun.longest_ms()
    if ttl_ms in 1..longest, do: ttl_ms, else: refuse_window(ttl_ms, longest)
  end

  defp grant_ttl_ms(%{ttl_ms: ttl_ms}), do: refuse_window(ttl_ms, @max_ttl_ms)

  defp grant_ttl_ms(_request), do: @ttl_ms

  defp refuse_window(ttl_ms, longest),
    do: raise(ArgumentError, "a grant's window must be 1..#{longest} ms: #{inspect(ttl_ms)}")

  defp grant_mutation(%{path: path}) when is_binary(path), do: {:add_allowed_root, path}

  defp grant_mutation(%{acknowledge_vendor_config: run_id}) when is_binary(run_id),
    do: {:acknowledge_vendor_config, run_id}

  defp grant_mutation(%{access_sensitive: intent_id}) when is_binary(intent_id),
    do: {:access_sensitive, intent_id}

  defp grant_mutation(%{run_request: %{run_id: _, decision_id: _, digest: _} = request}),
    do: {:run_request, request}

  defp find_live_pending(mutation, origin) do
    now = now_ms()

    Confirmations.list()
    |> Enum.find(fn {_token, record} -> live_match?(record, mutation, origin, now) end)
    |> case do
      {token, _record} -> {:ok, token}
      nil -> :error
    end
  end

  defp live_match?(record, mutation, origin, now) do
    Map.get(record, :mutation) == mutation and waits?(record, now) and
      record.channel == origin.channel and record.chat_id == origin.chat_id and
      record.thread_ts == origin.thread_ts and record.user_id == origin.user_id and
      Map.get(record, :ingress_context) == Map.get(origin, :ingress_context)
  end

  defp grant_pending_record(mutation, origin, ttl_ms) do
    %{
      mutation: mutation,
      channel: origin.channel,
      chat_id: origin.chat_id,
      thread_ts: origin.thread_ts,
      user_id: origin.user_id,
      resume: Map.get(origin, :resume),
      expires_at: now_ms() + ttl_ms
    }
    |> maybe_put(:ingress_context, Map.get(origin, :ingress_context))
  end

  # Until it was answered, ended otherwise or ran out of time.
  defp waits?(record, now), do: record.expires_at >= now and not is_map_key(record, :ended)

  @doc """
  What the harness of the coding run `run_id` asked waits for no answer of this
  chat's any more: the requests of these IDs, or all there are. Their tokens
  stay, to say `how` that came. One whose message never reached the chat
  (`:unsent`) is gone.
  """
  @spec end_run_requests(String.t(), [String.t()] | :all, RequestConfirmations.ended()) :: :ok
  def end_run_requests(run_id, decisions, how)
      when is_binary(run_id) and (decisions == :all or is_list(decisions)) do
    for {token, %{mutation: {:run_request, %{run_id: ^run_id} = asked}}} <- Confirmations.list(),
        decisions == :all or asked.decision_id in decisions,
        do: end_run_request(token, how)

    :ok
  end

  defp end_run_request(token, :unsent), do: Confirmations.take(token)
  defp end_run_request(token, how), do: Confirmations.finish(token, how)

  # An answer tells the apps its card's end first, then replies; the reply is
  # given the token and whether they were told (`echo/2`).
  defp confirm(token, message, reply_fn, context) do
    case take_pending(token, message) do
      {:ok, %{mutation: {:run_request, asked}}} ->
        answer_run(asked, :allow_once, reply_fn, context)

      {:ok, record} ->
        told = notify_approval(context, :sandbox, token, :approved)
        apply_confirmed(record, {token, told}, reply_fn, context)

      {:error, {:ended, how}} ->
        reply(reply_fn, RunQuestion.gone(how))

      {:error, reason} ->
        reply(reply_fn, "Confirmation failed: #{inspect(reason)}")
    end
  end

  defp deny(token, message, reply_fn, context) do
    case take_pending(token, message) do
      {:ok, %{mutation: {:run_request, asked}}} ->
        answer_run(asked, :deny, reply_fn, context)

      {:ok, record} ->
        told = notify_approval(context, :sandbox, token, :denied)
        reply_part(reply_fn, deny_record(record, {token, told}))

      {:error, {:ended, how}} ->
        reply(reply_fn, RunQuestion.gone(how))

      {:error, reason} ->
        reply(reply_fn, "Denial failed: #{inspect(reason)}")
    end
  end

  # What the harness of a coding run asked, answered by the owner: the run passes
  # it on, and the chat is told what became of it. That can take as long as the
  # harness does, so it is done on the task supervisor (the `spawn_resume/2`
  # hop). No card in an app stands for such a request, so none is ended.
  defp answer_run(%{run_id: run_id} = asked, answer, reply_fn, context) do
    finish = defer_command(context)
    manager = Map.get(context, :harness_manager, RunManager)
    given = asked |> Map.take([:decision_id, :digest]) |> Map.put(:answer, answer)

    {:ok, _pid} =
      Task.Supervisor.start_child(FermixCore.TaskSupervisor, fn ->
        result = RunManager.answer(run_id, given, manager)
        reply(reply_fn, RunQuestion.said(answer, result))
        settle_command(finish, result)
      end)

    :ok
  end

  # Every deny reaches the gate (M84 D3): a call waiting in its own process for
  # the owner is answered `:denied` at once, and its turn tells the owner the
  # outcome, so the reply says only that (the twin of confirm's "Approved.");
  # a parked call is dropped, so nothing of it can run. Every deny surface
  # sends `/deny`: the typed command, a chat's Deny button (`ApprovalButton`),
  # the Mac app's and the phone's card (`Companion.Output.approval/1`'s
  # `deny_command`) and the owner's own inbox. A reply that only repeats the
  # card's end names the card (`echo/2`); one that says more is text.
  defp deny_record(%{mutation: {:access_sensitive, intent_id}}, answered) do
    case AccessGate.deny(intent_id) do
      {:ok, :in_call} -> echo(answered, "Denied.")
      {:ok, :parked} -> echo(answered, "Not sent: the command was not approved.")
      {:error, :not_found} -> {:text, @access_not_found}
    end
  end

  defp deny_record(%{mutation: {:acknowledge_vendor_config, _run_id}}, _answered) do
    {:text,
     "Not acknowledged — coding runs there stay paused until you confirm the change " <>
       "when the next one asks, or revert or commit it."}
  end

  defp deny_record(_grant, answered),
    do: echo(answered, "Sandbox change denied — the pending grant was discarded.")

  # A coding run's vendor-config change, acknowledged by the owner (GAP3-1): the
  # ledger row is marked resolved, so the next harness launch there proceeds, and
  # the request that was waiting on it resumes like an agent-initiated grant.
  defp apply_confirmed(
         %{mutation: {:acknowledge_vendor_config, run_id}} = record,
         {token, _told},
         reply_fn,
         context
       ) do
    case Ledger.clear_vendor_config(run_id, server: Map.fetch!(context, :memory_repo)) do
      {:ok, _row} -> finish_acknowledge(record, token, reply_fn, context)
      {:error, reason} -> reply(reply_fn, "Acknowledgment failed: #{format_error(reason)}")
    end
  end

  # An access-sensitive command the owner confirmed. A call waiting in its own
  # process for the answer (a sign-in, `AccessGate.ask_in_call/3`) is answered
  # here, at once, and the turn reports what happened, so the owner reads only
  # that it was approved. Otherwise core runs exactly the recorded call
  # (`AccessGate.confirm/2`) and this chat gets its outcome once; a request that
  # no longer waits is answered there. Nothing is re-ingested: the daemon runs
  # the call, not a new model turn.
  defp apply_confirmed(%{mutation: {:access_sensitive, intent_id}}, answered, reply_fn, context) do
    case AccessGate.confirm_in_call(intent_id) do
      :ok -> reply_part(reply_fn, echo(answered, "Approved."))
      {:error, :not_in_call} -> spawn_access_confirm(intent_id, reply_fn, context)
    end
  end

  # A confirmed grant persists exactly like an owner-typed `/confirm`; the only
  # addition is the auto-resume branch for an agent-initiated record.
  defp apply_confirmed(record, {token, _told}, reply_fn, context) do
    current = Config.current()

    with {:ok, config} <- ConfigMutation.apply(current, record.mutation, dry_run: true),
         :ok <- ConfigMutation.persist(config) do
      finish_confirm(record, token, reply_fn, context, ConfigMutation.diff(current, config))
    else
      {:error, reason} -> reply(reply_fn, "Sandbox change rejected: #{format_error(reason)}")
    end
  end

  # The apps are told the card's end (`Companion.Requests`' resolution, which
  # announces `approval_resolved` before it returns): `:ok` once they were, or
  # when no app is behind this chat; `:untold` when the telling failed, which
  # is logged, and then no reply names the card (`echo/2`).
  defp notify_approval(context, kind, token, outcome) do
    case Map.get(context, :approval_resolution_fn) do
      nil ->
        :ok

      callback when is_function(callback, 1) ->
        run_approval_callback(callback, kind, token, outcome)
    end
  end

  defp run_approval_callback(callback, kind, token, outcome) do
    case callback.(%{kind: kind, token: token, outcome: outcome}) do
      :ok -> :ok
      other -> log_approval_callback_failure(kind, outcome, other)
    end
  rescue
    error -> log_approval_callback_failure(kind, outcome, error)
  catch
    caught_kind, reason -> log_approval_callback_failure(kind, outcome, {caught_kind, reason})
  end

  # The failure itself must reach the log: "callback failed" with no reason is
  # undiagnosable when an approval card sticks un-resolved.
  defp log_approval_callback_failure(kind, outcome, error) do
    Logger.error(
      "#{kind} approval resolution callback failed after #{outcome}: #{inspect(error)}"
    )

    :untold
  end

  # Three shapes: an owner-typed `/grant` record has no `:resume` key (unchanged
  # "Sandbox updated." reply); an agent request on a re-ingestable channel carries
  # a resume intent (auto-resume); an agent request on a one-shot origin (CLI)
  # carries `resume: nil` (owner re-runs manually).
  defp finish_confirm(record, token, reply_fn, context, diff) do
    case Map.fetch(record, :resume) do
      :error ->
        reply(reply_fn, "Sandbox updated.\n#{diff}")

      {:ok, %{content: _content} = resume} ->
        reply(reply_fn, "Sandbox updated. Access granted — resuming your request.\n#{diff}")
        resume_request(record, resume, token, context)

      {:ok, nil} ->
        reply(reply_fn, "Sandbox updated. Access granted — re-run your request.\n#{diff}")
    end
  end

  # Always an agent-initiated record, so it carries a resume intent: a chat
  # re-ingests the waiting request, a one-shot origin (CLI) re-runs it.
  defp finish_acknowledge(record, token, reply_fn, context) do
    case Map.fetch!(record, :resume) do
      %{content: _content} = resume ->
        reply(reply_fn, "Acknowledged — resuming your request.")
        resume_request(record, resume, token, context)

      nil ->
        reply(reply_fn, "Acknowledged — re-run your request.")
    end
  end

  # Re-ingest the original request as a fresh inbound message so authorization,
  # reply_fn, and queueing all happen exactly as for real inbound (the grant is
  # now live). Dispatched async on the task supervisor: `confirm` runs inside the
  # transport process that called `Gateway.ingest`, so a synchronous re-ingest
  # would re-enter that pipeline in the same process — the async hop keeps the
  # confirm reply prompt and never blocks the transport. A failure is logged, not
  # swallowed.
  defp resume_request(record, resume, token, context) do
    case ChannelRegistry.adapter(record.channel) do
      nil ->
        Logger.error(
          "grant resume: no adapter for channel #{record.channel}; cannot resume request"
        )

      adapter ->
        opts =
          [
            channel: adapter,
            agent: Map.fetch!(context, :agent),
            agent_server: Map.fetch!(context, :agent_server),
            # The re-run carries its parked turn's chain position.
            keep_chain_metadata: true
          ]
          |> maybe_put(:ingress_context, Map.get(record, :ingress_context))

        spawn_resume(synthesize_resume_message(record, resume, token), opts)
    end
  end

  defp spawn_resume(message, opts) do
    Task.Supervisor.start_child(FermixCore.TaskSupervisor, fn ->
      case Gateway.ingest([message], opts) do
        :ok -> :ok
        {:error, reason} -> Logger.error("grant resume ingest failed: #{inspect(reason)}")
      end
    end)

    :ok
  end

  # The command's helper call can take seconds, and `confirm` runs in the
  # transport process that called `Gateway.ingest`, so it runs on the task
  # supervisor (the `spawn_resume/2` hop) and replies exactly once. On the Mac
  # app and the phone the `/confirm` is a client request, deferred here (in the
  # ingest process, as the seam requires) and settled only after that reply, or
  # the reply would land on a request already closed and be dropped.
  defp spawn_access_confirm(intent_id, reply_fn, context) do
    finish = defer_command(context)

    {:ok, _pid} =
      Task.Supervisor.start_child(FermixCore.TaskSupervisor, fn ->
        run_access_confirm(intent_id, reply_fn, finish)
      end)

    :ok
  end

  # A crashed run may or may not have reached the device, so the owner is told
  # that before the crash goes on to the task supervisor's log.
  defp run_access_confirm(intent_id, reply_fn, finish) do
    case confirm_access(intent_id) do
      {:crashed, kind, reason, stacktrace} ->
        reply(reply_fn, @access_outcome_unknown)
        settle_command(finish, {:error, :crashed})
        :erlang.raise(kind, reason, stacktrace)

      result ->
        reply(reply_fn, access_outcome_text(result))
        settle_command(finish, result)
    end
  end

  defp confirm_access(intent_id) do
    AccessGate.confirm(intent_id)
  catch
    kind, reason -> {:crashed, kind, reason, __STACKTRACE__}
  end

  defp access_outcome_text({:ok, outcome}), do: "Confirmed. #{outcome}"
  defp access_outcome_text({:error, reason}), do: "Confirmed, but #{reason}"

  # Always allow for a call waiting in its own process that offers it (the
  # question about a job that signs in). Before anything is taken, the token
  # is checked as a confirm checks it and the call is asked whether it offers
  # Always allow, so a token whose call offers none, and that call, are left
  # for a yes or a no.
  defp always(token, message, reply_fn, context) do
    case offered_always(token, message) do
      {:ok, intent_id} -> answer_always(token, intent_id, reply_fn, context)
      :none -> reply(reply_fn, @always_cards_only)
    end
  end

  defp offered_always(token, message) do
    with {:ok, %{mutation: {:access_sensitive, intent_id}} = record} <- Confirmations.peek(token),
         {:ok, ^record} <- validate_pending(record, message),
         true <- AccessGate.offers_always?(intent_id) do
      {:ok, intent_id}
    else
      {:error, reason} ->
        Logger.info("sandbox: /always answered nothing: #{inspect(reason)}")
        :none

      _unknown_token_other_kind_or_not_offered ->
        :none
    end
  end

  # As a confirm and a deny do, the answer takes the token before it answers
  # the call, so of two answers to one card only the one that took it answers
  # the call and tells the apps the card's end. One that finds the token taken
  # (a deny or a confirm took it after the check) answers nothing and says so.
  # A call that stopped waiting after the check ends its card expired, since
  # its token is spent. A call's Always allow is fixed when it asks, so the
  # gate cannot answer `:not_offered` here.
  defp answer_always(token, intent_id, reply_fn, context) do
    with {:ok, _record} <- Confirmations.take(token),
         :ok <- AccessGate.always_in_call(intent_id) do
      told = notify_approval(context, :sandbox, token, :approved)
      reply_part(reply_fn, echo({token, told}, @always_approved))
    else
      :error ->
        reply(reply_fn, @access_not_found)

      {:error, :not_in_call} ->
        _told = notify_approval(context, :sandbox, token, :expired)
        reply(reply_fn, @access_not_found)
    end
  end

  # The confirmed call runs its HTTP request, so it runs on the task supervisor
  # (the `spawn_access_confirm/3` hop) and replies once with core's words.
  defp confirm_proposal(token, message, reply_fn, context) do
    finish = defer_command(context)
    origin = proposal_origin(message)

    {:ok, _pid} =
      Task.Supervisor.start_child(FermixCore.TaskSupervisor, fn ->
        result = Proposals.confirm(token, origin, proposal_opts(context))
        answer_card(reply_fn, message, proposal_text(result))
        settle_command(finish, result)
      end)

    :ok
  end

  defp deny_proposal(token, message, reply_fn, context) do
    result = Proposals.deny(token, proposal_origin(message), proposal_opts(context))
    answer_card(reply_fn, message, proposal_text(result))
  end

  # Only a follow-up's card takes it, whose answer is one Repo call that leaves
  # the run to the scheduler, so it is answered here, as a deny is.
  defp always_allow_proposal(token, message, reply_fn, context) do
    result = Proposals.always_allow(token, proposal_origin(message), proposal_opts(context))
    answer_card(reply_fn, message, proposal_text(result))
  end

  # A tap on a watcher's card is answered on the card: it becomes the answer's
  # line, and its buttons go (M60_WATCHER_CODING_RUNS.md §6.2). A typed answer
  # is a reply.
  defp answer_card(reply_fn, message, text) do
    case Map.get(message.metadata || %{}, :approval_message_id) do
      nil -> reply(reply_fn, text)
      message_id -> reply_fn.({:approval_answer, message_id, text})
    end

    :ok
  end

  # A bare `/confirm` or `/deny` answers the one thing waiting in this chat: a
  # card held in core (a watcher's, or a heal's proposal), or a parked command
  # or sandbox change held here. A bare `/always` answers the one thing waiting
  # that takes it: a follow-up's card, or a question waiting in its call that
  # offers it. With more than one it answers none, and lists each with the
  # command that answers it (M60_WATCHER_CODING_RUNS.md §6.2).
  defp answer_bare(command, message, reply_fn, context) do
    case Proposals.waiting_in_chat(proposal_origin(message), proposal_opts(context)) do
      {:ok, cards} ->
        {cards, held} = answerable_by(command, cards, waiting_here(message))
        answer_one(command, cards, held, message, reply_fn, context)

      {:error, sentence} ->
        reply(reply_fn, sentence)
    end
  end

  defp answerable_by("always", cards, held),
    do: {Enum.filter(cards, &(&1.kind == :follow_up)), Enum.filter(held, &offers_always?/1)}

  defp answerable_by(_command, cards, held), do: {cards, held}

  defp offers_always?({_token, %{mutation: {:access_sensitive, intent_id}}}),
    do: AccessGate.offers_always?(intent_id)

  defp offers_always?(_held), do: false

  defp answer_one("confirm", [card], [], message, reply_fn, context),
    do: confirm_proposal(card.id, message, reply_fn, context)

  defp answer_one("deny", [card], [], message, reply_fn, context),
    do: deny_proposal(card.id, message, reply_fn, context)

  defp answer_one("always", [card], [], message, reply_fn, context),
    do: always_allow_proposal(card.id, message, reply_fn, context)

  defp answer_one("always", [], [], _message, reply_fn, _context),
    do: reply(reply_fn, @always_cards_only)

  defp answer_one(command, [], [{token, _record}], message, reply_fn, context),
    do: dispatch(command, [token], message, reply_fn, context)

  defp answer_one(_command, [], [], _message, reply_fn, _context),
    do: reply(reply_fn, "Nothing is waiting for your answer here.")

  defp answer_one(command, cards, held, _message, reply_fn, _context) do
    lines =
      Enum.map(cards, &"- #{&1.title} /#{command} #{&1.id}") ++
        Enum.map(held, fn {token, record} -> "- #{held_title(record)} /#{command} #{token}" end)

    reply(
      reply_fn,
      Enum.join(["Several things are waiting for your answer here:" | lines], "\n") <>
        "\nSend the one you mean."
    )
  end

  # This store's live records from this chat and this person.
  defp waiting_here(message) do
    now = now_ms()

    Confirmations.list()
    |> Enum.filter(fn {_token, record} ->
      waits?(record, now) and same_origin?(record, message)
    end)
    |> Enum.sort_by(fn {_token, record} -> record.expires_at end)
  end

  defp held_title(%{mutation: {:access_sensitive, _intent_id}}),
    do: "A command waiting to be sent"

  defp held_title(%{mutation: {:acknowledge_vendor_config, _run_id}}),
    do: "A coding harness's config change"

  defp held_title(%{mutation: {:run_request, _request}}), do: "What a coding run asks"
  defp held_title(%{mutation: {:add_allowed_root, path}}), do: "Access to #{path}"
  defp held_title(_record), do: "A sandbox change"

  # Who answered, and where: core accepts the answer only from the chat the
  # card was sent to (platform, chat and user), so a group chat or another
  # platform is refused there. An answer typed in the Fermix app, on the Mac
  # chat or a paired phone, is the app's one origin (M106 §8), by core's one
  # rule for it (`OwnerInbox.answered_in_app/2`).
  defp proposal_origin(message) do
    case OwnerInbox.answered_in_app(message.channel, message.chat_id) do
      {:ok, app} ->
        app

      :error ->
        %{
          platform: message.channel,
          chat_id: message.chat_id,
          user_id: stable_user_id(message.metadata || %{})
        }
    end
  end

  # Core's seams for a test that runs the command against its own repo; the
  # gateway passes none.
  defp proposal_opts(context), do: Map.get(context, :cue_proposal_opts, [])

  defp proposal_text({:ok, text}), do: text
  defp proposal_text({:error, text}), do: text

  defp defer_command(context) do
    case Map.get(context, :defer_command_fn) do
      defer when is_function(defer, 0) -> defer.()
      nil -> nil
    end
  end

  defp settle_command(nil, _result), do: :ok
  defp settle_command(finish, :ok), do: finish.(:completed)
  defp settle_command(finish, {:ok, _outcome}), do: finish.(:completed)
  defp settle_command(finish, {:error, reason}), do: finish.({:failed, reason})

  # The re-run is the request that parked: it carries what that turn had read
  # (`resumed_sources`, which the turn seeds) and, in the metadata the turn and
  # the store read them from, a forwarded message's mark and, on a coding run's
  # follow-up, its chain depth and finished run, and the owner request's
  # identity (`request_id`), so the re-run finds what the request started. A
  # phone call's result turn has no tools (M94 D23), so it parks nothing and
  # no re-run carries a call.
  defp synthesize_resume_message(record, resume, token) do
    provenance = Map.fetch!(resume, :provenance)

    Message.new!(%{
      id: "grant-resume-#{System.unique_integer([:positive])}",
      content: resume.content,
      sender: resume.sender,
      channel: record.channel,
      chat_id: record.chat_id,
      reply_target: resume.reply_target,
      thread_ts: record.thread_ts,
      metadata:
        provenance
        |> Map.take([
          :harness_continuation_depth,
          :harness_run_id,
          :request_id
        ])
        |> Map.merge(Map.take(resume, [:forwarded]))
        |> Map.merge(%{user_id: record.user_id, resumed_from_grant: token}),
      resumed_sources: Map.get(provenance, :outside_sources)
    })
  end

  defp maybe_put(values, _key, nil), do: values
  defp maybe_put(values, key, value) when is_map(values), do: Map.put(values, key, value)
  defp maybe_put(values, key, value) when is_list(values), do: Keyword.put(values, key, value)

  defp persist(config, reply_fn) do
    case ConfigMutation.persist(config) do
      :ok -> reply(reply_fn, "Sandbox updated.")
      {:error, reason} -> reply(reply_fn, "Sandbox change rejected: #{format_error(reason)}")
    end
  end

  defp status_text do
    config = Config.current()

    "mode: #{config.mode}\nworkspace: #{config.workspace_root}\nallowed roots: #{length(config.allowed_roots)}\nenv passthrough: #{length(config.env.allow)}"
  end

  defp explain_text do
    config = Config.current()

    "mode: #{config.mode}\neffective roots:\n#{format_roots(Mode.root_provenance(config))}\nenv names: #{Enum.join(config.env.allow, ", ")}"
  end

  defp format_roots([]), do: "(none)"

  defp format_roots(roots),
    do: Enum.map_join(roots, "\n", fn {root, provenance} -> "- #{root} (#{provenance})" end)

  defp store_pending(mutation, message) do
    token = token()
    :ok = Confirmations.store(token, pending_record(mutation, message))
    token
  end

  # Peek → validate → take: a wrong-origin or expired /confirm must NOT consume
  # the owner's single-use token (token-burn hardening). The final `take` stays
  # the single-use authority — if a concurrent valid confirm consumed the token
  # between our peek and take, `take` returns `:error` and we report it as
  # already-used, never as success. This preserves exactly-once.
  defp take_pending(token, message) do
    with {:ok, record} <- Confirmations.peek(token),
         {:ok, ^record} <- validate_pending(record, message),
         {:ok, taken} <- take(token, record) do
      {:ok, taken}
    else
      :error -> {:error, :unknown_token}
      {:error, reason} -> {:error, reason}
    end
  end

  # What a coding run asked may be answered in Code as well, so its token says
  # later that it was.
  defp take(token, %{mutation: {:run_request, _request}}),
    do: Confirmations.finish(token, :settled)

  defp take(token, _record), do: Confirmations.take(token)

  defp validate_pending(record, message) do
    here? = same_origin?(record, message)

    cond do
      here? and is_map_key(record, :ended) -> {:error, {:ended, record.ended}}
      record.expires_at < now_ms() -> {:error, :expired}
      here? -> {:ok, record}
      true -> {:error, :origin_mismatch}
    end
  end

  defp pending_record(mutation, message) do
    %{
      mutation: mutation,
      channel: message.channel,
      chat_id: message.chat_id,
      thread_ts: message.thread_ts,
      user_id: stable_user_id(message.metadata || %{}),
      expires_at: now_ms() + @ttl_ms
    }
  end

  # A record a turn raised is answered from that turn's own chat and person.
  # One bound to the Fermix app's inbox (an access confirmation that had no
  # chat of its own, `Gateway.OwnerInboxApproval`) is answered from the app's
  # one origin, which a message typed on the Mac chat or on a paired phone
  # carries (`OwnerInbox.answered_in_app/2`); a turn's record never holds it.
  # What a coding run asked is bound to the chat as the run's row has it, and a
  # row has every thread as text.
  defp same_origin?(record, message) do
    origin = {record.channel, record.chat_id, thread(record.thread_ts), record.user_id}
    origin in answer_origins(message)
  end

  defp answer_origins(message) do
    own =
      {message.channel, message.chat_id, thread(message.thread_ts),
       stable_user_id(message.metadata || %{})}

    case OwnerInbox.answered_in_app(message.channel, message.chat_id) do
      {:ok, app} -> [own, {app.platform, app.chat_id, nil, app.user_id}]
      :error -> [own]
    end
  end

  defp thread(nil), do: nil
  defp thread(thread_ts), do: Scope.normalize_thread_scope(thread_ts)

  defp token do
    5 |> :crypto.strong_rand_bytes() |> Base.encode32(padding: false) |> binary_part(0, 8)
  end

  defp command_name(message), do: Map.get(message.metadata || %{}, :command_name, "sandbox")
  defp args(message), do: String.split(message.content, ~r/\s+/, trim: true)
  defp stable_user_id(metadata), do: Map.get(metadata, :user_id) || Map.get(metadata, "user_id")
  defp now_ms, do: System.monotonic_time(:millisecond)

  defp format_error({:unsafe_root, path}) do
    "unsafe_root: #{path} cannot be granted. Run: /sandbox explain"
  end

  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)

  defp reply(reply_fn, text) do
    reply_fn.({:text, text})
    :ok
  end

  defp reply_part(reply_fn, part) do
    reply_fn.(part)
    :ok
  end

  # An answer that only repeats how the card of `token` ended, named by the
  # id its card and its `approval_resolved` carry, so an app that shows the
  # card ended may hide it (`FermixCore.Reply.approval_echo/0`). The apps were
  # told that end first (`notify_approval/4`); an end they could not be told
  # (the telling failed or timed out, so the end reaches them late or never)
  # leaves the line naming no card.
  defp echo({token, :ok}, text), do: {:approval_echo, Output.approval_id(:sandbox, token), text}
  defp echo({_token, :untold}, text), do: {:text, text}

  defp reply_approval(reply_fn, spec) do
    reply_fn.({:approval_prompt, spec})
    :ok
  end
end
