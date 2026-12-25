defmodule FermixCore.Tools.ScheduleJob do
  @moduledoc """
  Create a durable scheduled job without running it immediately.
  """

  @behaviour FermixCore.Capabilities.Builtin.Tool

  require Logger

  alias FermixCore.Agents.SkillRegistry
  alias FermixCore.Capabilities.AccessGate
  alias FermixCore.Capabilities.Builtin.Tool
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Jobs.DeliveryDefaults
  alias FermixCore.Jobs.Registry
  alias FermixCore.Kept.Access, as: KeptAccess
  alias FermixCore.Tools.JobRegistrySupport, as: Support

  @impl true
  def name, do: "schedule_job"

  @impl true
  def description do
    "Create a durable Fermix scheduled job for cron-style recurring work, periodic " <>
      "checks, digests, watchers, temporary jobs, or later work that must reason, call " <>
      "a provider, use tools, or inspect changing state when it runs. Use expires_at " <>
      "for jobs that should stop after a fixed time. Use this instead of shell, " <>
      "browser, computer-use, or external automation when the user asks Fermix to " <>
      "schedule work. For a deterministic personal date whose only future action is " <>
      "notifying the owner — an appointment, deadline, birthday, or plain \"remind me\" " <>
      "— use event_store instead; it needs no model run when it fires."
  end

  @impl true
  def parameters do
    %{
      type: "object",
      required: ["name", "schedule", "task"],
      properties: %{
        name: %{type: "string", description: "Human-readable job name."},
        schedule: %{
          type: "string",
          description:
            "Schedule expression: an interval like every 15 minutes, a 5-field cron like 0 8 * * * (8am daily), or an ISO 8601 datetime with a UTC offset for a one-off run (the owner's offset unless they named another zone). Cron fields support *, lists (1,15), ranges (9-17), and steps (*/15)."
        },
        task: %{
          type: "string",
          description:
            "Work instructions for the future Fermix scheduled run. Do not execute the task now unless the user separately asks for an immediate run. Keep lifecycle timing in schedule and expires_at, not in the task text. Bake any values the run will need (such as a location, zip code, or account) into this text — scheduled runs run in isolation and cannot see this conversation. Use update_job to revise these instructions later."
        },
        description: %{type: "string", description: "Short description for the source catalog."},
        timezone: %{
          type: "string",
          description:
            "IANA timezone the schedule is read in; the owner's time zone when left out."
        },
        expires_at: %{
          type: "string",
          description:
            "Optional ISO 8601 datetime with a UTC offset for temporary jobs (the owner's offset unless they named another zone). When reached, Fermix stops running the job and marks it expired."
        },
        allowed_tools: %{
          type: "array",
          items: %{type: "string"},
          description:
            "Optional narrowing list of tool names the future run may call. Left out, the run has every tool but those that read what is the owner's own: their lists, their trips, their coding projects and sessions. A task about any of these needs checklist_read, trip_read or coding_brief named here, with every other tool it uses. Names must be a subset of the tools available to the caller now; unknown names are rejected. Capability policy is derived from the caller — the model cannot widen the future run's policy class."
        },
        skill_name: %{
          type: "string",
          description:
            "Optional name of an existing skill to bind the run to. The scheduled run then executes inside that skill's confinement — its allowed_tools and capability policy are intersected with the job's, never widened. Unknown skill names are rejected."
        },
        provider: %{
          type: "string",
          description:
            "Optional provider to pin this job's runs to (anthropic, openai, xai, openrouter, ollama, ...; must be a known, configured provider). Must be set together with model. Omit both to use the default cron route."
        },
        model: %{
          type: "string",
          description:
            "Optional provider-specific model id to pin this job's runs to (paired with provider). Free-form — providers like ollama/openrouter accept arbitrary models. Omit both provider and model to use the default cron route."
        },
        timeout_seconds: %{
          type: "integer",
          minimum: 1,
          description: "Optional wall-clock timeout for each run."
        },
        inactivity_timeout_seconds: %{
          type: "integer",
          minimum: 1,
          description: "Optional timeout when the provider/tool loop stops making progress."
        },
        delivery_mode: %{
          type: "string",
          enum: ["none", "origin", "channel", "local"],
          description:
            ~s(Optional delivery_mode. Use "origin" when a channel request should report back to the same chat, "channel" only with an explicit delivery_target or configured default, and "none" for silent jobs.)
        },
        delivery_target: %{type: "object"}
      }
    }
  end

  @impl true
  def when_to_use do
    "Create a Fermix scheduled job for recurring checks, digests, watchers, or later " <>
      "work that must reason or act when it runs. Deterministic personal dates that " <>
      "only need to notify the owner belong in event_store."
  end

  @impl true
  def examples do
    [
      %{
        args: %{
          "name" => "daily_digest",
          "schedule" => "0 8 * * *",
          "task" => "Send a digest."
        },
        note: "schedule recurring Fermix work"
      }
    ]
  end

  @impl true
  def failure_modes do
    [
      %{tag: "missing_parameters", description: "name, schedule, or task is absent"},
      %{tag: "invalid_schedule", description: "schedule expression cannot be parsed"},
      %{tag: "invalid_delivery", description: "delivery_mode or delivery_target is invalid"},
      %{
        tag: "invalid_route_pin",
        description: "provider is unknown, or provider/model are not paired"
      },
      %{
        tag: "outside_run_tools",
        description: "allowed_tools names a tool the calling run does not have itself"
      },
      %{
        tag: "skill_drops_job_tools",
        description:
          "skill_name names a skill whose trust or classes leave a tool allowed_tools names off the job's runs"
      }
    ]
  end

  @impl true
  def requires_setup, do: nil

  @impl true
  def category, do: :scheduling

  @impl true
  def execute(args, context) when is_map(args) and is_map(context) do
    Support.run(name(), context, fn -> do_execute(args, context) end)
  end

  defp do_execute(args, context) do
    with {:ok, name} <- Support.required_string(args, "name"),
         {:ok, schedule} <- Support.required_string(args, "schedule"),
         {:ok, task} <- Support.required_string(args, "task"),
         {:ok, timeout_seconds} <- Support.optional_positive_integer(args, "timeout_seconds"),
         {:ok, inactivity_timeout_seconds} <-
           Support.optional_positive_integer(args, "inactivity_timeout_seconds"),
         {:ok, expires_at} <- Support.optional_datetime(args, "expires_at"),
         {:ok, {delivery_mode, delivery_target}} <- DeliveryDefaults.resolve(args, context),
         {:ok, tools} <- job_tools(args, context),
         {:ok, {provider, model}} <- Support.validate_route_pin(args) do
      attrs = %{
        name: name,
        schedule: schedule,
        task_prompt: task,
        skill_name: tools.skill && Map.get(tools.skill, :name),
        provider: provider,
        model: model,
        description: Support.optional_string(args, "description"),
        timezone: Support.optional_string(args, "timezone"),
        allowed_tools: tools.allowed,
        capability_policy: [],
        timeout_seconds: timeout_seconds,
        inactivity_timeout_seconds: inactivity_timeout_seconds,
        expires_at: expires_at,
        delivery_mode: delivery_mode,
        delivery_target: delivery_target,
        created_by_agent_id: Map.get(context, :memory_agent_id, "main"),
        created_by_session_id: origin_session_id(context),
        created_by_channel: Map.get(context, :source_channel),
        created_by_trust: tools.trust
      }

      create(attrs, tools, context)
    else
      {:error, reason} when is_binary(reason) -> {:ok, Tool.error(reason)}
      {:error, reason} -> Support.error(reason)
    end
  end

  # The job's tools, its skill, its trust and the question the owner is owed.
  # Every list the job may hold meets the checks below, whether the call named
  # it, the calling run gave its own (`Support.within_run_tools/2`) or the
  # skill's was taken (`chosen_tools/4`); a taken list was checked when it was
  # chosen, and is judged here again as every other list is.
  defp job_tools(args, context) do
    with {:ok, requested} <- caller_scoped_allowed_tools(args, context),
         {:ok, run_scoped} <- Support.within_run_tools(requested, context),
         {:ok, skill} <- validate_skill_name(args, context),
         {:ok, trust} <- creator_trust(context),
         {allowed, from} = chosen_tools(run_scoped, skill, trust, context),
         {:ok, question} <- AccessGate.job_tools_verdict(allowed, context),
         :ok <- KeptAccess.check_job_tools(allowed, context),
         :ok <- Support.check_skill_tools(skill_job(allowed, trust), skill, context) do
      {:ok,
       %{
         requested: requested,
         allowed: allowed,
         from: from,
         question: question,
         skill: skill,
         trust: trust
       }}
    end
  end

  # The owner's decision: a job that names no tools, bound to a skill that
  # lists its own, takes that list where a job with every tool is the owner's
  # to allow (`AccessGate.every_tool_job_owners_to_allow?/1`), whatever the
  # home's every_tool_jobs says, so nobody is asked. Exact or nothing: the list
  # is taken only when the whole of it passes (`skill_list_taken?/4`);
  # otherwise the job stays list-less, and is asked about or refused as any
  # such job is.
  defp chosen_tools([], %{allowed_tools: [_ | _] = listed} = skill, trust, context) do
    if AccessGate.every_tool_job_owners_to_allow?(context) and
         skill_list_taken?(listed, skill, trust, context),
       do: {listed, :skill},
       else: {[], :call}
  end

  defp chosen_tools(allowed, _skill, _trust, _context), do: {allowed, :call}

  # The rules a skill's list must pass whole, in this order: every name is one
  # the caller could name itself; none gives the job's runs what a job with no
  # list never has (`AccessGate.job_consent_tool?/2`); and each passes the
  # checks a list the model named meets. Each of those checks judges a list
  # name by name, so each rule is asked of each name, and the names a rule
  # keeps off are known.
  @skill_list_rules [:not_visible, :consent_tool, :job_access, :kept_access, :skill_reach]

  # A list not taken says in the log which rule kept it off, naming the skill
  # and the tools only; what the model reads is unchanged.
  defp skill_list_taken?(listed, skill, trust, context) do
    case Enum.find_value(@skill_list_rules, &kept_off(&1, listed, {skill, trust, context})) do
      nil ->
        true

      {rule, names} ->
        Logger.info(
          "schedule_job: skill #{Map.get(skill, :name)}'s tool list not taken " <>
            "(#{rule_words(rule)}: #{Enum.join(names, ", ")})"
        )

        false
    end
  end

  defp kept_off(rule, listed, call) do
    case Enum.filter(listed, &breaks?(rule, &1, call)) do
      [] -> nil
      names -> {rule, names}
    end
  end

  defp breaks?(:not_visible, name, {_skill, _trust, context}),
    do: invisible_tools([name], context) != []

  defp breaks?(:consent_tool, name, {_skill, _trust, context}),
    do: AccessGate.job_consent_tool?(name, context)

  defp breaks?(:job_access, name, {_skill, _trust, context}),
    do: AccessGate.job_tools_verdict([name], context) != {:ok, :none}

  defp breaks?(:kept_access, name, {_skill, _trust, context}),
    do: KeptAccess.check_job_tools([name], context) != :ok

  defp breaks?(:skill_reach, name, {skill, trust, context}),
    do: Support.check_skill_tools(skill_job([name], trust), skill, context) != :ok

  defp rule_words(:not_visible), do: "not visible to this turn"
  defp rule_words(:consent_tool), do: "the owner's own to name"
  defp rule_words(:job_access), do: "held or widening for a job here"
  defp rule_words(:kept_access), do: "a list, trip or coding-project tool"
  defp rule_words(:skill_reach), do: "out of the skill's runs' reach"

  defp skill_job(allowed_tools, trust),
    do: %{allowed_tools: allowed_tools, capability_policy: [], created_by_trust: trust}

  # The job's own validity first (its schedule, its dates), so the owner is
  # asked about a job with every tool (`AccessGate.confirm_every_tool_job/4`,
  # the question the gate found owed) or one that signs in
  # (`AccessGate.confirm_sign_in_job/4`) only when their yes is all that is
  # left before it is created.
  defp create(attrs, tools, context) do
    repo = Support.repo(context)

    with :ok <- Registry.check_create(attrs),
         :ok <- AccessGate.confirm_every_tool_job(tools.question, shown_job(attrs), context),
         :ok <- AccessGate.confirm_sign_in_job(attrs.name, attrs.allowed_tools, context),
         {:ok, job} <- Registry.create_job(attrs, repo: repo) do
      job
      |> Support.job_payload(repo)
      |> put_tools_note(tools, context)
      |> Support.put_skill_tools_note(tools.skill, context)
      |> Support.success_json()
    else
      {:error, reason} -> Support.error(reason)
    end
  end

  # What the owner is shown of a job they are asked about.
  defp shown_job(attrs),
    do: %{
      name: attrs.name,
      schedule: attrs.schedule,
      skill_name: attrs.skill_name,
      task: attrs.task_prompt
    }

  # No list asked for, yet the job stores one: its skill's was taken
  # (`chosen_tools/4`), or a narrowed run gave it its own tools.
  defp put_tools_note(payload, %{from: :skill, skill: skill, allowed: listed}, _context) do
    note =
      "allowed_tools was empty or left out, so this job gets the tools its skill " <>
        "#{Map.get(skill, :name)} lists (#{Enum.join(listed, ", ")}): this request read " <>
        "content from outside, and a job that names no tools would get every tool."

    Map.put(payload, :note, note)
  end

  # Nobody named tools and nothing narrows it: the job has every tool but the
  # owner's kept kinds (`KeptAccess.job_run?/2`). A turn that may name those is
  # told, while the job can still be set up right.
  defp put_tools_note(payload, %{allowed: [], skill: nil}, context) do
    case kept_tools_to_name(context) do
      [] ->
        payload

      names ->
        note =
          "This job's runs have every tool but the owner's lists, trips and coding projects " <>
            "(#{Enum.join(names, ", ")}), which a job has only by name. If its task needs one " <>
            "of these, remove this job and schedule it again with allowed_tools naming that " <>
            "one and every other tool the task needs."

        Map.put(payload, :note, note)
    end
  end

  defp put_tools_note(payload, %{from: :call, requested: requested, allowed: allowed}, context),
    do: put_run_tools_note(payload, requested, allowed, context)

  # A narrowed run gave it its own tools (`Support.within_run_tools/2`), which
  # the model is told, with any name the run was granted that no capability
  # carries now.
  defp put_run_tools_note(payload, [], [_ | _] = run_tools, context) do
    note =
      "allowed_tools was empty or left out, so this job gets this run's own tools " <>
        "(#{Enum.join(run_tools, ", ")}): a run can't give a job tools it doesn't have itself." <>
        dropped_note(Support.unregistered_grants(context))

    Map.put(payload, :note, note)
  end

  defp put_run_tools_note(payload, _requested, _allowed, _context), do: payload

  defp kept_tools_to_name(context) do
    context
    |> Support.tool_names(trust: Map.get(context, :source_trust))
    |> Enum.filter(&(KeptAccess.tool_name?(&1) and nameable?(&1, context)))
    |> Enum.sort()
  end

  defp nameable?(name, context), do: KeptAccess.check_job_tools([name], context) == :ok

  defp dropped_note([]), do: ""

  defp dropped_note(names),
    do: " Granted to this run but unavailable now, so left out: #{Enum.join(names, ", ")}."

  # Audit F-08: tool names in `allowed_tools` must be a subset of the
  # capabilities the caller can currently see. A remote-channel main-agent
  # turn cannot smuggle `shell` or `web_fetch` into a future scheduled run.
  defp caller_scoped_allowed_tools(args, context) do
    requested = Support.optional_list(args, "allowed_tools")

    case invisible_tools(requested, context) do
      [] -> {:ok, requested}
      unknown -> {:error, "tools not available to the caller: #{Enum.join(unknown, ", ")}"}
    end
  end

  # The names in `names` the caller cannot see at its trust: the one rule for
  # a list it names and for a skill's list it would hand a job.
  defp invisible_tools([], _context), do: []

  defp invisible_tools(names, context) do
    visible = Support.tool_names(context, trust: Map.get(context, :source_trust))
    Enum.reject(names, &(&1 in visible))
  end

  # A job may name a skill so the future run executes inside the skill's
  # tool/policy confinement (enforced in Jobs.Runner). Reject unknown skills at
  # create time so the binding can never reference a skill that does not exist;
  # the loaded skill comes back so the result can say what its list lacks.
  defp validate_skill_name(args, context) do
    case Support.optional_string(args, "skill_name") do
      nil ->
        {:ok, nil}

      name ->
        registry = Map.get(context, :skill_registry, SkillRegistry)

        case SkillRegistry.load(registry, name) do
          {:ok, definition} -> {:ok, definition}
          {:error, {:unknown_skill, _}} -> {:error, "unknown_skill: #{name}"}
        end
    end
  catch
    :exit, reason -> {:error, "skill_registry_unavailable: #{inspect(reason)}"}
  end

  # A scheduled job inherits its creator's trust. A context with no
  # source_trust cannot create jobs — surface a clear tool error to the model
  # instead of minting a trust the caller never had. A run's own trust, which
  # its loop stamps (`effective_trust`), can sit below its person's: a plugin
  # skill's worker runs at guest under the owner's turn. The job gets the run's
  # trust, the lower of the two (`CapabilityRegistry.run_trust/1`).
  defp creator_trust(context) do
    case Map.get(context, :source_trust) do
      trust when is_atom(trust) and not is_nil(trust) ->
        {:ok, Atom.to_string(CapabilityRegistry.run_trust(context))}

      _absent ->
        {:error,
         "schedule_job requires a source_trust in context; this context cannot create scheduled jobs."}
    end
  end

  defp origin_session_id(%{conversation_key: {channel, chat_id, thread_scope}}) do
    Enum.map_join([channel, chat_id, thread_scope], ":", &target_part/1)
  end

  defp origin_session_id(context), do: Map.get(context, :session_id)

  defp target_part(:root), do: "root"
  defp target_part(value) when is_binary(value), do: value
  defp target_part(value) when is_integer(value), do: Integer.to_string(value)
  defp target_part(value) when is_atom(value), do: Atom.to_string(value)
  defp target_part(value), do: inspect(value)
end
