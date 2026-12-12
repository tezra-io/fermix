defmodule FermixChannels.Gateway.Commands.Skills do
  @moduledoc """
  The `/skills` command family (MILESTONE_26_SKILL_CURATION §6.7): review,
  approve, deny, proposals, unpark, restore.

  Thin by design: parse + authorize + delegate — every state change lives in
  `FermixCore.SkillCuration`. All subcommands are strict `operator_only`
  (mutating personalization surface; the guest allowlist never applies).
  Button taps synthesize these exact typed commands, so this module is the
  single code path for proposal actions.
  """

  @behaviour FermixChannels.Gateway.Command

  require Logger

  alias FermixChannels.Companion.Approvals
  alias FermixChannels.Gateway.ChannelRegistry
  alias FermixChannels.Gateway.Commands.Authorization
  alias FermixCore.Config, as: CoreConfig
  alias FermixCore.Delivery.OwnerInbox
  alias FermixCore.Memory.Config, as: MemoryConfig
  alias FermixCore.SkillCuration
  alias FermixCore.SkillCuration.Config, as: SkillCurationConfig
  alias FermixCore.SkillCuration.Proposals

  @ack_gate_timeout_ms 5_000
  @in_use_jobs_shown 3

  @impl true
  def name, do: "skills"

  @impl true
  def aliases, do: []

  @impl true
  def description,
    do: "Review, approve, or deny skill-curation proposals; unpark or restore skills."

  # In the approval family: the agent must not approve its own skill proposal
  # from a process it started (`Authorization.in_person/1`).
  @impl true
  def authorize(message, metadata, context) do
    with :ok <- Authorization.in_person(metadata),
         do: Authorization.operator_only(message, metadata, context)
  end

  @impl true
  def execute(message, reply_fn, context) do
    dispatch(args(message), message, reply_fn, context)
  end

  defp dispatch(["review" | _rest], message, reply_fn, context),
    do:
      gated(reply_fn, fn ->
        private(message, reply_fn, fn -> run_review(message, reply_fn, context) end)
      end)

  defp dispatch(["approve", token], message, reply_fn, context) do
    result = gated(reply_fn, fn -> approve(token, message, reply_fn, context) end)
    :ok = end_app_card(token, message, context)
    result
  end

  defp dispatch(["deny", token], message, reply_fn, context) do
    result = deny(token, message, reply_fn, context)
    :ok = end_app_card(token, message, context)
    result
  end

  defp dispatch(["proposals"], message, reply_fn, context),
    do: private(message, reply_fn, fn -> list_proposals(message, reply_fn, context) end)

  defp dispatch(["list"], message, reply_fn, context),
    do: private(message, reply_fn, fn -> list_managed(reply_fn, context) end)

  defp dispatch(["archive", skill_name], _message, reply_fn, context),
    do: archive(skill_name, reply_fn, context)

  defp dispatch(["unpark", token_or_prefix], _message, reply_fn, context),
    do: unpark(token_or_prefix, reply_fn, context)

  defp dispatch(["restore"], _message, reply_fn, context),
    do: restore(nil, reply_fn, context)

  defp dispatch(["restore", skill_name], _message, reply_fn, context),
    do: restore(skill_name, reply_fn, context)

  defp dispatch(_args, _message, reply_fn, _context), do: reply(reply_fn, usage_text())

  # A proposal bound to the Fermix app waits on an approval card there
  # (`SkillCuration.AppCard`), and an app keeps an answered card waiting until
  # it is told how it ended. So an answer typed in the app, whatever came of
  # it, ends that card on the Mac and the phones as what became of the
  # proposal: approved, denied, or expired for one this answer did not settle
  # (refused, unknown, no longer waiting), which is offered again after the
  # next hello while it still waits there, and for one whose approval failed
  # (an archive refused or not made, a draft that failed already): the reply
  # says why, and the card never claims it was done. An answer typed anywhere
  # else tells the app nothing: no card of the app's is answered from there.
  defp end_app_card(token, message, context) do
    case OwnerInbox.answered_in_app(message.channel, message.chat_id) do
      {:ok, app} -> Approvals.skill_card_ended(app.chat_id, token, card_end(token, context))
      :error -> :ok
    end
  end

  defp card_end(token, context) do
    case SkillCuration.get_proposal(token, core_opts(context)) do
      {:ok, %{status: "declined"}} ->
        :denied

      {:ok, %{status: status}} when status in ["pending", "deferred", "expired", "failed"] ->
        :expired

      {:ok, _approved_or_past_it} ->
        :approved

      {:error, :not_found} ->
        :expired

      {:error, reason} ->
        Logger.warning(
          "skills: proposal #{token} could not be read after its answer, " <>
            "so its card in the app ends as expired: #{inspect(reason)}"
        )

        :expired
    end
  end

  # Disabled semantics (§6.1): with curation off, pending proposals stop being
  # actionable except deny; with memory off nothing works at all.
  defp gated(reply_fn, fun) do
    cond do
      not curation_enabled?() -> reply(reply_fn, "Skill curation is disabled in config.")
      not memory_enabled?() -> reply(reply_fn, "Skill curation requires memory persistence.")
      true -> fun.()
    end
  end

  # Guest invisibility (§8.9): review summaries and proposal listings render
  # the owner's mined history, so they only ever render into an owner-private
  # conversation — a local channel, or the owner DM. A group chat gets a
  # redirect, never the content.
  defp private(message, reply_fn, fun) do
    if owner_private_conversation?(message) do
      fun.()
    else
      reply(reply_fn, "This lists your private history — run it in a direct chat or the CLI.")
    end
  end

  defp owner_private_conversation?(message) do
    ChannelRegistry.local?(message.channel) or
      owner_dm?(ChannelRegistry.channel_key(message.channel), message.chat_id)
  end

  defp owner_dm?(nil, _chat_id), do: false

  defp owner_dm?(channel_key, chat_id) do
    CoreConfig.channel_explicit_owner_user_id(channel_key) == chat_id
  end

  # The cycle makes a bounded provider call over a month of history, and
  # commands dispatch inside the transport ingest path — so the review acks
  # immediately and runs as a supervised Task, delivering its outcome to the
  # same chat when it lands (the approve->drafting notify pattern).
  # run_cycle/1 converts pipeline crashes to typed errors itself, so the task
  # body always produces exactly one outcome message.
  defp run_review(message, reply_fn, context) do
    opts =
      core_opts(context) ++
        [
          trigger: :manual,
          parent_session: "command:skills:#{message.channel}:#{message.chat_id}"
        ]

    task_supervisor = Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor)
    finish_command = defer_command(context)
    reply(reply_fn, "Reviewing your recent history for repeated tasks — results will land here.")

    {:ok, _pid} =
      Task.Supervisor.start_child(task_supervisor, fn ->
        result = SkillCuration.run_cycle(opts)
        reply_fn.({:text, review_outcome_text(result)})
        settle_command(finish_command, result)
      end)

    :ok
  end

  defp defer_command(context) do
    case Map.get(context, :defer_command_fn) do
      defer when is_function(defer, 0) -> defer.()
      nil -> nil
    end
  end

  defp settle_command(nil, _result), do: :ok
  defp settle_command(finish, {:ok, _counts}), do: finish.(:completed)
  defp settle_command(finish, {:error, reason}), do: finish.({:failed, reason})

  defp settle_completed(nil), do: :ok
  defp settle_completed(finish), do: finish.(:completed)

  defp review_outcome_text({:ok, counts}), do: review_text(counts)

  defp review_outcome_text({:error, :concurrent_run}),
    do: "A curation cycle is already running."

  defp review_outcome_text({:error, {kind, _detail}}), do: "Curation cycle failed (#{kind})."
  defp review_outcome_text({:error, reason}), do: "Curation cycle failed: #{inspect(reason)}."

  defp approve(token, message, reply_fn, context) do
    with {:ok, row} <- SkillCuration.get_proposal(token, core_opts(context)),
         :ok <- validate_origin(row, message) do
      run_approval(row, token, message, reply_fn, context)
    else
      {:error, :not_found} -> reply(reply_fn, "Unknown proposal token.")
      {:error, :origin_mismatch} -> reply(reply_fn, origin_mismatch_text())
      {:error, reason} -> reply(reply_fn, "Approve failed: #{inspect(reason)}.")
    end
  end

  # A drafting outcome lands after this command returned, so the command stays
  # open until it is delivered (the approve->drafting notify pattern, deferred
  # as `review` is), and it is delivered after the "drafting" ack even when
  # the drafting task finishes first. Any other answer settles it at once.
  defp run_approval(row, token, message, reply_fn, context) do
    finish_command = defer_command(context)
    gate = ack_gate()

    opts =
      core_opts(context) ++
        [
          notify: gated_notifier(gate, outcome_notifier(reply_fn, finish_command)),
          parent_session: "command:skills:#{message.channel}:#{message.chat_id}"
        ]

    case SkillCuration.approve_proposal(token, opts) do
      {:ok, :drafting} ->
        reply(reply_fn, "Approved — drafting #{row.skill_name} now, outcome follows.")
        release_after_ack(gate)

      {:ok, {:archived, _path}} ->
        reply(
          reply_fn,
          "Archived #{row.skill_name}. Reversible: `/skills restore #{row.skill_name}`."
        )

        settle_completed(finish_command)

      {:error, {:invalid_status, status}} ->
        reply(reply_fn, "This proposal is no longer pending (status: #{status}).")
        settle_completed(finish_command)

      {:error, {:skill_in_use, jobs}} ->
        reply(reply_fn, in_use_text(row.skill_name, jobs))
        settle_completed(finish_command)

      {:error, reason} ->
        reply(reply_fn, "Approve failed: #{format_reason(reason)}")
        settle_completed(finish_command)
    end

    :ok
  end

  # The jobs by name, three at most and the rest counted, and the command
  # that archives the skill whatever is bound to it.
  defp in_use_text(skill_name, jobs) do
    "Not archived: #{skill_name} is the skill of the scheduled #{job_names(jobs)}. " <>
      "`/skills archive #{skill_name}` archives it anyway."
  end

  defp job_names([job]), do: "job #{quoted(job)}"

  defp job_names(jobs) do
    {shown, rest} = Enum.split(jobs, @in_use_jobs_shown)
    "jobs " <> listed(Enum.map(shown, &quoted/1), length(rest))
  end

  defp listed(names, 0) do
    {head, [last]} = Enum.split(names, -1)
    Enum.join(head, ", ") <> " and " <> last
  end

  defp listed(names, more), do: Enum.join(names, ", ") <> " and #{more} more"

  defp quoted(name), do: ~s("#{name}")

  # One cell the command and the drafting task race to set: whichever sets it
  # first is ahead of the other, so the outcome is delivered after the ack.
  defp ack_gate, do: %{owner: self(), ref: make_ref(), latch: :atomics.new(1, [])}

  # In the drafting task: a written ack lets the outcome go now; otherwise it
  # is handed to the command, which delivers it once its ack is out.
  defp gated_notifier(gate, deliver) do
    fn result ->
      if :atomics.compare_exchange(gate.latch, 1, 0, 1) == :ok,
        do: send(gate.owner, {gate.ref, fn -> deliver.(result) end}),
        else: deliver.(result)
    end
  end

  # In the command, its ack written: an outcome that came first is delivered
  # now. It was sent right after the task set the cell, so the wait is
  # bounded, and an outcome that never comes is reported, not waited on.
  defp release_after_ack(%{ref: ref} = gate) do
    if :atomics.compare_exchange(gate.latch, 1, 0, 1) == :ok do
      :ok
    else
      receive do
        {^ref, deliver} -> deliver.()
      after
        @ack_gate_timeout_ms ->
          Logger.error("skills approval: the drafting outcome was never handed over")
      end
    end
  end

  defp deny(token, message, reply_fn, context) do
    with {:ok, row} <- SkillCuration.get_proposal(token, core_opts(context)),
         :ok <- validate_origin(row, message),
         {:ok, _row} <- SkillCuration.decline_proposal(token, core_opts(context)) do
      reply(
        reply_fn,
        "Noted — I won't suggest that again. (`/skills unpark #{token}` undoes this.)"
      )
    else
      {:error, :not_found} -> reply(reply_fn, "Unknown proposal token.")
      {:error, :origin_mismatch} -> reply(reply_fn, origin_mismatch_text())
      {:error, {:invalid_status, status}} -> reply(reply_fn, "Already #{status}.")
      {:error, reason} -> reply(reply_fn, "Deny failed: #{inspect(reason)}.")
    end
  end

  defp list_proposals(message, reply_fn, context) do
    case SkillCuration.proposals_overview(core_opts(context)) do
      {:ok, overview} ->
        restamp_listed(overview.actionable, message, context)
        reply(reply_fn, proposals_text(overview))

      {:error, reason} ->
        reply(reply_fn, "Could not list proposals: #{inspect(reason)}.")
    end
  end

  # §6.7: a proposal listed via /skills proposals is actionable from any
  # operator conversation — listing re-stamps the origin to the (owner-private,
  # already gated) listing conversation so the same-origin check passes here.
  defp restamp_listed(rows, message, context) do
    now = DateTime.utc_now()

    rows
    |> Enum.filter(&(&1.status == "pending"))
    |> Enum.each(fn row ->
      case Proposals.stamp_origin(
             row.token,
             message.channel,
             message.chat_id,
             now,
             Keyword.take(core_opts(context), [:repo])
           ) do
        {:ok, _row} -> :ok
        {:error, reason} -> Logger.warning("proposal re-stamp failed: #{inspect(reason)}")
      end
    end)
  end

  defp list_managed(reply_fn, context) do
    case SkillCuration.list_skills(core_opts(context)) do
      {:ok, groups} -> reply(reply_fn, inventory_text(groups))
      {:error, reason} -> reply(reply_fn, "Could not list skills: #{inspect(reason)}.")
    end
  end

  # Tight, mobile-first lines: one usage fragment per skill, no prose.
  defp inventory_text(%{managed: [], local: [], plugin: []}), do: "No skills installed."

  defp inventory_text(groups) do
    [
      section("Curation-managed", groups.managed, &managed_line/1),
      section("Skills", groups.local, &skill_line/1),
      section("Plugin", groups.plugin, &skill_line/1)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp managed_line(entry) do
    "- #{entry.skill_name} (#{entry.status}) · #{usage_fragment(entry)}"
  end

  defp skill_line(entry) do
    "- #{entry.skill_name} · #{usage_fragment(entry)}"
  end

  defp usage_fragment(%{runs: runs, last_used_at: at}) when runs > 0 do
    "runs #{runs} · last #{date(at)}"
  end

  defp usage_fragment(%{views: views, last_used_at: at}) when views > 0 do
    "viewed #{views} · last #{date(at)}"
  end

  defp usage_fragment(_entry), do: "unused"

  defp archive(skill_name, reply_fn, context) do
    case SkillCuration.archive_skill(skill_name, core_opts(context)) do
      {:ok, _path} ->
        reply(
          reply_fn,
          "Archived #{skill_name}. Reversible: `/skills restore #{skill_name}`."
        )

      {:error, :not_curation_managed} ->
        reply(
          reply_fn,
          "#{skill_name} is not curation-managed — only skills curation created " <>
            "can be archived here."
        )

      {:error, :already_archived} ->
        reply(reply_fn, "#{skill_name} is already archived.")

      {:error, {:not_found, _name}} ->
        reply(reply_fn, "The skill directory for #{skill_name} is missing on disk.")

      {:error, reason} ->
        reply(reply_fn, "Archive failed: #{format_reason(reason)}")
    end
  end

  defp unpark(token_or_prefix, reply_fn, context) do
    case SkillCuration.unpark(token_or_prefix, core_opts(context)) do
      {:ok, cleared} ->
        reply(reply_fn, "Cleared #{cleared} answer(s) — the next cycle may re-propose once.")

      {:error, :not_found} ->
        reply(reply_fn, "Nothing declined or parked matches that token or signature.")

      {:error, {:ambiguous, signatures}} ->
        reply(reply_fn, "Ambiguous — matches: #{Enum.join(signatures, " · ")}")

      {:error, reason} ->
        reply(reply_fn, "Unpark failed: #{inspect(reason)}.")
    end
  end

  defp restore(skill_name, reply_fn, context) do
    case SkillCuration.restore(skill_name, core_opts(context)) do
      {:ok, {:restorables, []}} ->
        reply(reply_fn, "Nothing to restore.")

      {:ok, {:restorables, restorables}} ->
        reply(reply_fn, restorables_text(restorables))

      {:ok, :unarchived} ->
        reply(reply_fn, "Restored #{skill_name} from the archive.")

      {:ok, :snapshot_restored} ->
        reply(reply_fn, "Restored #{skill_name} to its previous body (swap is reversible).")

      {:error, :not_curation_managed} ->
        reply(reply_fn, "#{skill_name} is not a curation-managed skill.")

      {:error, {:live_skill_exists, path}} ->
        reply(reply_fn, "Refusing: a live skill already exists at #{path}.")

      {:error, :no_snapshots} ->
        reply(reply_fn, "#{skill_name} has no snapshots to restore.")

      {:error, reason} ->
        reply(reply_fn, "Restore failed: #{format_reason(reason)}")
    end
  end

  # Origin validation (§6.7): a button-delivered proposal is origin-stamped
  # and must be actioned from the same channel + chat; a proposal listed via
  # `/skills proposals` (no stamp yet) is actionable from any operator
  # conversation. The Fermix app is one place (M106 §8): its Mac chat and a
  # paired phone share one conversation, so a stamp on either is answered
  # from either, by core's one rule for an answer typed in the app.
  defp validate_origin(%{origin_channel: nil}, _message), do: :ok

  defp validate_origin(row, message) do
    if place(row.origin_channel, row.origin_chat_id) == place(message.channel, message.chat_id) do
      :ok
    else
      {:error, :origin_mismatch}
    end
  end

  defp place(channel, chat_id) do
    case OwnerInbox.answered_in_app(channel, chat_id) do
      {:ok, app} -> {app.platform, app.chat_id}
      :error -> {channel, chat_id}
    end
  end

  defp outcome_notifier(reply_fn, finish_command) do
    fn result ->
      reply_fn.({:text, drafting_outcome_text(result)})
      settle_command(finish_command, result)
    end
  end

  defp drafting_outcome_text({:ok, outcome}), do: outcome_text(outcome)

  defp drafting_outcome_text({:error, reason}),
    do: "Skill drafting failed: #{format_reason(reason)}"

  defp outcome_text(outcome) do
    warning =
      case outcome.suspect_matches do
        nil -> ""
        matches -> "\n⚠️ Injection scan flagged: #{Enum.join(matches, ", ")} (review the body)."
      end

    "Skill #{outcome.skill_name} is live at #{outcome.path} — #{outcome.description}\n" <>
      "Edit it freely; `/skills restore #{outcome.skill_name}` undoes an update or an archive." <>
      warning
  end

  defp review_text(counts) do
    created =
      counts.proposals_new + counts.proposals_update + counts.proposals_archive +
        counts.delivered_deferred

    cond do
      created == 0 ->
        "Nothing new — no repeated uncovered tasks found this window."

      counts.delivery_status == :delivered ->
        "#{counts.cycle_summary}\nDelivered #{created} proposal(s) " <>
          "(#{counts.proposals_new} new, #{counts.proposals_update} update, " <>
          "#{counts.proposals_archive} archive, #{counts.delivered_deferred} carried over)."

      true ->
        "#{counts.cycle_summary}\nCreated #{created} proposal(s), but delivery " <>
          "reported #{counts.delivery_status} — see /skills proposals."
    end
  end

  defp proposals_text(%{actionable: [], declined: [], parked: []}) do
    "No proposals — pending, declined, or parked."
  end

  defp proposals_text(overview) do
    [
      section("Actionable", overview.actionable, &actionable_line/1),
      section("Declined", overview.declined, &declined_line/1),
      section("Parked (ignored twice)", overview.parked, &parked_line/1)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp section(_title, [], _render), do: nil

  defp section(title, items, render) do
    "#{title}:\n" <> Enum.map_join(items, "\n", render)
  end

  defp actionable_line(row) do
    "- [#{row.token}] #{row.kind}: #{row.skill_name} — #{row.task_signature} (#{row.status})"
  end

  defp declined_line(row) do
    "- #{row.task_signature} (declined #{date(row.actioned_at)}; " <>
      "`/skills unpark #{row.token}` to allow again)"
  end

  defp parked_line(entry) do
    "- #{entry.task_signature} (expired #{entry.expired_count}x; unpark by signature to revive)"
  end

  defp restorables_text(restorables) do
    "Restorable:\n" <>
      Enum.map_join(restorables, "\n", fn
        %{kind: :archived} = item ->
          "- #{item.skill_name} (archived #{date(item.archived_at)})"

        %{kind: :snapshot} = item ->
          "- #{item.skill_name} (has body snapshots)"
      end)
  end

  defp usage_text do
    """
    Usage:
      /skills review — run a curation cycle now
      /skills approve <token> · /skills deny <token>
      /skills proposals — list pending, declined, and parked
      /skills list — curation-managed skills with usage
      /skills archive <name> — reversibly archive a curation-made skill
      /skills unpark <token-or-signature-prefix> — allow a buried idea again
      /skills restore [<name>] — undo an archive or a body update\
    """
  end

  defp origin_mismatch_text do
    "This proposal was delivered to a different chat — action it there, " <>
      "or find it via /skills proposals."
  end

  defp date(nil), do: "unknown date"
  defp date(%DateTime{} = at), do: at |> DateTime.to_date() |> Date.to_iso8601()

  defp format_reason({kind, detail}) when is_atom(kind), do: "#{kind}: #{inspect(detail)}"
  defp format_reason(reason), do: inspect(reason)

  defp args(message) do
    message.content |> String.trim() |> String.split(" ", trim: true)
  end

  defp reply(reply_fn, text) do
    reply_fn.({:text, text})
    :ok
  end

  defp core_opts(context) do
    Keyword.take(Map.get(context, :skill_curation_opts, []), [
      :repo,
      :adapter,
      :adapter_opts,
      :route_key,
      :routes,
      :skills_root,
      :skill_registry,
      :capability_registry,
      :main_agent_server,
      :task_supervisor,
      :channel_adapter,
      :channels,
      :configured_owners,
      :jobs_config,
      :now
    ])
  end

  defp curation_enabled? do
    SkillCurationConfig.enabled?()
  end

  defp memory_enabled? do
    MemoryConfig.enabled?()
  end
end
