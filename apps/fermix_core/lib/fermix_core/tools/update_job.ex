defmodule FermixCore.Tools.UpdateJob do
  @moduledoc """
  Edit an existing scheduled job's task instructions, schedule, time limit or
  description in place, without removing and recreating it.
  """

  @behaviour FermixCore.Capabilities.Builtin.Tool

  alias FermixCore.Agents.SkillRegistry
  alias FermixCore.Capabilities.AccessGate
  alias FermixCore.Capabilities.Builtin.Tool
  alias FermixCore.Cues.Mandates
  alias FermixCore.Cues.Pins
  alias FermixCore.Jobs.DeliveryDefaults
  alias FermixCore.Jobs.Registry
  alias FermixCore.Jobs.Runner
  alias FermixCore.Kept.Access, as: KeptAccess
  alias FermixCore.Tools.JobRegistrySupport, as: Support

  @impl true
  def name, do: "update_job"

  @impl true
  def description do
    "Edit an existing Fermix scheduled job in place: revise its task instructions " <>
      "(for example to store a value the job needs, like a location or account), change " <>
      "its schedule or description, rebind it to a skill, or change where its output is " <>
      "delivered. Use this instead of removing and recreating a job when the user " <>
      "supplies missing details, wants a different time, or wants results sent elsewhere."
  end

  @impl true
  def parameters do
    %{
      type: "object",
      required: ["job_id"],
      properties: %{
        job_id: %{type: "string", description: "Scheduled job id to edit."},
        task: %{
          type: "string",
          description:
            "Replacement work instructions for the future run. Include any values the run needs (such as a location or zip code) directly in this text — scheduled runs cannot see the chat where the job was set up."
        },
        schedule: %{
          type: "string",
          description:
            "Replacement schedule expression: an interval like every 15 minutes, a 5-field cron like 0 8 * * * (8am daily), or an ISO 8601 datetime with a UTC offset (the owner's offset unless they named another zone). Cron fields support *, lists, ranges, and steps. Recomputes the next run time."
        },
        description: %{
          type: "string",
          description: "Replacement short description for the source catalog."
        },
        skill_name: %{
          type: "string",
          description:
            "Bind the job to an existing skill (rejected if unknown). The run then executes inside that skill's tool/capability confinement, intersected with the job's — never widened."
        },
        provider: %{
          type: "string",
          description:
            "Pin the job's runs to a provider (anthropic, openai, xai, openrouter, ollama, ...; must be a known, configured provider). Must be set together with model. Omit both to leave the current values unchanged. To remove an existing pin, use clear_route_pin instead."
        },
        model: %{
          type: "string",
          description:
            "Pin the job's runs to a provider-specific model id (paired with provider). Free-form — providers like ollama/openrouter accept arbitrary models. Omit both provider and model to leave the current values unchanged. To remove an existing pin, use clear_route_pin instead."
        },
        clear_route_pin: %{
          type: "boolean",
          description:
            "Set true to remove any pinned provider/model and return the job to default routing. Mutually exclusive with provider/model (set those to re-pin instead). Omit or false to leave the current pin unchanged."
        },
        timeout_seconds: %{
          type: "integer",
          minimum: 1,
          description:
            "Replacement wall-clock limit for each run, in seconds. Omit to leave it unchanged."
        },
        delivery_mode: %{
          type: "string",
          enum: ["none", "origin", "channel", "local"],
          description:
            ~s(Replacement delivery_mode. "origin" reports back to the originating chat, "channel" needs a delivery_target or configured default, "local"/"none" are silent. Omit to leave delivery unchanged.)
        },
        delivery_target: %{
          type: "object",
          description:
            "Replacement delivery target for channel mode. Omit to leave the current target unchanged; switching to none/local clears it."
        }
      }
    }
  end

  @impl true
  def when_to_use do
    "Edit a scheduled job's task, schedule, or description after it was created — especially to persist a value the run needs."
  end

  @impl true
  def examples do
    [
      %{
        args: %{"job_id" => "weather_abc", "task" => "Send the daily weather for zip 94105."},
        note: "store a parameter the scheduled run needs"
      }
    ]
  end

  @impl true
  def failure_modes do
    [
      %{tag: "missing_job_id", description: "job_id is absent or blank"},
      %{tag: "not_found", description: "job id does not exist"},
      %{tag: "empty_update", description: "no editable field provided"},
      %{tag: "invalid_schedule", description: "schedule expression cannot be parsed"},
      %{tag: "invalid_timeout", description: "timeout_seconds is not a positive whole number"},
      %{tag: "unknown_skill", description: "skill_name does not name an existing skill"},
      %{tag: "invalid_delivery", description: "delivery_mode or delivery_target is invalid"},
      %{
        tag: "route_pin_conflict",
        description: "clear_route_pin was combined with provider or model"
      },
      %{
        tag: "outside_run_tools",
        description: "the job, after the change, holds tools the calling run does not have itself"
      },
      %{
        tag: "below_job_trust",
        description: "the calling run is at guest trust and the job was set up at operator trust"
      },
      %{
        tag: "skill_drops_cue_history",
        description:
          "skill_name binds a watcher's task job to a skill whose trust or classes drop cue_history"
      },
      %{
        tag: "skill_drops_job_tools",
        description:
          "skill_name binds a skill whose trust or classes leave a tool the job's own list names off its runs"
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

  @doc """
  An edit's own checks, before any about who may make it: a skill it binds
  exists, its delivery is valid, a pin names a known provider with a model
  (or is cleared alone), and a time limit is a positive whole number of
  seconds, as `schedule_job` takes one. Returns the registry's attributes
  and the skill the edit binds, or nil. A heal's proposal is checked with it
  as an owner's edit is (M106 §5.6).
  """
  @spec change_attrs(map(), map()) :: {:ok, map(), map() | nil} | {:error, term()}
  def change_attrs(args, context) when is_map(args) and is_map(context) do
    with {:ok, skill} <- validate_skill_name(args, context),
         {:ok, delivery} <- resolve_delivery(args, context),
         {:ok, clear_route_pin?} <- validate_clear_route_pin(args),
         {:ok, route_pin} <- Support.validate_route_pin(args),
         {:ok, timeout} <- Support.optional_positive_integer(args, "timeout_seconds"),
         {:ok, attrs} <-
           update_attrs(args, skill_name(skill), delivery, route_pin, {clear_route_pin?, timeout}) do
      {:ok, attrs, skill}
    end
  end

  defp do_execute(args, context) do
    with {:ok, job_id} <- Support.required_string(args, "job_id"),
         {:ok, attrs, skill} <- change_attrs(args, context),
         {:ok, job, question} <- Support.job_access(job_id, context, :changed),
         :ok <- KeptAccess.check_job_tools(Map.get(job, :allowed_tools) || [], context),
         :ok <- Support.check_change_trust(job, context),
         :ok <- Support.check_cue_skill(job, skill, context),
         :ok <- Support.check_skill_tools(job, skill, context),
         :ok <- Support.check_within_run_tools(job, skill, context),
         :ok <- Support.check_watcher_consent(job_id, context),
         :ok <- Mandates.check_update_consent(job_id, context),
         {:ok, _patch} <- Registry.check_update(job_id, attrs, repo: Support.repo(context)),
         :ok <- Support.confirm_every_tool(question, job, :changed, context, attrs),
         :ok <- confirm_change(job, attrs, context),
         :ok <- disable_mandates(job_id, context) do
      case Registry.update_job(job_id, attrs, repo: Support.repo(context)) do
        {:ok, job} ->
          job
          |> Support.job_payload(Support.repo(context))
          |> Support.put_skill_tools_note(skill, context)
          |> Support.success_json()

        {:error, reason} ->
          Support.error(reason)
      end
    else
      {:error, reason} when is_binary(reason) -> {:ok, Tool.error(reason)}
      {:error, reason} -> Support.error(reason)
    end
  end

  # New instructions for a job that signs in ask the owner after outside
  # content (`AccessGate.confirm_sign_in_job/4`), once the edit itself is
  # valid, judged at the trust the job runs at, as `Support.job_access/3`
  # judges it. Every other edit of such a job asks nothing. (After outside
  # content, any edit of a job that names no tools asks first:
  # `Support.confirm_every_tool/5`.)
  defp confirm_change(job, attrs, context) do
    if new_instructions?(job, attrs) do
      AccessGate.confirm_sign_in_job(job.name, Map.get(job, :allowed_tools) || [], context,
        job_trust: Runner.effective_trust(job),
        change: :changed
      )
    else
      :ok
    end
  end

  # What a run is told to do: its task, and the skill whose instructions its
  # runs follow.
  defp new_instructions?(job, attrs) do
    Map.get(attrs, :task_prompt, job.task_prompt) != job.task_prompt or
      Map.get(attrs, :skill_name, job.skill_name) != job.skill_name
  end

  # M60 §10.4: a job a mandate names changes only with the mandate disabled
  # until the owner approves it again, so the change is written after the
  # disable (a failed disable leaves the job as it was).
  defp disable_mandates(job_id, context),
    do: Pins.disable_for_job(job_id, DateTime.utc_now(), repo: Support.repo(context))

  # Clearing a pin and setting one are mutually exclusive: clear_route_pin=true
  # un-pins to default routing, so combining it with a provider/model is an
  # ambiguous request, not a fallback. Reject it loud (AGENTS.md #12).
  defp validate_clear_route_pin(args) do
    clear? = Map.get(args, "clear_route_pin") == true
    has_pin? = Support.optional_string(args, "provider") || Support.optional_string(args, "model")

    if clear? and has_pin? do
      {:error, "clear_route_pin cannot be combined with provider or model"}
    else
      {:ok, clear?}
    end
  end

  defp update_attrs(args, skill_name, delivery, {provider, model}, {clear_route_pin?, timeout}) do
    attrs =
      %{}
      |> put_present(:task_prompt, Support.optional_string(args, "task"))
      |> put_present(:schedule, Support.optional_string(args, "schedule"))
      |> put_present(:description, Support.optional_string(args, "description"))
      |> put_present(:skill_name, skill_name)
      |> put_present(:provider, provider)
      |> put_present(:model, model)
      |> put_present(:timeout_seconds, timeout)
      |> put_delivery(delivery)
      |> put_route_pin_clear(clear_route_pin?)

    if map_size(attrs) == 0 do
      {:error,
       "Provide at least one of task, schedule, description, skill_name, provider/model, clear_route_pin, timeout_seconds, or delivery to update."}
    else
      {:ok, attrs}
    end
  end

  # Signals the registry to null provider AND model atomically. A dedicated
  # sentinel is required because the registry's nil-drop write path treats
  # provider: nil as "leave unchanged", so the pin would otherwise survive.
  defp put_route_pin_clear(map, true), do: Map.put(map, :clear_route_pin, true)
  defp put_route_pin_clear(map, false), do: map

  # Absent delivery yields :no_change so an unrelated edit never retargets the
  # job; an explicit delivery is validated by DeliveryDefaults before it lands.
  defp resolve_delivery(args, context) do
    case DeliveryDefaults.resolve_update(args, context) do
      :no_change -> {:ok, :no_change}
      {:ok, {mode, target}} -> {:ok, {mode, target}}
      {:error, reason} -> {:error, reason}
    end
  end

  # A re-bound skill must already exist; the run-time confinement is enforced in
  # Jobs.Runner. Absent skill_name leaves the existing binding untouched. The
  # loaded definition rides on to `Support.check_within_run_tools/3`.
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

  defp skill_name(nil), do: nil
  defp skill_name(skill), do: Map.get(skill, :name)

  defp put_delivery(map, :no_change), do: map

  defp put_delivery(map, {mode, target}) do
    Map.merge(map, %{delivery_mode: mode, delivery_target: target})
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, _key, ""), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
