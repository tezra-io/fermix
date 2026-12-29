defmodule FermixCore.Setup.Wizard do
  @moduledoc """
  Shared setup/readiness surface for CLI and web onboarding.
  """

  alias FermixCore.ComputerHistory.Config, as: ComputerHistoryConfig
  alias FermixCore.ComputerUse.Config, as: ComputerUseConfig
  alias FermixCore.Delivery.OwnerInbox
  alias FermixCore.Management.Settings.Channels.Inventory
  alias FermixCore.Memory.CompactionConfig
  alias FermixCore.Net.Egress
  alias FermixCore.PhoneCalls.CallHold
  alias FermixCore.Prompt.SetupSeeder
  alias FermixCore.Providers.Descriptor
  alias FermixCore.Providers.ModelCatalog
  alias FermixCore.Providers.PrimaryConfig
  alias FermixCore.Providers.ReasoningEffort
  alias FermixCore.Providers.Selection
  alias FermixCore.Readiness
  alias FermixCore.Realtime.Config, as: RealtimeConfig
  alias FermixCore.Sandbox.Config, as: SandboxConfig
  alias FermixCore.Setup.BootReport
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.MachineFacts
  alias FermixCore.Setup.RestartState
  alias FermixCore.Setup.SecretPaths
  alias FermixCore.Setup.SecretStore
  alias FermixCore.Setup.SecretWriteLog
  alias FermixCore.Setup.SecretWriter
  alias FermixCore.Setup.WizardState
  alias FermixCore.SkillCuration.Delivery, as: SkillCurationDelivery
  alias FermixCore.Tools.PlaceSearch.Config, as: PlaceSearchConfig
  alias FermixCore.Transcription.Registry, as: TranscriptionRegistry

  require Logger

  @type provider :: ModelCatalog.provider()
  @type reasoning_effort :: :none | :low | :medium | :high | :xhigh | :max
  @type auth_mode :: :api_key | :oauth

  @type answer ::
          {:openai_api_key, String.t()}
          | {:anthropic_api_key, String.t()}
          | {:xai_api_key, String.t()}
          | {:openrouter_api_key, String.t()}
          | {:mistral_api_key, String.t()}
          | {:venice_api_key, String.t()}
          | {:vercel_api_key, String.t()}
          | {:ollama_base_url, String.t()}
          | {:openai_base_url, String.t()}
          | {:anthropic_base_url, String.t()}
          | {:xai_base_url, String.t()}
          | {:anthropic_auth_mode, auth_mode() | String.t()}
          | {:xai_auth_mode, auth_mode() | String.t()}
          | {:provider, provider() | String.t()}
          | {:default_model, String.t()}
          | {:reasoning_effort, reasoning_effort() | String.t()}
          | {:fast, boolean() | String.t()}
          | {:compaction_threshold, float() | String.t()}
          | {:proxy, String.t()}
          | {:proxy_bypass, [String.t()] | String.t()}
          | {:review_interval_hours, non_neg_integer() | String.t()}
          | {:realtime_enabled, boolean() | String.t()}
          | {:realtime_api_key, String.t()}
          | {:realtime_engine, String.t()}
          | {:realtime_model, String.t()}
          | {:realtime_voice, String.t()}
          | {:realtime_max_session_minutes, pos_integer() | String.t()}
          | {:realtime_persist_transcripts, boolean() | String.t()}
          | {:realtime_conversation, String.t()}
          | {:realtime_camera_share, boolean() | String.t()}
          | {:realtime_screen_share, boolean() | String.t()}
          | {:computer_use_enabled, boolean() | String.t()}
          | {:computer_use_background, boolean() | String.t()}
          | {:computer_use_window_planner, String.t()}
          | {:computer_history_enabled, boolean() | String.t()}
          | {:computer_history_apps, [String.t()] | String.t()}
          | {:web_search_backend, atom() | String.t()}
          | {:place_search_backend, atom() | String.t()}
          | {:tavily_api_key, String.t()}
          | {:exa_api_key, String.t()}
          | {:parallel_api_key, String.t()}
          | {:brave_api_key, String.t()}
          | {:perplexity_api_key, String.t()}
          | {:firecrawl_api_key, String.t()}
          | {:image_backend, atom() | String.t()}
          | {:image_model, String.t()}
          | {:google_api_key, String.t()}
          | {:transcription_backend, atom() | String.t()}
          | {:transcription_model, String.t()}
          | {:transcription_api_key, String.t()}
          | {:dictation_backend, String.t()}
          | {:dictation_api_key, String.t()}
          | {:telegram_bot_token, String.t()}
          | {:telegram_owner_user_id, String.t()}
          | {:whatsapp_access_token, String.t()}
          | {:whatsapp_phone_number_id, String.t()}
          | {:whatsapp_verify_token, String.t()}
          | {:whatsapp_app_secret, String.t()}
          | {:whatsapp_owner_user_id, String.t()}
          | {:discord_bot_token, String.t()}
          | {:discord_bot_user_id, String.t()}
          | {:discord_owner_user_id, String.t()}
          | {:slack_mode, String.t()}
          | {:slack_bot_token, String.t()}
          | {:slack_signing_secret, String.t()}
          | {:slack_app_token, String.t()}
          | {:slack_owner_user_id, String.t()}
          | {:signal_account, String.t()}
          | {:signal_owner_user_id, String.t()}
          | {:imessage_owner_user_id, String.t()}
          | {:imessage_allowed_sender_ids, [String.t()] | String.t()}
          | {:imessage_enabled, boolean() | String.t()}
          | {:telegram_enabled, boolean() | String.t()}
          | {:whatsapp_enabled, boolean() | String.t()}
          | {:discord_enabled, boolean() | String.t()}
          | {:slack_enabled, boolean() | String.t()}
          | {:signal_enabled, boolean() | String.t()}
          | {:acp_enabled, boolean() | String.t()}
          | {:mobile_enabled, boolean() | String.t()}
          | {:mobile_iroh, boolean() | String.t()}
          | {:mobile_port, pos_integer()}
          | {:mobile_bind, String.t()}
          | {:mobile_advertise_mdns, boolean() | String.t()}
          | {:accessories_enabled, boolean() | String.t()}
          | {:user_name, String.t()}
          | {:timezone, String.t()}
          | {:communication_style, String.t()}
          | {:skill_curation_enabled, boolean() | String.t()}
          | {:open_loops_enabled, boolean() | String.t()}
          | {:trace_retention_keep_all, boolean() | String.t()}

  @setup_secret_paths SecretPaths.by_answer_key()

  # Providers exposing an auth-mode choice get an `<id>_auth_mode` answer
  # key; single-mode providers have none (M12 §6.1).
  @provider_auth_mode_keys FermixCore.Providers.Descriptor.all()
                           |> Enum.filter(&FermixCore.Providers.Descriptor.multi_auth_mode?/1)
                           |> Enum.map(&{&1.id, :"#{&1.id}_auth_mode"})

  # The hosted providers whose `base_url` setup writes from a flag
  # (`fermix setup --openai-base-url` and its two siblings), to point one at a
  # relay. They are not descriptor setup fields, so no question asks for them.
  @base_url_answer_keys [
    openai_base_url: :openai,
    anthropic_base_url: :anthropic,
    xai_base_url: :xai
  ]

  @realtime_true_values ~w(true yes y 1)
  @realtime_false_values ~w(false no n 0)
  # The settings only the Realtime engine takes; a move onto a task engine
  # drops them (`RealtimeConfig.normalize/1` refuses them there).
  @realtime_only_keys [:reasoning_effort, :transcription_model, :max_response_output_tokens]
  @realtime_followup_prompt_keys [
    :realtime_api_key,
    :realtime_voice,
    :realtime_max_session_minutes
  ]
  @realtime_advanced_prompt_keys [
    :realtime_persist_transcripts
  ]
  @reconfigure_prompt_keys [
    :provider,
    :default_model,
    :reasoning_effort,
    :realtime_enabled,
    :computer_use_enabled,
    :computer_history_enabled
  ]

  # The one sentence a save refuses with when this host has nowhere to put a
  # credential. Published to both doors, so neither composes its own.
  # Appended to a keyring refusal so the operator learns the other declared
  # store exists; the choice itself is theirs, made with the flag or the
  # terminal wizard's question, never by this save.
  @file_store_hint "To keep secrets in a file under your Fermix home instead " <>
                     "(readable only by your account), run: fermix setup --secret-store file"

  # What a locked keyring's refusal says once the write was tried: the
  # desktop asked, and nobody unlocked it.
  @locked_after_prompt "the login keyring is locked, and the unlock prompt was cancelled or " <>
                         "left unanswered. Unlock it when the prompt appears, or in Passwords " <>
                         "and Keys; fingerprint and automatic login leave it locked"

  # Derived from `Channels.Inventory` — the one channel table — rather than a
  # third list of the same five channels.
  @channel_enable_keys Enum.map(Inventory.channels(), &{&1, Inventory.enabled_key(&1)})

  @channel_owner_reconfigure_keys %{
    telegram_owner_user_id: :telegram,
    whatsapp_owner_user_id: :whatsapp,
    discord_owner_user_id: :discord,
    slack_owner_user_id: :slack,
    signal_owner_user_id: :signal,
    imessage_owner_user_id: :imessage
  }

  @type seeding_result :: %{
          name: :identity | :fermix | :soul | :realtime | :user | :memory,
          path: String.t(),
          outcome: :seeded | :skipped_exists | :seeded_uncommitted
        }

  @type report :: %{
          status: Readiness.status(),
          failures: [Readiness.failure()],
          wizard: WizardState.t(),
          config_path: String.t(),
          restart_required?: boolean(),
          seeding_results: [seeding_result()]
        }

  @spec report() :: report()
  def report, do: report([])

  @spec report([seeding_result()]) :: report()
  def report(seeding_results) when is_list(seeding_results) do
    readiness = Readiness.report()
    snapshot = ConfigStore.current_snapshot()

    %{
      status: readiness.status,
      failures: readiness.failures,
      wizard: build_state(snapshot, readiness),
      config_path: ConfigStore.path(),
      restart_required?: RestartState.restart().required,
      seeding_results: seeding_results
    }
  end

  @spec prompts(WizardState.t()) :: [map()]
  def prompts(%WizardState{} = state), do: prompts(state, [])

  @spec prompts(WizardState.t(), [answer()]) :: [map()]
  def prompts(%WizardState{} = state, answers) when is_list(answers) do
    specs = prompt_specs(state)

    Enum.filter(specs, fn prompt ->
      cond do
        prompt.key in @realtime_followup_prompt_keys ->
          realtime_setup_followup?(prompt, specs, answers)

        prompt.key in @realtime_advanced_prompt_keys ->
          false

        true ->
          prompt.required?
      end
    end)
  end

  @spec reconfigure_prompts(WizardState.t()) :: [map()]
  def reconfigure_prompts(%WizardState{} = state), do: reconfigure_prompts(state, [])

  @spec reconfigure_prompts(WizardState.t(), [answer()]) :: [map()]
  def reconfigure_prompts(%WizardState{} = state, answers) when is_list(answers) do
    specs = prompt_specs(state)
    persisted = persisted_snapshot()

    specs
    |> Enum.filter(fn prompt ->
      (prompt.key in @reconfigure_prompt_keys and reconfigure_offered?(prompt, persisted)) or
        realtime_reconfigure_followup?(prompt, answers) or
        channel_owner_reconfigure?(prompt, persisted)
    end)
    |> Enum.map(&Map.put(&1, :required?, true))
  end

  # reasoning_effort is offered only for providers whose descriptor says
  # the adapter sends an effort field (M12 §5.2 effort contract).
  defp reconfigure_offered?(%{key: :reasoning_effort}, persisted) do
    case chosen_provider(persisted) do
      nil -> false
      provider -> Descriptor.fetch!(provider).effort?
    end
  end

  defp reconfigure_offered?(_prompt, _persisted), do: true

  defp prompt_specs(%WizardState{} = state) do
    # Channel-secret prompts read from the persisted TOML snapshot rather than
    # the merged Application env. A token surfaced only via env vars (e.g. the
    # operator's shell) would satisfy readiness during `fermix setup` but
    # vanish in the launchd-spawned daemon, which inherits no shell env. Asking
    # for the token whenever it is unpersisted forces it onto disk where the
    # daemon will see it.
    persisted = persisted_snapshot()
    persisted_provider = chosen_provider(persisted)

    prompt_provider =
      persisted_provider || valid_provider(chosen_provider(state.config_snapshot)) || :openai

    context = prompt_context(state, persisted, persisted_provider, prompt_provider)

    provider_prompts(context) ++
      compaction_prompts(context) ++
      realtime_prompts(context) ++
      channel_prompts(context) ++
      personalization_prompts(context)
  end

  defp prompt_context(state, persisted, persisted_provider, prompt_provider) do
    provider_unset? = persisted_provider == nil
    provider_block = provider_config(persisted, prompt_provider)
    model_unset? = provider_unset? or blank?(Keyword.get(provider_block, :default_model))
    effort_unset? = provider_unset? or blank?(Keyword.get(provider_block, :reasoning_effort))

    field_unset =
      for descriptor <- Descriptor.all(), field <- descriptor.setup_fields, into: %{} do
        {field.key,
         provider_field_unpersisted?(persisted, descriptor.id, persisted_provider, field)}
      end

    %{
      state: state,
      persisted: persisted,
      prompt_provider: prompt_provider,
      provider_unset?: provider_unset?,
      model_unset?: model_unset?,
      effort_unset?: effort_unset?,
      field_unset: field_unset,
      realtime_unconfigured?: not ConfigStore.realtime_configured?(),
      default_model: ModelCatalog.default_model_for(prompt_provider)
    }
  end

  defp provider_prompts(context) do
    [
      %{
        key: :provider,
        label:
          "Provider (#{Enum.map_join(ModelCatalog.providers(), "/", &Atom.to_string/1)}; blank = #{context.prompt_provider})",
        default: context.prompt_provider,
        required?: context.provider_unset?
      }
    ] ++
      provider_field_prompts(context) ++
      [
        %{
          key: :default_model,
          label: "Default model (blank = #{context.default_model})",
          default: context.default_model,
          required?: context.model_unset?
        },
        %{
          key: :reasoning_effort,
          label:
            "Reasoning effort (#{Enum.map_join(ModelCatalog.effort_levels_for(context.prompt_provider, context.default_model), "/", &Atom.to_string/1)}; blank = high)",
          default: :high,
          required?:
            (context.provider_unset? or Descriptor.fetch!(context.prompt_provider).effort?) and
              context.effort_unset?
        }
      ]
  end

  # One prompt per descriptor setup field — credential prompts (and plain
  # fields like a keyless provider's base_url) are registry data, not
  # hand-written clauses (M12 §6.1).
  defp provider_field_prompts(context) do
    for descriptor <- Descriptor.all(), field <- descriptor.setup_fields do
      provider_field_prompt(context, descriptor, field)
    end
  end

  defp provider_field_prompt(context, descriptor, field) do
    prompt = %{
      key: field.key,
      label: field.label,
      required?:
        context.provider_unset? or
          missing_component?(context.state, "provider:#{descriptor.id}") or
          Map.fetch!(context.field_unset, field.key)
    }

    if field.default, do: Map.put(prompt, :default, field.default), else: prompt
  end

  defp provider_field_unpersisted?(persisted, provider, persisted_provider, field) do
    persisted_provider == provider and
      persisted |> provider_config(provider) |> Keyword.get(field.config_key) |> blank?()
  end

  defp channel_prompts(%{persisted: persisted}) do
    [
      %{
        key: :telegram_bot_token,
        label: "Telegram bot token",
        required?: channel_field_unpersisted?(persisted, :telegram, :bot_token, true)
      },
      %{
        key: :telegram_owner_user_id,
        label: "Telegram command owner user ID",
        required?: channel_field_unpersisted?(persisted, :telegram, :owner_user_id, true)
      },
      %{
        key: :whatsapp_access_token,
        label: "WhatsApp access token",
        required?: channel_field_unpersisted?(persisted, :whatsapp, :access_token, false)
      },
      %{
        key: :whatsapp_phone_number_id,
        label: "WhatsApp phone number ID",
        required?: channel_field_unpersisted?(persisted, :whatsapp, :phone_number_id, false)
      },
      %{
        key: :whatsapp_verify_token,
        label: "WhatsApp verify token",
        required?: channel_field_unpersisted?(persisted, :whatsapp, :verify_token, false)
      },
      %{
        key: :whatsapp_app_secret,
        label: "WhatsApp app secret",
        required?: channel_field_unpersisted?(persisted, :whatsapp, :app_secret, false)
      },
      %{
        key: :whatsapp_owner_user_id,
        label: "WhatsApp command owner user ID",
        required?: channel_field_unpersisted?(persisted, :whatsapp, :owner_user_id, false)
      },
      %{
        key: :discord_bot_token,
        label: "Discord bot token",
        required?: channel_field_unpersisted?(persisted, :discord, :bot_token, false)
      },
      %{
        key: :discord_bot_user_id,
        label: "Discord bot user ID",
        required?: channel_field_unpersisted?(persisted, :discord, :bot_user_id, false)
      },
      %{
        key: :discord_owner_user_id,
        label: "Discord command owner user ID",
        required?: channel_field_unpersisted?(persisted, :discord, :owner_user_id, false)
      },
      %{
        key: :slack_bot_token,
        label: "Slack bot token",
        required?: channel_field_unpersisted?(persisted, :slack, :bot_token, false)
      },
      %{
        key: :slack_signing_secret,
        label: "Slack signing secret",
        required?: channel_field_unpersisted?(persisted, :slack, :signing_secret, false)
      },
      %{
        key: :slack_owner_user_id,
        label: "Slack command owner user ID",
        required?: channel_field_unpersisted?(persisted, :slack, :owner_user_id, false)
      },
      %{
        key: :signal_account,
        label: "Signal account",
        required?: channel_field_unpersisted?(persisted, :signal, :account, false)
      },
      %{
        key: :signal_owner_user_id,
        label: "Signal command owner user ID",
        required?: channel_field_unpersisted?(persisted, :signal, :owner_user_id, false)
      },
      %{
        key: :imessage_owner_user_id,
        label: "Your Apple ID or phone number for iMessage",
        required?: channel_field_unpersisted?(persisted, :imessage, :owner_user_id, false)
      }
    ]
  end

  defp compaction_prompts(_context) do
    [
      %{
        key: :compaction_threshold,
        label: "Compaction threshold (blank = 0.85)",
        default: 0.85,
        required?: false
      },
      %{
        key: :review_interval_hours,
        label: "Background memory review interval in hours (blank = 24)",
        default: 24,
        required?: false
      }
    ]
  end

  defp realtime_prompts(%{persisted: persisted, realtime_unconfigured?: realtime_unconfigured?}) do
    config =
      persisted
      |> Map.get(:fermix_core, [])
      |> Keyword.get(:realtime, [])
      |> RealtimeConfig.normalize()

    voice_provider = voice_provider(config.engine)
    voice_key_unset? = provider_api_key_unpersisted?(persisted, voice_provider)

    [
      %{
        key: :realtime_enabled,
        label: "Enable local voice companion? (yes/no; blank = #{yes_no(config.enabled?)})",
        default: config.enabled?,
        required?: realtime_unconfigured?
      },
      %{
        key: :realtime_api_key,
        provider: voice_provider,
        label: voice_api_key_label(voice_provider, voice_key_unset?),
        required?: voice_key_unset?
      },
      %{
        key: :realtime_voice,
        label: "Realtime voice (blank = #{config.voice})",
        default: config.voice,
        required?: false
      },
      %{
        key: :realtime_max_session_minutes,
        label: "Realtime max session minutes (blank = #{config.max_session_minutes})",
        default: config.max_session_minutes,
        required?: false
      },
      %{
        key: :realtime_persist_transcripts,
        label:
          "Save voice transcripts locally? (yes/no; blank = #{yes_no(config.persist_transcripts?)})",
        default: config.persist_transcripts?,
        required?: false
      }
    ]
  end

  defp yes_no(true), do: "yes"
  defp yes_no(false), do: "no"

  # The voice key is the key of the provider the voice model dials, so the
  # prompt names that provider (`put_voice_api_key/2` writes its slot).
  defp voice_api_key_label(:openai, true), do: "OpenAI API key for voice"

  defp voice_api_key_label(:openai, false),
    do: "OpenAI API key for voice (blank = use the existing OpenAI provider key)"

  defp voice_api_key_label(:xai, true), do: "SpaceXAI API key for Grok voice"

  defp voice_api_key_label(:xai, false),
    do: "SpaceXAI API key for Grok voice (blank = use the existing SpaceXAI provider key)"

  defp realtime_setup_followup?(%{key: :realtime_api_key, required?: required?}, specs, answers) do
    required? and realtime_resolves_enabled?(specs, answers)
  end

  defp realtime_setup_followup?(%{key: key}, _specs, answers)
       when key in [:realtime_voice, :realtime_max_session_minutes] do
    realtime_enabled_answer(answers) == true
  end

  defp realtime_setup_followup?(_prompt, _specs, _answers), do: false

  defp realtime_reconfigure_followup?(%{key: :realtime_api_key, required?: required?}, answers) do
    required? and realtime_enabled_answer(answers) == true
  end

  defp realtime_reconfigure_followup?(%{key: key}, answers)
       when key in [:realtime_voice, :realtime_max_session_minutes] do
    realtime_enabled_answer(answers) == true
  end

  defp realtime_reconfigure_followup?(_prompt, _answers), do: false

  defp channel_owner_reconfigure?(%{key: key}, persisted) do
    case Map.fetch(@channel_owner_reconfigure_keys, key) do
      {:ok, channel} -> channel_enabled_in_persisted?(persisted, channel)
      :error -> false
    end
  end

  defp channel_enabled_in_persisted?(persisted, channel) do
    config =
      persisted
      |> Map.get(:fermix_channels, [])
      |> Keyword.get(channel, [])

    Keyword.get(config, :enabled, default_channel_enabled?(channel)) == true
  end

  defp default_channel_enabled?(:telegram), do: true
  defp default_channel_enabled?(_other), do: false

  defp realtime_resolves_enabled?(specs, answers) do
    case realtime_enabled_answer(answers) do
      value when is_boolean(value) ->
        value

      nil ->
        specs
        |> Enum.find(&(&1.key == :realtime_enabled))
        |> case do
          %{default: value} when is_boolean(value) -> value
          _prompt -> false
        end
    end
  end

  defp realtime_enabled_answer(answers) do
    case Keyword.get(answers, :realtime_enabled) do
      value when is_boolean(value) ->
        value

      value when is_binary(value) ->
        normalized = value |> String.trim() |> String.downcase()

        cond do
          normalized in @realtime_true_values -> true
          normalized in @realtime_false_values -> false
          true -> nil
        end

      _value ->
        nil
    end
  end

  defp personalization_prompts(%{state: state}) do
    [
      %{
        key: :bot_name,
        label: "Name for the assistant (what it calls itself; blank = Fermix)",
        # Optional: the agent has a default name; this only renames it.
        required?: false
      },
      %{
        key: :user_name,
        label: "Your name",
        required?: missing_component?(state, "personalization")
      },
      timezone_prompt(state),
      %{
        key: :communication_style,
        label: "Preferred communication style (e.g. concise and direct)",
        required?: missing_component?(state, "personalization")
      },
      %{
        key: :skill_curation_enabled,
        label: skill_curation_label(),
        # Optional: on by default; blank keeps the default (no TOML entry).
        required?: false
      },
      %{
        key: :open_loops_enabled,
        label: open_loops_label(),
        # Optional: on by default; blank keeps the default (no TOML entry).
        required?: false
      }
    ]
  end

  @doc """
  The setup question for `[fermix_core.skill_curation] enabled`
  (MILESTONE_26_SKILL_CURATION §6.1): it names where proposals will actually
  arrive, resolved from the same ladder delivery uses, the Fermix app by its
  place name (M106 §8, `Delivery.OwnerInbox.place/1`). Pure config reads,
  safe at wizard time.
  """
  @spec skill_curation_label() :: String.t()
  def skill_curation_label do
    destination =
      case SkillCurationDelivery.resolve_target() do
        {:ok, target} ->
          "Proposals will arrive in #{OwnerInbox.place(target)}."

        :no_delivery_target ->
          "Proposals will wait in /skills proposals until a channel owner is configured."
      end

    "Every couple of weeks, Fermix can look for tasks you repeat and offer to learn " <>
      "them as skills — with your approval each time. #{destination} Enable? (yes/no; blank = yes)"
  end

  @doc """
  The setup question for `[fermix_core.open_loops] enabled`
  (MILESTONE_78_OPEN_LOOPS §10): what the feature does, and where its check-ins
  arrive, which is the conversation the loop came from.
  """
  @spec open_loops_label() :: String.t()
  def open_loops_label do
    "When you mention something you plan to do by a date, Fermix can check in " <>
      "before it matters. A check-in arrives in the chat where you mentioned it. Enable? (yes/no; blank = yes)"
  end

  @doc """
  Saves `answers` through the shared write tail. A secret a phone call in
  progress reads (`PhoneCalls.CallHold`) refuses the whole save before
  anything lands, the store choice included; `opts[:phone_calls]` names the
  hold's ledger, for a test.
  """
  @spec save_answers(WizardState.t(), [answer()], keyword()) ::
          {:ok, report()} | {:error, term()}
  def save_answers(%WizardState{} = state, answers, opts \\ [])
      when is_list(answers) and is_list(opts) do
    {store_answer, answers} = Keyword.pop(answers, :secret_store)

    with :ok <- CallHold.check_credentials(answered_secrets(state, answers), hold_opts(opts)),
         {:ok, state, store_report} <- apply_secret_store_answer(state, store_answer),
         {:ok, verdict} <- refuse_unstorable_secrets(answers) do
      case {answers, store_report} do
        {[], %{} = report} -> {:ok, report}
        _ -> commit_answers_or_refuse(state, answers, verdict)
      end
    end
  end

  # The secrets this save writes, each by the key it is stored under: a
  # provider's own secret answers, and the voice key, which is the key of the
  # provider the engine this save leaves dials (`put_voice_api_key/2`).
  defp answered_secrets(state, answers) do
    provider_secrets =
      for descriptor <- Descriptor.all(),
          %{secret?: true, key: key} <- descriptor.setup_fields,
          not blank?(Keyword.get(answers, key)),
          do: key

    provider_secrets ++ answered_voice_key(state.config_snapshot, answers)
  end

  defp answered_voice_key(snapshot, answers) do
    if blank?(Keyword.get(answers, :realtime_api_key)),
      do: [],
      else: [snapshot |> put_realtime_config(answers) |> voice_key_provider() |> voice_key_slot()]
  end

  defp hold_opts(opts), do: Keyword.get(opts, :phone_calls, [])

  # A secret write inside the commit pipeline that fails (an unlock prompt
  # cancelled, a helper that errored) unwinds here as the same typed refusal
  # the pre-check gives, with the verdict's own words when the store was
  # locked: the pipeline is a snapshot builder, so a failed write leaves the
  # file exactly as it was.
  defp commit_answers_or_refuse(state, answers, verdict) do
    commit_answers(state, answers)
  catch
    :throw, {:secret_store_failed, key, reason} ->
      {:error, {:secret_store_failed, key, write_failure_sentence(key, reason, verdict)}}
  end

  defp write_failure_sentence(key, _reason, %{store: :keyring, state: :locked} = verdict) do
    refusal_sentence(key, %{verdict | sentence: @locked_after_prompt})
  end

  defp write_failure_sentence(key, reason, _verdict), do: SecretWriter.format_error(key, reason)

  # The store choice lands first, as its own commit, so every secret in the
  # same save is written to the store the operator just chose: the writes
  # below read the configured store from the loaded config, and a save that
  # carries no secret still records the choice.
  defp apply_secret_store_answer(state, nil), do: {:ok, state, nil}

  defp apply_secret_store_answer(%WizardState{} = state, answer) do
    with {:ok, store} <- SecretWriter.parse_store(answer) do
      if store == SecretWriter.store() do
        {:ok, state, nil}
      else
        commit_secret_store(state, store)
      end
    end
  end

  defp commit_secret_store(%WizardState{} = state, store) do
    snapshot =
      SecretStore.put_snapshot_value(state.config_snapshot, [:fermix_core, :secret_store], store)

    with {:ok, report} <- commit_snapshot(snapshot, base: state.config_snapshot) do
      {:ok, %WizardState{state | config_snapshot: ConfigStore.current_snapshot()}, report}
    end
  end

  # Design §7.4: a save that cannot store a secret says so. Every secret answer
  # is persisted as a store's sentinel, which is only meaningful once the value
  # is actually in that store; with no writer on this host the value used to be
  # dropped with a log line while the save reported success, so the operator
  # saw a stored key and the runtime had none. The refusal is here, before the
  # snapshot is built, so a save either stores every secret in it or stores
  # nothing — and it carries the store's own verdict (M38 §7.2), so a locked
  # keyring is named as one rather than timed out on.
  # A locked keyring is not refused here: someone is saving, so the write may
  # raise the desktop's unlock prompt and wait for them (`SecretWriter.put/3`
  # gives it the time). Every other unusable state has nothing to answer and is
  # refused before the snapshot is built.
  defp refuse_unstorable_secrets(answers) do
    case first_secret_answer(answers) do
      nil -> {:ok, nil}
      key -> refuse_unless_attemptable(key, SecretWriter.probe())
    end
  end

  defp refuse_unless_attemptable(key, verdict) do
    if SecretWriter.attemptable?(verdict) do
      {:ok, verdict}
    else
      {:error, {:secret_store_failed, key, refusal_sentence(key, verdict)}}
    end
  end

  @doc """
  The sentence a save refused by the secret store's verdict carries: what the
  store said, and, for the keyring, that the file store is the other choice.
  """
  @spec refusal_sentence(atom(), SecretWriter.verdict()) :: String.t()
  def refusal_sentence(key, %{store: store, sentence: sentence}) when is_atom(key) do
    env = SecretPaths.fetch!(key).env
    lead = "#{env} could not be saved: #{String.trim_trailing(sentence, ".")}."

    case store do
      :keyring -> lead <> " " <> @file_store_hint
      :file -> lead
    end
  end

  defp first_secret_answer(answers) do
    keys = secret_answer_keys()

    Enum.find_value(answers, fn {key, value} ->
      if MapSet.member?(keys, key) and is_binary(value) and String.trim(value) != "", do: key
    end)
  end

  # Derived from the registry, not hand-listed, plus the one answer key that is
  # not its own secret key: the voice key writes the voice provider's key.
  defp secret_answer_keys do
    MapSet.new([:realtime_api_key | Enum.map(SecretPaths.all(), & &1.key)])
  end

  defp commit_answers(state, answers) do
    # Model/effort writes target the provider being EDITED (the web pane's
    # `:edit_provider`), not the primary — so editing a fallback's settings doesn't
    # have to promote it. Falls back to the active/primary provider when unset (CLI).
    target = edit_provider_target(answers)

    snapshot =
      state.config_snapshot
      |> drop_unanswered_env_only_secrets(answers)
      |> put_provider_field_answers(answers)
      |> put_provider_base_url_answers(answers)
      |> put_provider_auth_mode_answers(answers)
      |> put_primary_selection(Keyword.get(answers, :provider))
      |> maybe_promote_newly_configured(blank?(Keyword.get(answers, :provider)))
      |> put_default_model(Keyword.get(answers, :default_model), target)
      |> put_subagent_model(Keyword.get(answers, :subagent_model))
      |> put_harness_default_vendor(Keyword.get(answers, :harness_default_vendor))
      |> put_harness_approved(Keyword.get(answers, :harness_approved))
      |> put_reasoning_effort(Keyword.get(answers, :reasoning_effort), target)
      |> put_fast(Keyword.get(answers, :fast), target)
      |> put_compaction_config(answers)
      |> put_memory_config(answers)
      |> put_realtime_config(answers)
      |> put_voice_api_key(Keyword.get(answers, :realtime_api_key))
      |> put_computer_use_config(answers)
      |> put_computer_history_config(answers)
      |> put_web_search_config(answers)
      |> put_place_search_config(answers)
      |> put_image_config(answers)
      |> put_transcription_config(answers)
      |> put_dictation_config(answers)
      |> put_telegram_bot_token(Keyword.get(answers, :telegram_bot_token))
      |> put_whatsapp_config(answers)
      |> put_discord_config(answers)
      |> put_slack_config(answers)
      |> put_signal_config(answers)
      |> put_imessage_config(answers)
      |> put_channel_enabled(answers)
      |> put_acp_config(answers)
      |> put_network_config(answers)
      |> put_mobile_config(answers)
      |> put_accessories_config(answers)
      |> put_channel_owner_user_ids(answers)
      |> put_personalization(answers)
      |> put_skill_curation_enabled(Keyword.get(answers, :skill_curation_enabled))
      |> put_open_loops_enabled(Keyword.get(answers, :open_loops_enabled))
      |> put_trace_retention_keep_all(Keyword.get(answers, :trace_retention_keep_all))
      |> put_bot_name(answers)
      |> ensure_sandbox_env_sources(answers)

    with {:ok, report} <- commit_snapshot(snapshot, base: state.config_snapshot) do
      refresh_user_document(answers)
      {:ok, report}
    end
  end

  @type sandbox_mode :: :strict | :standard | :open
  @type sandbox_profile :: :bare | :assistant | :extended

  @doc """
  Mutates sandbox mode, command profile, and env allowlist without going
  through the prompt-driven `save_answers/2` path. Each argument is
  optional — pass `nil` to leave the existing value untouched.

  Used by the LiveView Sandbox tab so a per-tab save persists only the
  sandbox keys. Routes through the same save → apply → seed → report
  cycle as `save_answers/2`.
  """
  @spec set_sandbox_overrides(
          sandbox_mode() | nil,
          sandbox_profile() | nil,
          [String.t()] | nil
        ) :: {:ok, report()} | {:error, term()}
  def set_sandbox_overrides(mode, profile, allow)
      when mode in [nil, :strict, :standard, :open] and
             profile in [nil, :bare, :assistant, :extended] and
             (is_nil(allow) or is_list(allow)) do
    snapshot = ConfigStore.current_snapshot()

    sandbox =
      snapshot
      |> Map.get(:sandbox)
      |> SandboxConfig.normalize()
      |> maybe_put_sandbox_mode(mode)
      |> maybe_put_sandbox_profile(profile)
      |> maybe_put_sandbox_allow(allow)

    # Strip env-only secrets so a sandbox-only update does not persist
    # OS-env-overlaid values (e.g. OPENAI_API_KEY from the shell) to TOML
    # as plaintext. Anything already in the persisted TOML stays put.
    snapshot
    |> Map.put(:sandbox, sandbox)
    |> drop_unanswered_env_only_secrets([])
    |> commit_snapshot()
  end

  @doc """
  Rewrites the sandbox environment policy alone, through the shared write tail.

  The entry for `secret.set` and `secret.clear` on the `env:<NAME>` family
  (M45 §4.3): the external-change refusal, the save, the live apply and the
  env-only drop are the ones every sibling writer runs. `update` receives the
  policy in force when this write reads the snapshot and returns the new one,
  so a change made between the caller's own checks and this write is not
  reverted by it.
  """
  @spec update_sandbox_env((SandboxConfig.env_config() -> SandboxConfig.env_config())) ::
          {:ok, report()} | {:error, term()}
  def update_sandbox_env(update) when is_function(update, 1) do
    snapshot = ConfigStore.current_snapshot()
    sandbox = snapshot |> Map.get(:sandbox) |> SandboxConfig.normalize()

    snapshot
    |> Map.put(:sandbox, %{sandbox | env: update.(sandbox.env)})
    |> drop_unanswered_env_only_secrets([])
    |> commit_snapshot()
  end

  @doc """
  Sets a provider's `auth_mode` (`:api_key` or `:oauth`) without going through
  the prompt-driven `save_answers/2` path. Used by the CLI `fermix auth
  login/logout` commands so the OAuth token write and the config route selector
  stay in sync (a stored token is inert unless `auth_mode = "oauth"`). Routes
  through the same save → apply → seed → report cycle as `save_answers/2`.

  `opts` carries the caller's world to that cycle: the tree-less CLI passes
  `supervised: false` (see `commit_snapshot/2`).
  """
  @spec set_provider_auth_mode(provider(), auth_mode() | String.t(), keyword()) ::
          {:ok, report()} | {:error, term()}
  def set_provider_auth_mode(provider, mode, opts \\ [])
      when is_atom(provider) and is_list(opts) do
    if not Descriptor.multi_auth_mode?(Descriptor.fetch!(provider)) do
      raise ArgumentError,
            "provider #{inspect(provider)} has a fixed auth mode; auth_mode is not configurable"
    end

    ConfigStore.current_snapshot()
    |> put_provider_auth_mode(provider, mode)
    |> drop_unanswered_env_only_secrets([])
    |> commit_snapshot(opts)
  end

  @doc """
  Marks `provider` as the primary provider without going through the
  prompt-driven `save_answers/2` path. Used by the web setup OAuth-completion
  handlers: connecting a provider's credentials must also persist the config
  pointer the runtime resolves through `PrimaryConfig.primary/0`, since a stored
  token is inert if no provider is primary (the end-of-setup probe resolves the
  active provider through that flag). Reads the current persisted snapshot — so
  it never clobbers an `auth_mode` the login flow just wrote — and routes
  through the same save → apply → seed → report cycle as `save_answers/2`.
  """
  @spec mark_primary(provider()) :: {:ok, report()} | {:error, term()}
  def mark_primary(provider) when is_atom(provider) do
    ConfigStore.current_snapshot()
    |> mark_primary_provider(parse_provider!(provider))
    |> drop_unanswered_env_only_secrets([])
    |> commit_snapshot()
  end

  @doc """
  Stores one secret and persists its `@keyring` reference.

  The fifth public entry into the shared write tail, and the only writer that
  takes a plaintext value. Three steps, none of them optional:

  1. the OS keyring write, through `SecretWriteLog` so a rotation is recorded
     for the restart state (a sentinel written over a sentinel is invisible to
     every snapshot comparison);
  2. the `@keyring` sentinel at the key's own `SecretPaths` path, because
     `SecretStore.resolve_sentinels/2` only reads a key back when a sentinel
     sits there — a write that stored the item alone would report the secret
     present and never load it;
  3. the same env-only drop every sibling writer runs, so a value the shell or
     the launchd unit supplied is not persisted into `config.toml` as plaintext
     by a save that was about a different key.

  A keyring failure is returned, never logged and swallowed: the operator typed
  a new credential and has to be told it did not land.

  The settings file's write guard (`RestartState.writable/0`) runs before the
  store is asked, so a write refused for an outside edit changes nothing: the
  refusal says nothing was saved, and the stored value stays the one it was.
  So does the hold on a credential a phone call in progress reads
  (`PhoneCalls.CallHold`, `{:credential_held, key, sentence}`);
  `opts[:phone_calls]` names its ledger, for a test.
  """
  @spec put_secret(atom(), String.t(), keyword()) ::
          {:ok, report()}
          | {:error, {:secret_store_failed, atom(), term()} | CallHold.refusal() | term()}
  def put_secret(key, value, opts \\ [])
      when is_atom(key) and is_binary(value) and value != "" and is_list(opts) do
    secret = SecretPaths.fetch!(key)

    # The guard `commit_snapshot/2` consults, asked before the store is touched,
    # so a refusal never follows a write it reports as not made.
    with :ok <- RestartState.writable(),
         :ok <- CallHold.check_credentials([key], hold_opts(opts)),
         :ok <- store_secret(key, value) do
      commit_secret_reference(secret, SecretWriter.current_sentinel())
    end
  end

  # The store is asked first, as every other writer asks it: a store with
  # nothing to answer is refused with its verdict, and a locked keyring gets
  # the write, which raises the unlock prompt for the person saving.
  defp store_secret(key, value) do
    with :ok <- attemptable_or_verdict(key, SecretWriter.probe()),
         :ok <- SecretWriteLog.put(key, value) do
      :ok
    else
      {:error, {:secret_store_failed, _key, _reason} = failure} -> {:error, failure}
      {:error, reason} -> {:error, {:secret_store_failed, key, reason}}
    end
  end

  defp attemptable_or_verdict(key, verdict) do
    if SecretWriter.attemptable?(verdict),
      do: :ok,
      else: {:error, {:secret_store_failed, key, {:verdict, verdict}}}
  end

  @doc """
  Makes `provider` primary when this home has no configured primary yet.

  One mechanism, both doors. `save_answers/2` has promoted the first provider an
  operator configures through the browser door since M12; a key or a sign-in
  through the management door reached `config.toml` by other tails and skipped
  it, so a fresh home kept the compiled-in `:openai` default as primary.
  Readiness gates on the primary alone, so the operator connected a provider and
  was told to connect a provider.

  A home that already has a CONFIGURED primary is untouched: after the first
  one, promotion is the explicit "Set primary" action.

  For a caller with a snapshot in flight this is the wrong entry — a key write
  promotes inside its own snapshot, one save — so this one exists for the sign-in
  flows, whose credential never enters the snapshot at all.
  """
  @spec promote_if_first_configured(provider()) :: :ok | {:error, term()}
  def promote_if_first_configured(provider) when is_atom(provider) do
    snapshot = ConfigStore.current_snapshot()

    if first_configured?(snapshot, provider) do
      commit_primary(snapshot, provider)
    else
      :ok
    end
  end

  defp commit_primary(snapshot, provider) do
    result =
      snapshot
      |> mark_primary_provider(parse_provider!(provider))
      |> drop_unanswered_env_only_secrets([])
      |> commit_snapshot()

    with {:ok, _report} <- result, do: :ok
  end

  # The one predicate behind every promotion: no configured primary yet, and
  # this provider is configured now.
  defp first_configured?(snapshot, provider) do
    not primary_established?(snapshot) and
      Selection.configured?(provider, provider_config(snapshot, provider))
  end

  # A provider key typed into the browser door is promoted by `save_answers/2`.
  # The same key sent as `secret.set` promotes here, inside the same snapshot, so
  # one write persists both the reference and the primary flag.
  defp promote_secret_provider(snapshot, %{path: [:fermix_core, :providers, provider | _rest]}) do
    if first_configured?(snapshot, provider) do
      mark_primary_provider(snapshot, parse_provider!(provider))
    else
      snapshot
    end
  end

  defp promote_secret_provider(snapshot, _secret), do: snapshot

  @doc """
  Forgets one secret: the keyring item first, then the reference that reads it.

  Keyring first is the order that cannot orphan a credential. A helper failure
  is reported rather than followed by dropping the reference, which would leave
  the value on the machine with nothing naming it. The settings file's write
  guard runs before either, so a forget refused for an outside edit deletes
  nothing and leaves no reference pointing at a deleted item; so does the hold
  on a credential a phone call in progress reads, as for `put_secret/3`.
  """
  @spec clear_secret(atom(), keyword()) ::
          {:ok, report()}
          | {:error, {:secret_store_failed, atom(), term()} | CallHold.refusal() | term()}
  def clear_secret(key, opts \\ []) when is_atom(key) and is_list(opts) do
    secret = SecretPaths.fetch!(key)

    with :ok <- RestartState.writable(),
         :ok <- CallHold.check_credentials([key], hold_opts(opts)),
         :ok <- delete_secret(key) do
      commit_secret_reference(secret, nil)
    end
  end

  defp delete_secret(key) do
    case SecretWriter.delete(key) do
      :ok -> :ok
      {:error, reason} -> {:error, {:secret_store_failed, key, reason}}
    end
  end

  # The live value is dropped as well as the persisted one, because
  # `apply_snapshot/2` merges: a key removed from the document survives in
  # application environment until the daemon restarts, so a forget that only
  # rewrote the file would leave the runtime using the credential while every
  # surface reported it gone.
  defp commit_secret_reference(secret, nil) do
    result =
      ConfigStore.current_snapshot()
      |> SecretStore.delete_snapshot_value(secret.path)
      |> drop_unanswered_env_only_secrets([{secret.key, true}])
      |> commit_snapshot()

    with {:ok, report} <- result do
      :ok = ConfigStore.forget_value(secret.path)
      {:ok, report}
    end
  end

  defp commit_secret_reference(secret, sentinel) do
    ConfigStore.current_snapshot()
    |> SecretStore.put_snapshot_value(secret.path, sentinel)
    |> promote_secret_provider(secret)
    |> drop_unanswered_env_only_secrets([{secret.key, true}])
    |> commit_snapshot()
  end

  @doc """
  The shared write tail: refuse, save, apply, re-baseline, seed, report.

  Public because it is where the external-change refusal executes, and four
  public entries plus the management writers reach the file through it. Putting
  the refusal in one of those entries instead would leave the other three able
  to revert an outside edit silently, which is the exact defect it exists for.

  The save and the apply can both run a keychain helper, so they run in the
  caller's world: a tree-less CLI verb passes `supervised: false` and each
  helper runs inline, while the daemon passes nothing and keeps its supervised
  command host (`CommandRunner.run/3`).

  `:base` is the snapshot a save of answers was built on (a setup page's,
  which may be stale): the save writes only the machine tables it changed,
  every other taken from `machine.toml` at the write
  (`ConfigStore.save_changes/3`), and what is applied is what was written.
  """
  @spec commit_snapshot(ConfigStore.runtime_config(), keyword()) ::
          {:ok, report()} | {:error, term()}
  def commit_snapshot(snapshot, opts \\ []) when is_map(snapshot) and is_list(opts) do
    supervised = Keyword.take(opts, [:supervised])

    # `save_snapshot/2` records the new baseline itself, so there is one
    # recording site for every writer rather than one per tail.
    with :ok <- RestartState.writable(),
         {:ok, written} <- saved(snapshot, Keyword.get(opts, :base), supervised),
         :ok <- ConfigStore.apply_snapshot(written, supervised),
         {:ok, seeding_results} <- seed_prompt_files(written) do
      {:ok, BootReport.refresh_if_started(seeding_results) || report(seeding_results)}
    end
  end

  defp saved(snapshot, nil, supervised) do
    with :ok <- ConfigStore.save_snapshot(snapshot, supervised), do: {:ok, snapshot}
  end

  defp saved(snapshot, base, supervised), do: ConfigStore.save_changes(snapshot, base, supervised)

  # "Newly configured" = a pre/post eligibility diff against the persisted
  # TOML snapshot (docs/design/MULTI_PROVIDER_FAILOVER.md §2). Runs in the
  # save_answers pipeline AFTER credential/auth-mode answers are applied
  # (so OAuth auth-mode flips are seen) and BEFORE the model/effort
  # writers (so a newly promoted provider receives its fields — §4). An
  # explicit provider answer disables it (put_primary_selection already
  # chose). The CLI login path (`set_provider_auth_mode`) has no promotion
  # code at all — primary promotion is a setup-save decision only. Codex
  # never trips this diff (its credentials live in the auth store, not the
  # snapshot); it becomes primary via the explicit provider answer.
  defp maybe_promote_newly_configured(snapshot, false), do: snapshot

  # Auto-promote ONLY during initial setup, i.e. when no primary has been chosen
  # yet — the first provider configured becomes primary. Once a primary exists,
  # a newly configured provider stays a FALLBACK; promotion is then an explicit
  # "Set primary" action (which sends a :provider answer -> put_primary_selection).
  defp maybe_promote_newly_configured(snapshot, true) do
    if primary_established?(snapshot) do
      snapshot
    else
      case newly_configured_providers(snapshot) do
        [] -> snapshot
        # Catalog order — deterministic when one save configures several.
        [provider | _rest] -> mark_primary_provider(snapshot, provider)
      end
    end
  end

  # A primary counts as "established" only when the chosen provider (a primary
  # flag, or the legacy `agent.provider`) is actually CONFIGURED. An unconfigured
  # default — e.g. the compiled-in `agent.provider = :openai` on a fresh install —
  # does not count, so the first provider the operator configures still becomes
  # primary. Once a configured primary exists, newly configured providers stay
  # fallbacks (promotion is then the explicit "Set primary" action).
  defp primary_established?(snapshot) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    providers = Keyword.get(fermix_core, :providers, [])
    agent = Keyword.get(fermix_core, :agent, [])

    case PrimaryConfig.chosen_in(providers, agent) do
      {:ok, nil} -> false
      {:ok, provider} -> Selection.configured?(provider, Keyword.get(providers, provider, []))
      {:error, _multiple} -> true
    end
  end

  defp newly_configured_providers(snapshot) do
    persisted = persisted_snapshot()

    Enum.filter(ModelCatalog.providers(), fn provider ->
      Selection.configured?(provider, provider_config(snapshot, provider)) and
        not Selection.configured?(provider, provider_config(persisted, provider))
    end)
  end

  defp maybe_put_sandbox_mode(sandbox, nil), do: sandbox
  defp maybe_put_sandbox_mode(sandbox, mode), do: %{sandbox | mode: mode}

  defp maybe_put_sandbox_profile(sandbox, nil), do: sandbox

  defp maybe_put_sandbox_profile(sandbox, profile) do
    %{sandbox | commands: Map.put(sandbox.commands, :profile, profile)}
  end

  defp maybe_put_sandbox_allow(sandbox, nil), do: sandbox

  defp maybe_put_sandbox_allow(sandbox, allow) do
    %{sandbox | env: Map.put(sandbox.env, :allow, Enum.uniq(allow))}
  end

  defp ensure_sandbox_env_sources(snapshot, answers) do
    SecretPaths.sandbox_env_eligible()
    |> Enum.reduce(snapshot, fn secret, acc ->
      if SecretWriter.available?() and answered?(answers, secret.key) do
        add_sandbox_env_source(acc, secret)
      else
        acc
      end
    end)
  end

  defp add_sandbox_env_source(snapshot, secret) do
    sandbox = SandboxConfig.normalize(Map.get(snapshot, :sandbox))
    env_name = secret.env

    allow = add_if_missing(sandbox.env.allow, env_name)
    sources = Map.put_new(sandbox.env.sources, env_name, SecretWriter.command_source(secret.key))

    updated_env = %{sandbox.env | allow: allow, sources: sources}
    Map.put(snapshot, :sandbox, %{sandbox | env: updated_env})
  end

  defp add_if_missing(list, item) when is_list(list) do
    if item in list, do: list, else: list ++ [item]
  end

  defp drop_unanswered_env_only_secrets(snapshot, answers) do
    persisted = persisted_snapshot()

    Enum.reduce(@setup_secret_paths, snapshot, fn {answer_key, path}, acc ->
      cond do
        answered?(answers, answer_key) ->
          acc

        not blank?(SecretStore.get_snapshot_value(persisted, path)) ->
          acc

        true ->
          SecretStore.delete_snapshot_value(acc, path)
      end
    end)
  end

  defp answered?(answers, key), do: not blank?(Keyword.get(answers, key))

  @doc """
  Re-runs prompt-file seeding against the current persisted snapshot.

  Used by the CLI re-run path: when the operator re-runs `mix fermix.setup`
  (e.g., after deleting `SOUL.md`), this recreates any missing files without
  requiring new answers. Idempotent — files that already exist are skipped by
  `SetupSeeder`.
  """
  @spec seed_now() :: {:ok, [seeding_result()]} | {:error, term()}
  def seed_now do
    seed_prompt_files(ConfigStore.current_snapshot())
  end

  defp build_state(snapshot, readiness) do
    %WizardState{
      step: step_for(readiness.failures, snapshot),
      config_snapshot: snapshot,
      enabled_channels: enabled_channels(snapshot),
      validation_errors: readiness.failures,
      dirty?: false
    }
  end

  @personalization_keys [:user_name, :timezone, :communication_style]

  # The machine's own zone is the default, the same answer the first boot
  # seeds (`Setup.MachineFacts`); a machine that cannot say offers none, and
  # the question stands as it is.
  defp timezone_prompt(state) do
    required? = missing_component?(state, "personalization")

    case MachineFacts.timezone() do
      {:ok, zone} ->
        %{
          key: :timezone,
          label: "Your timezone (e.g. America/Los_Angeles; blank = #{zone})",
          default: zone,
          required?: required?
        }

      :error ->
        %{key: :timezone, label: "Your timezone (e.g. America/Los_Angeles)", required?: required?}
    end
  end

  @channel_components ~w(
    channel:telegram channel:whatsapp channel:discord channel:slack channel:signal channel:imessage
  )

  defp step_for(failures, snapshot) do
    components = Enum.map(failures, & &1.component) |> MapSet.new()

    cond do
      Enum.any?(components, &String.starts_with?(&1, "provider:")) -> :provider
      chosen_provider(snapshot) == nil -> :model
      Enum.any?(@channel_components, &MapSet.member?(components, &1)) -> :channel
      MapSet.member?(components, "personalization") -> :personalization
      true -> :review
    end
  end

  # The explicitly chosen provider (primary flag, else legacy
  # agent.provider) or nil — nil keeps the provider question in setup.
  # Hand-edited multiple primaries also map to nil here so setup stays
  # usable as the repair surface (the next save rewrites exactly one
  # primary); routing and readiness fail loud on it elsewhere.
  defp chosen_provider(snapshot) do
    fermix_core = Map.get(snapshot, :fermix_core, [])

    case PrimaryConfig.chosen_in(
           Keyword.get(fermix_core, :providers, []),
           Keyword.get(fermix_core, :agent, [])
         ) do
      {:ok, provider} -> provider
      {:error, :multiple_primary} -> nil
    end
  end

  defp valid_provider(provider) do
    if provider in ModelCatalog.providers(), do: provider, else: nil
  end

  defp provider_config(snapshot, provider) do
    snapshot
    |> Map.get(:fermix_core, [])
    |> Keyword.get(:providers, [])
    |> Keyword.get(provider, [])
  end

  defp provider_api_key_unpersisted?(persisted, provider) do
    persisted
    |> provider_config(provider)
    |> Keyword.get(:api_key)
    |> blank?()
  end

  defp enabled_channels(snapshot) do
    channels = Map.get(snapshot, :fermix_channels, [])

    []
    |> put_enabled_channel(:telegram, Keyword.get(channels, :telegram, []), true)
    |> put_enabled_channel(:whatsapp, Keyword.get(channels, :whatsapp, []), false)
    |> put_enabled_channel(:discord, Keyword.get(channels, :discord, []), false)
    |> put_enabled_channel(:slack, Keyword.get(channels, :slack, []), false)
    |> put_enabled_channel(:signal, Keyword.get(channels, :signal, []), false)
    |> put_enabled_channel(:imessage, Keyword.get(channels, :imessage, []), false)
    |> put_enabled_channel(:acp, Keyword.get(channels, :acp, []), true)
    |> put_enabled_channel(:mobile, Keyword.get(channels, :mobile, []), false)
    |> Enum.reverse()
  end

  defp put_enabled_channel(channels, name, config, default) do
    if Keyword.get(config, :enabled, default) == true do
      [name | channels]
    else
      channels
    end
  end

  defp missing_component?(state, component) do
    Enum.any?(state.validation_errors, &(&1.component == component))
  end

  # `resolve_secrets: false`: every consumer (prompt gating, `configured?`,
  # `blank?` presence checks) only asks whether a secret is PRESENT, and an
  # unresolved `@keyring` sentinel is already non-blank. Resolving here spawned
  # one `security` subprocess per secret on every setup-page load (the 0.5.x
  # setup-latency regression) for an answer the sentinel already gives.
  # Through the shared loader, so a file the parser REFUSES is the same answer as
  # a file it cannot read. `load_runtime_config/1` raises rather than returns for
  # a poisoned document, and that raise reached here before the write tail's own
  # gate could run, so a poisoned `config.toml` crashed every save and every
  # prompt build instead of refusing with a sentence. Nothing is written from
  # this degraded snapshot: `commit_snapshot/1` refuses `config_unreadable`
  # before any save, and dropping every env-only secret is the safe direction.
  defp persisted_snapshot do
    case RestartState.load_persisted() do
      {:ok, snapshot} -> ConfigStore.persistable_snapshot(snapshot)
      {:error, _sentence} -> ConfigStore.persistable_snapshot(empty_snapshot())
    end
  end

  defp empty_snapshot do
    %{
      fermix_core: [],
      sandbox: SandboxConfig.to_keyword(SandboxConfig.default()),
      fermix_channels: [],
      fermix_web: []
    }
  end

  defp channel_field_unpersisted?(persisted, channel, field, default_enabled?) do
    config =
      persisted
      |> Map.get(:fermix_channels, [])
      |> Keyword.get(channel, [])

    enabled? = Keyword.get(config, :enabled, default_enabled?) == true
    enabled? and blank?(Keyword.get(config, field))
  end

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_), do: false

  # One writer per descriptor setup field: secrets route through the
  # OS keyring (sentinel in the snapshot), plain fields persist trimmed.
  # Writes go through update_provider_block so sibling [fermix_core.*]
  # sections (routing, personalization, agent, …) are preserved.
  defp put_provider_field_answers(snapshot, answers) do
    Enum.reduce(Descriptor.all(), snapshot, fn descriptor, acc ->
      Enum.reduce(descriptor.setup_fields, acc, fn field, inner ->
        put_provider_field_answer(inner, descriptor.id, field, Keyword.get(answers, field.key))
      end)
    end)
  end

  defp put_provider_field_answer(snapshot, _provider, _field, value) when value in [nil, ""],
    do: snapshot

  defp put_provider_field_answer(snapshot, provider, %{secret?: true} = field, value) do
    sentinel = secret_snapshot_value(field.key, value)

    if is_nil(sentinel) do
      snapshot
    else
      update_provider_block(snapshot, provider, field.config_key, sentinel)
    end
  end

  defp put_provider_field_answer(snapshot, provider, field, value) do
    case String.trim(to_string(value)) do
      "" -> snapshot
      trimmed -> update_provider_block(snapshot, provider, field.config_key, trimmed)
    end
  end

  # One writer per base URL answer, into that provider's own block whichever
  # provider is primary. An absent answer changes nothing; a value
  # `base_url_refusal/1` refuses raises with its sentence before anything is
  # saved. The value is written trimmed, otherwise as given.
  defp put_provider_base_url_answers(snapshot, answers) do
    Enum.reduce(@base_url_answer_keys, snapshot, fn {key, provider}, acc ->
      case Keyword.get(answers, key) do
        nil -> acc
        value -> update_provider_block(acc, provider, :base_url, valid_base_url!(key, value))
      end
    end)
  end

  defp valid_base_url!(key, value) do
    case base_url_refusal([{key, value}]) do
      nil -> String.trim(value)
      sentence -> raise ArgumentError, sentence
    end
  end

  @doc """
  The sentence refusing the first provider base URL answer in `answers`
  (`openai_base_url`, `anthropic_base_url`, `xai_base_url`) that is not an
  absolute `http://` or `https://` URL with a host, or `nil` when every one
  given is. An absent or `nil` answer is not checked. `fermix setup` asks this
  before it writes anything, so a refused flag leaves the settings file as it
  was. The sentence does not repeat the value.
  """
  @spec base_url_refusal(keyword()) :: String.t() | nil
  def base_url_refusal(answers) when is_list(answers) do
    Enum.find_value(@base_url_answer_keys, fn {key, provider} ->
      value = Keyword.get(answers, key)
      if is_nil(value) or http_url?(value), do: nil, else: base_url_sentence(key, provider)
    end)
  end

  defp http_url?(value) when is_binary(value) do
    case URI.new(String.trim(value)) do
      {:ok, %URI{scheme: scheme, host: host}} ->
        scheme in ["http", "https"] and host not in [nil, ""]

      {:error, _part} ->
        false
    end
  end

  defp http_url?(_value), do: false

  defp base_url_sentence(key, provider) do
    flag = key |> Atom.to_string() |> String.replace("_", "-")

    "--#{flag} must be an absolute http:// or https:// URL with a host, such as " <>
      "#{Descriptor.fetch!(provider).default_base_url}."
  end

  defp put_provider_auth_mode_answers(snapshot, answers) do
    Enum.reduce(@provider_auth_mode_keys, snapshot, fn {provider, answer_key}, acc ->
      put_provider_auth_mode(acc, provider, Keyword.get(answers, answer_key))
    end)
  end

  # The voice key is the api_key of the provider the voice model dials: OpenAI's
  # for both OpenAI engines, SpaceXAI's for Grok. It is written after the
  # realtime answers, so the engine it reads is the one this save leaves (a model
  # picked in the same save decides), and after primary promotion, so a voice key
  # never makes its provider the primary chat provider.
  defp put_voice_api_key(snapshot, value) when value in [nil, ""], do: snapshot

  defp put_voice_api_key(snapshot, api_key) do
    provider = voice_key_provider(snapshot)
    sentinel = secret_snapshot_value(voice_key_slot(provider), api_key)

    if is_nil(sentinel) do
      snapshot
    else
      update_provider_block(snapshot, provider, :api_key, sentinel)
    end
  end

  # The provider the voice engine `snapshot` holds dials.
  defp voice_key_provider(snapshot) do
    snapshot
    |> Map.get(:fermix_core, [])
    |> Keyword.get(:realtime, [])
    |> realtime_engine()
    |> voice_provider()
  end

  defp voice_provider(engine) do
    case RealtimeConfig.provider_for_engine(engine) do
      "openai" -> :openai
      "xai" -> :xai
    end
  end

  defp voice_key_slot(:openai), do: :openai_api_key
  defp voice_key_slot(:xai), do: :xai_api_key

  # blank/nil → no-op; an invalid value raises rather than silently dropping
  # (a bad auth_mode would leave the route on api_key and confuse the operator).
  defp put_provider_auth_mode(snapshot, _provider, nil), do: snapshot
  defp put_provider_auth_mode(snapshot, _provider, ""), do: snapshot

  defp put_provider_auth_mode(snapshot, provider, mode) do
    normalized = normalize_auth_mode!(mode)
    providers = snapshot |> Map.get(:fermix_core, []) |> Keyword.get(:providers, [])
    block = providers |> Keyword.get(provider, []) |> Keyword.put(:auth_mode, normalized)

    Map.put(
      snapshot,
      :fermix_core,
      Keyword.put(
        Map.get(snapshot, :fermix_core, []),
        :providers,
        Keyword.put(providers, provider, block)
      )
    )
  end

  defp normalize_auth_mode!(mode) when mode in [:api_key, :oauth], do: mode
  defp normalize_auth_mode!("api_key"), do: :api_key
  defp normalize_auth_mode!("oauth"), do: :oauth

  defp normalize_auth_mode!(other) do
    raise ArgumentError, "auth_mode must be :api_key or :oauth, got: #{inspect(other)}"
  end

  defp put_primary_selection(snapshot, nil), do: snapshot
  defp put_primary_selection(snapshot, ""), do: snapshot

  defp put_primary_selection(snapshot, value),
    do: mark_primary_provider(snapshot, parse_provider!(value))

  @doc """
  Marks exactly one provider primary: `primary = true` on `provider`,
  `primary = false` on every other non-empty provider block (absence
  already means false — never materialize a block just to carry it).
  Also completes the legacy migration by dropping `agent.provider` from
  the snapshot: once flags are written, nothing writes the legacy key.
  """
  @spec mark_primary_provider(ConfigStore.runtime_config(), provider()) ::
          ConfigStore.runtime_config()
  def mark_primary_provider(snapshot, provider) when is_atom(provider) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    providers = Keyword.get(fermix_core, :providers, [])

    updated =
      Enum.reduce(ModelCatalog.providers(), providers, fn p, acc ->
        set_primary_flag(acc, p, p == provider)
      end)

    agent = fermix_core |> Keyword.get(:agent, []) |> Keyword.delete(:provider)

    Map.put(
      snapshot,
      :fermix_core,
      fermix_core |> Keyword.put(:providers, updated) |> Keyword.put(:agent, agent)
    )
  end

  defp set_primary_flag(providers, provider, true) do
    block = providers |> Keyword.get(provider, []) |> Keyword.put(:primary, true)
    Keyword.put(providers, provider, block)
  end

  defp set_primary_flag(providers, provider, false) do
    case Keyword.get(providers, provider, []) do
      [] -> providers
      block -> Keyword.put(providers, provider, Keyword.put(block, :primary, false))
    end
  end

  # `target` is the provider whose block receives the write — the edited provider
  # (web pane), or the active/primary provider when unset (CLI). Decoupling this
  # from the primary is what lets a fallback be edited without being promoted.
  defp put_default_model(snapshot, nil, _target), do: snapshot
  defp put_default_model(snapshot, "", _target), do: snapshot

  defp put_default_model(snapshot, value, target) when is_binary(value) do
    case String.trim(value) do
      "" ->
        raise ArgumentError, "default_model cannot be blank"

      trimmed ->
        update_provider_block(
          snapshot,
          target || active_provider(snapshot),
          :default_model,
          trimmed
        )
    end
  end

  defp put_reasoning_effort(snapshot, nil, _target), do: snapshot
  defp put_reasoning_effort(snapshot, "", _target), do: snapshot

  defp put_reasoning_effort(snapshot, value, target) do
    effort = parse_reasoning_effort!(value)
    provider = target || active_provider(snapshot)

    if Descriptor.fetch!(provider).effort? do
      update_provider_block(snapshot, provider, :reasoning_effort, effort)
    else
      raise ArgumentError,
            "provider #{inspect(provider)} does not support reasoning_effort " <>
              "(effort-capable providers: #{Enum.map_join(effort_providers(), ", ", &Atom.to_string/1)})"
    end
  end

  defp effort_providers do
    for descriptor <- Descriptor.all(), descriptor.effort?, do: descriptor.id
  end

  # Fast mode lands on the provider being edited, and only on one whose
  # descriptor carries the key: OpenAI Codex's plan route ignores the tier.
  defp put_fast(snapshot, nil, _target), do: snapshot
  defp put_fast(snapshot, "", _target), do: snapshot

  defp put_fast(snapshot, value, target) do
    fast = parse_fast!(value)
    provider = target || active_provider(snapshot)

    if :fast in Descriptor.fetch!(provider).config_keys do
      update_provider_block(snapshot, provider, :fast, fast)
    else
      raise ArgumentError,
            "provider #{inspect(provider)} has no fast mode " <>
              "(fast mode providers: #{Enum.map_join(fast_providers(), ", ", &Atom.to_string/1)})"
    end
  end

  defp fast_providers do
    for descriptor <- Descriptor.all(), :fast in descriptor.config_keys, do: descriptor.id
  end

  defp parse_fast!(value) when is_boolean(value), do: value
  defp parse_fast!("true"), do: true
  defp parse_fast!("false"), do: false

  defp parse_fast!(value) do
    raise ArgumentError, "invalid fast mode #{inspect(value)}; expected true or false"
  end

  defp edit_provider_target(answers) do
    case Keyword.get(answers, :edit_provider) do
      value when value in [nil, ""] -> nil
      value -> parse_provider!(value)
    end
  end

  defp parse_provider!(value) when is_atom(value) do
    if value in ModelCatalog.providers() do
      value
    else
      raise ArgumentError,
            "unknown provider #{inspect(value)}; expected one of #{inspect(ModelCatalog.providers())}"
    end
  end

  defp parse_provider!(value) when is_binary(value) do
    trimmed = value |> String.trim() |> String.downcase()

    Enum.find(ModelCatalog.providers(), fn p -> Atom.to_string(p) == trimmed end) ||
      raise ArgumentError,
            "unknown provider #{inspect(value)}; expected one of #{Enum.map_join(ModelCatalog.providers(), ", ", &Atom.to_string/1)}"
  end

  defp parse_reasoning_effort!(value) do
    case ReasoningEffort.parse(value) do
      {:ok, level} ->
        level

      :error ->
        raise ArgumentError,
              "invalid reasoning_effort #{inspect(value)}; " <>
                "expected one of #{Enum.map_join(ReasoningEffort.levels(), ", ", &Atom.to_string/1)}"
    end
  end

  # Which provider block receives model/effort writes. Re-anchored on
  # the primary flag (mark_primary_provider runs earlier in the save
  # pipeline); the legacy agent.provider key remains readable as migration
  # input until the first flag write removes it.
  defp active_provider(snapshot) do
    fermix_core = Map.get(snapshot, :fermix_core, [])

    case PrimaryConfig.primary_in(
           Keyword.get(fermix_core, :providers, []),
           Keyword.get(fermix_core, :agent, [])
         ) do
      {:ok, provider} ->
        provider

      {:error, :multiple_primary} ->
        raise ArgumentError,
              "more than one provider has primary = true; mark exactly one provider primary"
    end
  end

  defp update_provider_block(snapshot, provider, key, value) when is_atom(provider) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    providers = Keyword.get(fermix_core, :providers, [])
    block = providers |> Keyword.get(provider, []) |> Keyword.put(key, value)

    Map.put(
      snapshot,
      :fermix_core,
      Keyword.put(fermix_core, :providers, Keyword.put(providers, provider, block))
    )
  end

  # "Same as main" (blank, or equal to the resolved main model) is encoded as the
  # ABSENCE of the key — we DELETE rather than write it. This is deliberate, and
  # the reason we don't just always-write `subagent_model` defaulting to the main
  # model: "inherit" is not a model, it's "whatever the main agent actually
  # resolves to at run time", which a stored string cannot represent. A written
  # value is a frozen pin, so always-writing would (1) silently NOT follow a later
  # main-model change (drift) and (2) make workers resolve a strict single route
  # and lose the main agent's inherited failover chain. Absence avoids both — the
  # worker inherits the live chain. Keeping it absent costs this one delete branch;
  # an always-present key would cost sync-on-main-change logic instead. The UI
  # still shows an explicit "Same as main model" default, so absence is invisible
  # to the operator. (docs/design/SUBAGENT_MODEL_SELECTION.md §7a + §15 review.)
  #
  # Writes to [fermix_core.routing], never the provider block. `subagent_provider`
  # is intentionally not written — resolve-time defaulting follows the live primary.
  #
  # An ABSENT answer (nil — the key wasn't part of this save) PRESERVES the existing
  # value; only an explicit blank/main-model value means "inherit" (delete). Without
  # this distinction, every save that doesn't carry a subagent_model answer (the CLI,
  # a realtime-key save, a fallback-provider pane) would wipe the setting.
  defp put_subagent_model(snapshot, nil), do: snapshot

  defp put_subagent_model(snapshot, value) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed == "" or trimmed == active_provider_default_model(snapshot) do
      delete_routing_key(snapshot, :subagent_model)
    else
      put_routing_key(snapshot, :subagent_model, trimmed)
    end
  end

  defp active_provider_default_model(snapshot) do
    provider = active_provider(snapshot)

    block =
      snapshot
      |> Map.get(:fermix_core, [])
      |> Keyword.get(:providers, [])
      |> Keyword.get(provider, [])

    ModelCatalog.effective_model(provider, block)
  end

  defp put_routing_key(snapshot, key, value) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    routing = fermix_core |> Keyword.get(:routing, []) |> Keyword.put(key, value)
    Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :routing, routing))
  end

  defp delete_routing_key(snapshot, key) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    routing = fermix_core |> Keyword.get(:routing, []) |> Keyword.delete(key)
    Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :routing, routing))
  end

  # `[fermix_core.harness] default_vendor` steers the unspecified-vendor case
  # (design §7.4). Web-only, mirroring the subagent-model reducer (D12): an
  # ABSENT answer (nil) PRESERVES the existing value; an explicit blank means
  # "no preference" and DELETES the key (the config validator rejects an empty
  # string, so the key must be absent rather than set to "").
  defp put_harness_default_vendor(snapshot, nil), do: snapshot

  defp put_harness_default_vendor(snapshot, value) when is_binary(value) do
    case String.trim(value) do
      "" -> delete_harness_key(snapshot, :default_vendor)
      trimmed -> put_harness_key(snapshot, :default_vendor, trimmed)
    end
  end

  # `[fermix_core.harness] approved` is the consent gate (design §22).
  # Web-only, mirroring `default_vendor`: an ABSENT answer (nil) PRESERVES the
  # existing value, a new home's included (`Harness.Config.new_home/0`); `true`
  # grants consent, `false` clears the key, which this computer's machine.toml then
  # writes as `false` (M98 D5).
  defp put_harness_approved(snapshot, nil), do: snapshot
  defp put_harness_approved(snapshot, true), do: put_harness_key(snapshot, :approved, true)
  defp put_harness_approved(snapshot, false), do: delete_harness_key(snapshot, :approved)

  defp put_harness_key(snapshot, key, value) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    harness = fermix_core |> Keyword.get(:harness, []) |> Keyword.put(key, value)
    Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :harness, harness))
  end

  defp delete_harness_key(snapshot, key) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    harness = fermix_core |> Keyword.get(:harness, []) |> Keyword.delete(key)
    Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :harness, harness))
  end

  defp put_telegram_bot_token(snapshot, nil), do: snapshot
  defp put_telegram_bot_token(snapshot, ""), do: snapshot

  defp put_telegram_bot_token(snapshot, bot_token) do
    sentinel = secret_snapshot_value(:telegram_bot_token, bot_token)
    if is_nil(sentinel), do: snapshot, else: put_telegram_secret(snapshot, sentinel)
  end

  defp put_telegram_secret(snapshot, sentinel) do
    channels = Map.get(snapshot, :fermix_channels, [])

    telegram =
      snapshot
      |> Map.get(:fermix_channels, [])
      |> Keyword.get(:telegram, [])
      |> Keyword.put(:enabled, true)
      |> Keyword.put_new(:mode, :webhook)
      |> Keyword.put(:bot_token, sentinel)

    Map.put(snapshot, :fermix_channels, Keyword.put(channels, :telegram, telegram))
  end

  defp put_compaction_config(snapshot, answers) do
    case normalize_compaction_threshold(Keyword.get(answers, :compaction_threshold)) do
      nil ->
        snapshot

      threshold ->
        fermix_core = Map.get(snapshot, :fermix_core, [])
        existing = Keyword.get(fermix_core, :compaction, [])
        compaction = CompactionConfig.normalize(Keyword.put(existing, :threshold, threshold))
        Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :compaction, compaction))
    end
  end

  defp normalize_compaction_threshold(nil), do: nil
  defp normalize_compaction_threshold(""), do: nil

  defp normalize_compaction_threshold(value) when is_float(value), do: value

  defp normalize_compaction_threshold(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {threshold, ""} -> threshold
      _invalid -> raise ArgumentError, "invalid compaction threshold #{inspect(value)}"
    end
  end

  defp put_memory_config(snapshot, answers) do
    case normalize_review_interval_hours(Keyword.get(answers, :review_interval_hours)) do
      nil ->
        snapshot

      hours ->
        fermix_core = Map.get(snapshot, :fermix_core, [])
        existing = Keyword.get(fermix_core, :memory, [])
        memory = Keyword.put(existing, :review_interval_hours, hours)
        Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :memory, memory))
    end
  end

  defp put_realtime_config(snapshot, answers) do
    case realtime_values(answers) do
      [] -> snapshot
      values -> commit_realtime_config(snapshot, values)
    end
  end

  defp realtime_values(answers) do
    [
      enabled:
        normalize_realtime_bool(Keyword.get(answers, :realtime_enabled), :realtime_enabled),
      engine: realtime_engine_answer(answers),
      model: normalize_realtime_string(Keyword.get(answers, :realtime_model), :realtime_model),
      reasoning_effort:
        normalize_realtime_string(
          Keyword.get(answers, :realtime_reasoning_effort),
          :realtime_reasoning_effort
        ),
      voice: normalize_realtime_string(Keyword.get(answers, :realtime_voice), :realtime_voice),
      max_session_minutes:
        normalize_realtime_positive_int(
          Keyword.get(answers, :realtime_max_session_minutes),
          :realtime_max_session_minutes
        ),
      persist_transcripts:
        normalize_realtime_bool(
          Keyword.get(answers, :realtime_persist_transcripts),
          :realtime_persist_transcripts
        ),
      conversation:
        normalize_realtime_string(
          Keyword.get(answers, :realtime_conversation),
          :realtime_conversation
        ),
      camera_share:
        normalize_realtime_bool(
          Keyword.get(answers, :realtime_camera_share),
          :realtime_camera_share
        ),
      screen_share:
        normalize_realtime_bool(
          Keyword.get(answers, :realtime_screen_share),
          :realtime_screen_share
        )
    ]
    |> reject_nil_values()
  end

  # The model is the operator-facing choice and the engine follows from it, so
  # an answer set that names only the model still writes the engine the
  # configuration stores. `:realtime_engine` stays an accepted answer for the
  # doors that send both, and then the two have to agree: resolving a
  # disagreement in favour of either one would write a pair the operator never
  # chose, so it is refused with both named. A model no engine ships leaves the
  # engine alone and is refused by name in `RealtimeConfig.normalize/1`.
  defp realtime_engine_answer(answers) do
    engine = normalize_realtime_string(Keyword.get(answers, :realtime_engine), :realtime_engine)
    model = normalize_realtime_string(Keyword.get(answers, :realtime_model), :realtime_model)

    derive_realtime_engine(engine, model)
  end

  defp derive_realtime_engine(engine, nil), do: engine

  defp derive_realtime_engine(engine, model) do
    case RealtimeConfig.engine_for_model(model) do
      {:ok, derived} -> agree_realtime_engine!(engine, derived, model)
      :error -> engine
    end
  end

  defp agree_realtime_engine!(nil, derived, _model), do: derived
  defp agree_realtime_engine!(engine, engine, _model), do: engine

  defp agree_realtime_engine!(engine, derived, model) do
    raise ArgumentError,
          ~s(realtime.model #{model} requires engine "#{derived}", got "#{engine}"; ) <>
            "the model selects the engine, so send the model on its own or send the engine it names"
  end

  defp commit_realtime_config(snapshot, values) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    existing = Keyword.get(fermix_core, :realtime, [])

    realtime =
      existing
      |> switch_realtime_engine(Keyword.get(values, :engine))
      |> Keyword.merge(values)
      |> RealtimeConfig.normalize()
      |> RealtimeConfig.to_keyword()

    Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :realtime, realtime))
  end

  # The one seam every door reaches: an explicit engine switch carries the keys
  # the engine owns with it. A task engine refuses the Realtime-only settings at
  # the configuration boundary, a Realtime engine refuses a Live model, and each
  # engine refuses a provider other than its own, so answering the operator's
  # switch with a validation error is the defect this exists to prevent. It
  # rewrites what they did NOT type: an answer naming one of these keys is
  # merged on top and is refused by name if it disagrees. Conversation, budget
  # and transcript choices are the owner's and survive every move.
  defp switch_realtime_engine(existing, nil), do: existing

  defp switch_realtime_engine(existing, engine) do
    if realtime_engine(existing) == engine,
      do: existing,
      else: move_realtime_engine(existing, engine)
  end

  defp move_realtime_engine(existing, "openai_live") do
    existing
    |> Keyword.drop(@realtime_only_keys)
    |> put_realtime_provider("openai_live")
    |> put_realtime_model("openai_live")
    |> put_realtime_voice("openai_live")
  end

  defp move_realtime_engine(existing, "xai_realtime") do
    existing
    |> Keyword.drop(@realtime_only_keys)
    |> put_realtime_provider("xai_realtime")
    |> put_realtime_model("xai_realtime")
    |> put_realtime_voice("xai_realtime")
  end

  # The task-engine settings go with the move: whether calls join the chat,
  # and the camera, since the Realtime engine's calls show no camera (M87,
  # M117).
  defp move_realtime_engine(existing, "openai_realtime") do
    existing
    |> Keyword.drop([:conversation, :camera_share])
    |> Keyword.put_new(:reasoning_effort, "low")
    |> put_realtime_provider("openai_realtime")
    |> put_realtime_model("openai_realtime")
    |> put_realtime_voice("openai_realtime")
  end

  # An engine name no release knows is left for `RealtimeConfig.normalize/1` to
  # refuse by name: deriving a model from a typo would answer it with a silent
  # configuration change.
  defp move_realtime_engine(existing, _engine), do: existing

  defp put_realtime_model(existing, engine) do
    if Keyword.get(existing, :model) in RealtimeConfig.valid_models(engine) do
      existing
    else
      Keyword.put(existing, :model, RealtimeConfig.default_model(engine))
    end
  end

  # The provider follows from the engine, so a move writes the new engine's.
  defp put_realtime_provider(existing, engine),
    do: Keyword.put(existing, :provider, RealtimeConfig.provider_for_engine(engine))

  # Live ships every Realtime voice plus twelve of its own, so between the OpenAI
  # engines only the return journey can strand one; Grok shares none of them.
  # A stranded voice lands on the default voice of the engine it moved to, the
  # one value that engine's catalog always opens with.
  defp put_realtime_voice(existing, engine) do
    if Keyword.get(existing, :voice) in RealtimeConfig.valid_voices(engine) do
      existing
    else
      Keyword.put(existing, :voice, RealtimeConfig.default_voice(engine))
    end
  end

  # An absent engine is the struct default, which is how a configuration written
  # before the engine axis existed reads as Realtime rather than as a switch.
  defp realtime_engine(existing) do
    case Keyword.get(existing, :engine) do
      engine when is_binary(engine) -> engine
      _absent -> %RealtimeConfig{}.engine
    end
  end

  # Computer use exposes three setup knobs: the on/off flag, the experimental
  # bound-window surface (M42 slice 5) and the window planner model (M119
  # section 08, empty for None). The sidecar binary and OS permissions are
  # prerequisites the card surfaces separately; flipping `enabled` is what
  # `ComputerUse.ready?/0` (and thus tool registration) gates on. All other fields
  # keep their config defaults until an operator hand-edits config.toml.
  #
  # Each knob is applied on its own: a save that carries only one must not drop
  # the others, and a save that carries none must leave the section alone.
  defp put_computer_use_config(snapshot, answers) do
    enabled? = normalize_realtime_bool(Keyword.get(answers, :computer_use_enabled), :enabled)

    background? =
      normalize_realtime_bool(Keyword.get(answers, :computer_use_background), :background)

    planner = Keyword.fetch(answers, :computer_use_window_planner)

    if is_nil(enabled?) and is_nil(background?) and planner == :error do
      snapshot
    else
      fermix_core = Map.get(snapshot, :fermix_core, [])

      computer_use =
        fermix_core
        |> Keyword.get(:computer_use, [])
        |> put_unless_nil(:enabled, enabled?)
        |> put_unless_nil(:background, background?)
        |> put_window_planner(planner)
        |> ComputerUseConfig.normalize()
        |> ComputerUseConfig.to_keyword()

      Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :computer_use, computer_use))
    end
  end

  # Empty is None: `ComputerUseConfig.normalize/1` reads it as nil, and
  # `to_keyword/1` then writes no key.
  defp put_window_planner(section, :error), do: section
  defp put_window_planner(section, {:ok, id}), do: Keyword.put(section, :window_planner, id)

  # Computer history (MILESTONE_32 §22.3) exposes two setup knobs: the on/off flag
  # and the app allowlist (bundle ids). The shared compux sidecar + the
  # Accessibility grant are prerequisites the card surfaces separately. Absent
  # answers leave the config untouched, so toggling enable doesn't wipe a
  # hand-edited allowlist and vice versa.
  defp put_computer_history_config(snapshot, answers) do
    enabled =
      normalize_realtime_bool(
        Keyword.get(answers, :computer_history_enabled),
        :computer_history_enabled
      )

    apps = normalize_computer_history_apps(Keyword.get(answers, :computer_history_apps))

    if is_nil(enabled) and is_nil(apps) do
      snapshot
    else
      fermix_core = Map.get(snapshot, :fermix_core, [])
      existing = Keyword.get(fermix_core, :computer_history, [])

      updated =
        existing
        |> put_unless_nil(:enabled, enabled)
        |> put_unless_nil(:apps, apps)
        |> ComputerHistoryConfig.normalize()

      Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :computer_history, updated))
    end
  end

  defp put_unless_nil(kw, _key, nil), do: kw
  defp put_unless_nil(kw, key, value), do: Keyword.put(kw, key, value)

  # The card sends the allowlist as a comma/newline-separated string of bundle ids;
  # nil (field absent) leaves the existing allowlist. An empty string clears it.
  defp normalize_computer_history_apps(nil), do: nil
  defp normalize_computer_history_apps(apps) when is_list(apps), do: apps

  defp normalize_computer_history_apps(raw) when is_binary(raw) do
    raw
    |> String.split([",", "\n"], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_review_interval_hours(nil), do: nil
  defp normalize_review_interval_hours(""), do: nil

  defp normalize_review_interval_hours(value) when is_integer(value) and value >= 0, do: value

  defp normalize_review_interval_hours(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {hours, ""} when hours >= 0 ->
        hours

      _invalid ->
        raise ArgumentError,
              "invalid review_interval_hours #{inspect(value)}; expected non-negative integer hours"
    end
  end

  defp normalize_review_interval_hours(value) do
    raise ArgumentError,
          "invalid review_interval_hours #{inspect(value)}; expected non-negative integer hours"
  end

  defp normalize_realtime_bool(nil, _key), do: nil
  defp normalize_realtime_bool("", _key), do: nil
  defp normalize_realtime_bool(value, _key) when is_boolean(value), do: value

  defp normalize_realtime_bool(value, key) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()

    cond do
      normalized in @realtime_true_values ->
        true

      normalized in @realtime_false_values ->
        false

      true ->
        raise ArgumentError, "invalid #{key} #{inspect(value)}; expected yes/no"
    end
  end

  defp normalize_realtime_bool(value, key) do
    raise ArgumentError, "invalid #{key} #{inspect(value)}; expected yes/no"
  end

  defp normalize_realtime_string(nil, _key), do: nil
  defp normalize_realtime_string("", _key), do: nil

  defp normalize_realtime_string(value, _key) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_realtime_string(value, key) do
    raise ArgumentError, "invalid #{key} #{inspect(value)}; expected non-empty string"
  end

  defp normalize_realtime_positive_int(nil, _key), do: nil
  defp normalize_realtime_positive_int("", _key), do: nil

  defp normalize_realtime_positive_int(value, _key) when is_integer(value) and value > 0,
    do: value

  defp normalize_realtime_positive_int(value, key) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {integer, ""} when integer > 0 ->
        integer

      _invalid ->
        raise ArgumentError, "invalid #{key} #{inspect(value)}; expected positive integer"
    end
  end

  defp normalize_realtime_positive_int(value, key) do
    raise ArgumentError, "invalid #{key} #{inspect(value)}; expected positive integer"
  end

  defp put_web_search_config(snapshot, answers) do
    values =
      [
        backend: normalize_web_search_backend(Keyword.get(answers, :web_search_backend)),
        tavily_api_key:
          secret_snapshot_value(:tavily_api_key, Keyword.get(answers, :tavily_api_key)),
        exa_api_key: secret_snapshot_value(:exa_api_key, Keyword.get(answers, :exa_api_key)),
        parallel_api_key:
          secret_snapshot_value(:parallel_api_key, Keyword.get(answers, :parallel_api_key)),
        brave_api_key:
          secret_snapshot_value(:brave_api_key, Keyword.get(answers, :brave_api_key)),
        perplexity_api_key:
          secret_snapshot_value(:perplexity_api_key, Keyword.get(answers, :perplexity_api_key)),
        firecrawl_api_key:
          secret_snapshot_value(:firecrawl_api_key, Keyword.get(answers, :firecrawl_api_key))
      ]
      |> reject_nil_values()

    if values == [] do
      snapshot
    else
      update_web_search_config(snapshot, values)
    end
  end

  defp normalize_web_search_backend(nil), do: nil
  defp normalize_web_search_backend(""), do: nil
  defp normalize_web_search_backend(:duckduckgo), do: :duckduckgo
  defp normalize_web_search_backend(:tavily), do: :tavily
  defp normalize_web_search_backend(:exa), do: :exa
  defp normalize_web_search_backend(:parallel), do: :parallel
  defp normalize_web_search_backend(:brave), do: :brave
  defp normalize_web_search_backend(:perplexity), do: :perplexity
  defp normalize_web_search_backend(:firecrawl), do: :firecrawl

  defp normalize_web_search_backend(value) when is_binary(value) do
    case String.trim(value) |> String.downcase() do
      "duckduckgo" -> :duckduckgo
      "tavily" -> :tavily
      "exa" -> :exa
      "parallel" -> :parallel
      "brave" -> :brave
      "perplexity" -> :perplexity
      "firecrawl" -> :firecrawl
      invalid -> raise ArgumentError, "invalid web_search_backend #{inspect(invalid)}"
    end
  end

  defp normalize_web_search_backend(value) do
    raise ArgumentError, "invalid web_search_backend #{inspect(value)}"
  end

  defp update_web_search_config(snapshot, values) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    tools = Keyword.get(fermix_core, :tools, [])

    web_search =
      tools
      |> Keyword.get(:web_search, [])
      |> Keyword.merge(values)

    Map.put(
      snapshot,
      :fermix_core,
      Keyword.put(fermix_core, :tools, Keyword.put(tools, :web_search, web_search))
    )
  end

  # `[fermix_core.tools.place_search] backend` (M72 §14.1). An absent answer
  # changes nothing; a word the section does not know raises its own sentence.
  defp put_place_search_config(snapshot, answers) do
    case Keyword.get(answers, :place_search_backend) do
      nil -> snapshot
      backend -> update_place_search_config(snapshot, backend)
    end
  end

  defp update_place_search_config(snapshot, backend) do
    values = [backend: backend] |> PlaceSearchConfig.normalize() |> PlaceSearchConfig.to_keyword()
    fermix_core = Map.get(snapshot, :fermix_core, [])
    tools = Keyword.get(fermix_core, :tools, [])
    place_search = tools |> Keyword.get(:place_search, []) |> Keyword.merge(values)

    Map.put(
      snapshot,
      :fermix_core,
      Keyword.put(fermix_core, :tools, Keyword.put(tools, :place_search, place_search))
    )
  end

  defp put_image_config(snapshot, answers) do
    values =
      [
        backend: normalize_image_backend(Keyword.get(answers, :image_backend)),
        model: normalize_image_model(Keyword.get(answers, :image_model)),
        google_api_key:
          secret_snapshot_value(:google_api_key, Keyword.get(answers, :google_api_key))
      ]
      |> reject_nil_values()

    if values == [] do
      snapshot
    else
      update_image_config(snapshot, values)
    end
  end

  defp normalize_image_backend(nil), do: nil
  defp normalize_image_backend(""), do: nil

  defp normalize_image_backend(value) when is_atom(value),
    do: normalize_image_backend(Atom.to_string(value))

  defp normalize_image_backend(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      backend when backend in ~w(openai xai google) -> backend
      invalid -> raise ArgumentError, "invalid image_backend #{inspect(invalid)}"
    end
  end

  defp normalize_image_backend(value) do
    raise ArgumentError, "invalid image_backend #{inspect(value)}"
  end

  defp normalize_image_model(nil), do: nil

  defp normalize_image_model(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp update_image_config(snapshot, values) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    tools = Keyword.get(fermix_core, :tools, [])

    generate_image =
      tools
      |> Keyword.get(:generate_image, [])
      |> Keyword.merge(values)

    Map.put(
      snapshot,
      :fermix_core,
      Keyword.put(fermix_core, :tools, Keyword.put(tools, :generate_image, generate_image))
    )
  end

  defp put_transcription_config(snapshot, answers) do
    backend = normalize_transcription_backend(Keyword.get(answers, :transcription_backend))
    current_backend = current_transcription_backend(snapshot)

    model =
      transcription_model(backend, Keyword.get(answers, :transcription_model), current_backend)

    values =
      [backend: backend, model: nilify_drop(model)]
      |> put_transcription_api_key(backend || current_backend, answers)
      |> reject_nil_values()

    commit_transcription_config(snapshot, values, model)
  end

  # `--transcription-api-key` stores the key under the CURRENTLY-SELECTED backend's
  # slot: the `--transcription-backend` answer if given, else the backend already
  # configured in the snapshot. Deepgram's slot is its only source; openai/xai
  # slots override the reused chat-provider key. Fail loud if a key is supplied
  # with no backend to route it to (Rule #12 — no silent swallow).
  defp put_transcription_api_key(values, effective_backend, answers) do
    case Keyword.get(answers, :transcription_api_key) do
      value when value in [nil, ""] ->
        values

      value ->
        {config_key, secret_key} = transcription_key_slot(effective_backend)
        Keyword.put(values, config_key, secret_snapshot_value(secret_key, value))
    end
  end

  defp transcription_key_slot("openai"), do: {:openai_api_key, :transcription_openai_api_key}
  defp transcription_key_slot("xai"), do: {:xai_api_key, :transcription_xai_api_key}
  defp transcription_key_slot("deepgram"), do: {:deepgram_api_key, :deepgram_api_key}

  defp transcription_key_slot(other) do
    raise ArgumentError,
          "--transcription-api-key needs a --transcription-backend (or an already-configured " <>
            "backend) to know which key slot to set; got #{inspect(other)}"
  end

  # The backend dictation uses, in the same table. A blank one is a choice, "the
  # same as voice notes", so it deletes the key. Any other is checked here, where
  # the answer can name the flag: the normalizer's names a config.toml that holds
  # no such value yet.
  defp put_dictation_config(snapshot, answers) do
    snapshot
    |> put_dictation_backend(Keyword.get(answers, :dictation_backend))
    |> put_dictation_api_key(Keyword.get(answers, :dictation_api_key))
  end

  defp put_dictation_backend(snapshot, nil), do: snapshot

  defp put_dictation_backend(snapshot, backend) do
    case backend |> String.trim() |> String.downcase() do
      "" -> delete_transcription_key(snapshot, :dictation_backend)
      name -> update_transcription_config(snapshot, dictation_backend: live_backend_name!(name))
    end
  end

  defp live_backend_name!(name) do
    live = for {backend, _module} <- TranscriptionRegistry.live_backends(), do: to_string(backend)

    if name in live do
      name
    else
      {others, [last]} = Enum.split(live, -1)

      raise ArgumentError,
            "--dictation-backend takes #{Enum.join(others, ", ")} or #{last}; got #{inspect(name)}"
    end
  end

  defp put_dictation_api_key(snapshot, blank) when blank in [nil, ""], do: snapshot

  defp put_dictation_api_key(snapshot, value) do
    {config_key, secret_key} =
      snapshot
      |> transcription_config()
      |> Keyword.get(:dictation_backend)
      |> dictation_key_slot()

    update_transcription_config(snapshot, [{config_key, secret_snapshot_value(secret_key, value)}])
  end

  defp dictation_key_slot(nil) do
    raise ArgumentError,
          "--dictation-api-key needs a --dictation-backend (or an already-configured one) " <>
            "to know which key slot to set"
  end

  defp dictation_key_slot(backend), do: transcription_key_slot(backend)

  # A switch to the modelless xai backend (`:drop`) actively deletes any stale
  # `model` key from the snapshot before merging, so config.toml never carries an
  # OpenAI-shaped model alongside `backend = "xai"`. Every other case only merges
  # the resolved values (a nil model is dropped, so a same-backend re-run keeps an
  # operator-pinned model).
  defp commit_transcription_config(snapshot, values, :drop) do
    snapshot
    |> delete_transcription_key(:model)
    |> maybe_update_transcription_config(values)
  end

  defp commit_transcription_config(snapshot, values, _model),
    do: maybe_update_transcription_config(snapshot, values)

  defp maybe_update_transcription_config(snapshot, []), do: snapshot

  defp maybe_update_transcription_config(snapshot, values),
    do: update_transcription_config(snapshot, values)

  defp nilify_drop(:drop), do: nil
  defp nilify_drop(model), do: model

  defp delete_transcription_key(snapshot, key) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    transcription = snapshot |> transcription_config() |> Keyword.delete(key)
    Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :transcription, transcription))
  end

  defp normalize_transcription_backend(nil), do: nil
  defp normalize_transcription_backend(""), do: nil

  defp normalize_transcription_backend(value) when is_atom(value),
    do: normalize_transcription_backend(Atom.to_string(value))

  defp normalize_transcription_backend(value) when is_binary(value) do
    backend = value |> String.trim() |> String.downcase()

    if backend in transcription_backend_names() do
      backend
    else
      raise ArgumentError, "invalid transcription_backend #{inspect(backend)}"
    end
  end

  defp normalize_transcription_backend(value) do
    raise ArgumentError, "invalid transcription_backend #{inspect(value)}"
  end

  # The accepted set is the registry's, exactly as ConfigStore parses it: a
  # backend added there becomes selectable the same day, without a second edit.
  defp transcription_backend_names do
    Enum.map(TranscriptionRegistry.backends(), fn {name, _module} -> Atom.to_string(name) end)
  end

  # `model` is a single shared key. An explicit model always wins. Otherwise, snap
  # the model to the new backend's default ONLY when the backend actually changes,
  # so a Deepgram backend never inherits the OpenAI-shaped default and 400s (M21
  # §5.4 coherence caveat), and the modelless xai backend drops the model entirely
  # (its `default_model/1` is `{:error, :modelless}`) — while a same-backend re-run
  # with no model flag leaves any operator-pinned model untouched (`nil` ⇒ dropped,
  # merge keeps it).
  defp transcription_model(_backend, model, _current) when is_binary(model) do
    case String.trim(model) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp transcription_model(nil, _model, _current), do: nil

  defp transcription_model(backend, nil, current) when is_binary(backend) do
    if backend == current do
      nil
    else
      snap_default_transcription_model(backend)
    end
  end

  defp snap_default_transcription_model(backend) do
    case TranscriptionRegistry.default_model(backend) do
      {:ok, model} -> model
      {:error, :modelless} -> :drop
      {:error, _reason} -> nil
    end
  end

  defp current_transcription_backend(snapshot),
    do: snapshot |> transcription_config() |> Keyword.get(:backend)

  defp transcription_config(snapshot),
    do: snapshot |> Map.get(:fermix_core, []) |> Keyword.get(:transcription, [])

  defp update_transcription_config(snapshot, values) do
    fermix_core = Map.get(snapshot, :fermix_core, [])

    transcription = snapshot |> transcription_config() |> Keyword.merge(values)

    Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :transcription, transcription))
  end

  defp put_whatsapp_config(snapshot, answers) do
    values =
      [
        access_token:
          secret_snapshot_value(
            :whatsapp_access_token,
            Keyword.get(answers, :whatsapp_access_token)
          ),
        phone_number_id: Keyword.get(answers, :whatsapp_phone_number_id),
        verify_token:
          secret_snapshot_value(
            :whatsapp_verify_token,
            Keyword.get(answers, :whatsapp_verify_token)
          ),
        app_secret:
          secret_snapshot_value(:whatsapp_app_secret, Keyword.get(answers, :whatsapp_app_secret))
      ]
      |> reject_blank_values()

    put_channel_config(snapshot, :whatsapp, values, :webhook)
  end

  defp put_discord_config(snapshot, answers) do
    values =
      [
        bot_token:
          secret_snapshot_value(:discord_bot_token, Keyword.get(answers, :discord_bot_token)),
        bot_user_id: Keyword.get(answers, :discord_bot_user_id)
      ]
      |> reject_blank_values()

    put_channel_config(snapshot, :discord, values, :gateway)
  end

  defp put_slack_config(snapshot, answers) do
    values =
      [
        bot_token:
          secret_snapshot_value(:slack_bot_token, Keyword.get(answers, :slack_bot_token)),
        signing_secret:
          secret_snapshot_value(
            :slack_signing_secret,
            Keyword.get(answers, :slack_signing_secret)
          ),
        app_token: secret_snapshot_value(:slack_app_token, Keyword.get(answers, :slack_app_token))
      ]
      |> reject_blank_values()

    snapshot
    |> put_channel_config(:slack, values, :webhook)
    |> put_slack_mode(slack_mode(Keyword.get(answers, :slack_mode)))
  end

  # How Slack events arrive (M75): the webhook, or Socket Mode. Choosing one is
  # a setting like the switch beside it, so unlike saving a credential it does
  # not turn the channel on.
  defp put_slack_mode(snapshot, nil), do: snapshot

  defp put_slack_mode(snapshot, mode) do
    channels = Map.get(snapshot, :fermix_channels, [])
    slack = channels |> Keyword.get(:slack, []) |> Keyword.put(:mode, mode)
    Map.put(snapshot, :fermix_channels, Keyword.put(channels, :slack, slack))
  end

  defp slack_mode(nil), do: nil
  defp slack_mode(""), do: nil
  defp slack_mode("webhook"), do: :webhook
  defp slack_mode("socket"), do: :socket

  defp slack_mode(other),
    do:
      raise(
        ArgumentError,
        ~s(invalid slack_mode #{inspect(other)}; expected "webhook" or "socket")
      )

  defp put_signal_config(snapshot, answers) do
    values =
      [
        account: Keyword.get(answers, :signal_account)
      ]
      |> reject_blank_values()

    put_channel_config(snapshot, :signal, values, :subprocess)
  end

  # The ACP surface has no credential and no owner id, so its whole setup is the
  # enable flag — unlike the other channels, an unanswered toggle must not flip
  # it on, and answering `false` must turn it off (M29 §9 item 3).
  # `[fermix_core.skill_curation] enabled` (MILESTONE_26_SKILL_CURATION §6.1):
  # declining writes `enabled = false`; accepting writes NOTHING — the default
  # is already true and tuning-free config stays out of the TOML. An absent
  # answer preserves the existing state.
  defp put_skill_curation_enabled(snapshot, answer) do
    case normalize_realtime_bool(answer, :skill_curation_enabled) do
      nil -> snapshot
      true -> delete_skill_curation_key(snapshot, :enabled)
      false -> put_skill_curation_key(snapshot, :enabled, false)
    end
  end

  defp put_skill_curation_key(snapshot, key, value) do
    fermix_core = Map.get(snapshot, :fermix_core, [])

    skill_curation =
      fermix_core |> Keyword.get(:skill_curation, []) |> Keyword.put(key, value)

    Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :skill_curation, skill_curation))
  end

  defp delete_skill_curation_key(snapshot, key) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    skill_curation = fermix_core |> Keyword.get(:skill_curation, []) |> Keyword.delete(key)
    Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :skill_curation, skill_curation))
  end

  # `[fermix_core.open_loops] enabled` (MILESTONE_78_OPEN_LOOPS §10) defaults
  # to true, so its rule is skill curation's: declining writes
  # `enabled = false`; accepting writes NOTHING (the key is removed and the
  # default applies). An absent or blank answer preserves the existing state.
  defp put_open_loops_enabled(snapshot, answer) do
    case normalize_realtime_bool(answer, :open_loops_enabled) do
      nil -> snapshot
      true -> delete_open_loops_key(snapshot, :enabled)
      false -> put_open_loops_key(snapshot, :enabled, false)
    end
  end

  defp put_open_loops_key(snapshot, key, value) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    open_loops = fermix_core |> Keyword.get(:open_loops, []) |> Keyword.put(key, value)
    Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :open_loops, open_loops))
  end

  defp delete_open_loops_key(snapshot, key) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    open_loops = fermix_core |> Keyword.get(:open_loops, []) |> Keyword.delete(key)
    Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :open_loops, open_loops))
  end

  # `[fermix_core.trace_retention] keep_all` defaults to false, so its rule is
  # open loops' mirrored: turning it on writes `keep_all = true`; turning it
  # off writes NOTHING (the key is removed and the default applies). An absent
  # or blank answer preserves the existing state. Only the settings door sends
  # it; setup asks nothing about it.
  defp put_trace_retention_keep_all(snapshot, answer) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    block = Keyword.get(fermix_core, :trace_retention, [])

    case normalize_realtime_bool(answer, :trace_retention_keep_all) do
      nil -> snapshot
      true -> put_trace_retention(snapshot, Keyword.put(block, :keep_all, true))
      false -> put_trace_retention(snapshot, Keyword.delete(block, :keep_all))
    end
  end

  defp put_trace_retention(snapshot, block) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :trace_retention, block))
  end

  defp put_acp_config(snapshot, answers) do
    case normalize_realtime_bool(Keyword.get(answers, :acp_enabled), :acp_enabled) do
      nil ->
        snapshot

      enabled? ->
        channels = Map.get(snapshot, :fermix_channels, [])
        config = channels |> Keyword.get(:acp, []) |> Keyword.put(:enabled, enabled?)

        Map.put(snapshot, :fermix_channels, Keyword.put(channels, :acp, config))
    end
  end

  # The outbound proxy (`[fermix_core.network]`, `fermix setup --proxy`). An
  # absent answer changes nothing, a blank one removes the key, and the merged
  # section is normalized the way the boot loader normalizes it, so a value the
  # daemon would refuse is refused here with the same sentence, which never
  # prints the value.
  defp put_network_config(snapshot, answers) do
    proxy = Keyword.get(answers, :proxy)
    bypass = Keyword.get(answers, :proxy_bypass)

    if is_nil(proxy) and is_nil(bypass) do
      snapshot
    else
      core = Map.get(snapshot, :fermix_core, [])

      network =
        core
        |> Keyword.get(:network, [])
        |> put_network_key(:proxy, proxy)
        |> put_network_key(:proxy_bypass, normalize_bypass_answer(bypass))
        |> Egress.normalize()

      Map.put(snapshot, :fermix_core, Keyword.put(core, :network, network))
    end
  end

  defp put_network_key(network, _key, nil), do: network
  defp put_network_key(network, key, ""), do: Keyword.delete(network, key)
  defp put_network_key(network, key, []), do: Keyword.delete(network, key)
  defp put_network_key(network, key, value), do: Keyword.put(network, key, value)

  # The flag takes one comma-separated value; the browser form hands a list.
  defp normalize_bypass_answer(nil), do: nil
  defp normalize_bypass_answer(entries) when is_list(entries), do: entries

  defp normalize_bypass_answer(value) when is_binary(value) do
    value |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  # The phone channel's five operator settings (M51 management pairing §6, and
  # M62's reach from anywhere). Each answer is one key merged into
  # `[fermix_channels.mobile]`, so the keys no pane writes (`push`, `streaming`,
  # the media bounds) survive the write, and an absent answer changes nothing. The two refusals are the sentences a pane
  # shows under the control, so they are written for the operator.
  defp put_mobile_config(snapshot, answers) do
    [
      enabled: normalize_realtime_bool(Keyword.get(answers, :mobile_enabled), :mobile_enabled),
      iroh: normalize_realtime_bool(Keyword.get(answers, :mobile_iroh), :mobile_iroh),
      port: normalize_mobile_port(Keyword.get(answers, :mobile_port)),
      bind: normalize_mobile_bind(Keyword.get(answers, :mobile_bind)),
      advertise_mdns:
        normalize_realtime_bool(
          Keyword.get(answers, :mobile_advertise_mdns),
          :mobile_advertise_mdns
        )
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Enum.reduce(snapshot, fn {key, value}, acc -> put_channel_key(acc, :mobile, key, value) end)
  end

  # The accessory link's one Phase A key (M91). An absent answer changes
  # nothing; `ConfigStore` normalizes the block, so off is written as no key.
  defp put_accessories_config(snapshot, answers) do
    case normalize_realtime_bool(Keyword.get(answers, :accessories_enabled), :accessories_enabled) do
      nil -> snapshot
      enabled? -> put_channel_key(snapshot, :accessories, :enabled, enabled?)
    end
  end

  defp normalize_mobile_port(nil), do: nil
  defp normalize_mobile_port(port) when is_integer(port) and port in 1_024..65_535, do: port

  defp normalize_mobile_port(_port),
    do: raise(ArgumentError, "Port must be a whole number between 1024 and 65535.")

  # Strict, as the settings file's own reader is: the short forms a lenient
  # parse accepts would bind an address the operator never wrote.
  defp normalize_mobile_bind(nil), do: nil

  defp normalize_mobile_bind(bind) when is_binary(bind) do
    trimmed = String.trim(bind)

    case :inet.parse_strict_address(String.to_charlist(trimmed)) do
      {:ok, _address} -> trimmed
      {:error, _reason} -> refuse_mobile_bind()
    end
  end

  defp normalize_mobile_bind(_bind), do: refuse_mobile_bind()

  defp refuse_mobile_bind,
    do: raise(ArgumentError, "Listen on must be an IP address, such as `0.0.0.0`.")

  # A real enable switch, and it runs AFTER the credential writers on purpose:
  # `put_channel_config/4` turns a channel on whenever a credential arrives, so
  # an explicit answer has to be the last word or "save my token but leave this
  # paused" would be impossible to express. An absent answer changes nothing.
  defp put_channel_enabled(snapshot, answers) do
    Enum.reduce(@channel_enable_keys, snapshot, fn {channel, answer_key}, acc ->
      case normalize_realtime_bool(Keyword.get(answers, answer_key), answer_key) do
        nil -> acc
        enabled? -> put_channel_key(acc, channel, :enabled, enabled?)
      end
    end)
  end

  defp put_channel_key(snapshot, channel, key, value) do
    channels = Map.get(snapshot, :fermix_channels, [])
    config = channels |> Keyword.get(channel, []) |> Keyword.put(key, value)

    Map.put(snapshot, :fermix_channels, Keyword.put(channels, channel, config))
  end

  defp put_channel_owner_user_ids(snapshot, answers) do
    [
      telegram: :telegram_owner_user_id,
      whatsapp: :whatsapp_owner_user_id,
      discord: :discord_owner_user_id,
      slack: :slack_owner_user_id,
      signal: :signal_owner_user_id,
      imessage: :imessage_owner_user_id
    ]
    |> Enum.reduce(snapshot, fn {channel, answer_key}, acc ->
      put_channel_owner_user_id(acc, channel, Keyword.get(answers, answer_key))
    end)
  end

  defp put_channel_owner_user_id(snapshot, _channel, nil), do: snapshot
  defp put_channel_owner_user_id(snapshot, _channel, ""), do: snapshot

  defp put_channel_owner_user_id(snapshot, channel, owner_user_id) do
    existing_channels = Map.get(snapshot, :fermix_channels, [])

    config =
      existing_channels
      |> Keyword.get(channel, [])
      |> Keyword.put(:owner_user_id, String.trim(to_string(owner_user_id)))

    Map.put(snapshot, :fermix_channels, Keyword.put(existing_channels, channel, config))
  end

  defp put_channel_config(snapshot, _channel, [], _mode), do: snapshot

  defp put_channel_config(snapshot, channel, values, mode) do
    existing_channels = Map.get(snapshot, :fermix_channels, [])

    config =
      existing_channels
      |> Keyword.get(channel, [])
      |> put_saved_channel_defaults(channel, mode)
      |> Keyword.merge(values)

    Map.put(snapshot, :fermix_channels, Keyword.put(existing_channels, channel, config))
  end

  # iMessage takes the M53 APP-5 semantics from its first release: saving its
  # settings never switches it on (only its own switch does), and its transport
  # is the registry's, so no `mode` is written. Every other channel keeps the
  # behaviour it shipped with.
  defp put_saved_channel_defaults(config, :imessage, _mode), do: config

  defp put_saved_channel_defaults(config, _channel, mode),
    do: config |> Keyword.put(:enabled, true) |> Keyword.put_new(:mode, mode)

  # The guests (M54 §10.2). The owner rides `put_channel_owner_user_ids/2` like
  # every channel's, and the account is not asked: the helper derives it when it
  # confirms the recipients. An absent guests answer changes nothing; a blank
  # one clears the list, which is how a flag or a form says "no guests".
  defp put_imessage_config(snapshot, answers) do
    values =
      [allowed_sender_ids: imessage_guests(Keyword.get(answers, :imessage_allowed_sender_ids))]
      |> reject_nil_values()

    put_channel_config(snapshot, :imessage, values, :subprocess)
  end

  defp imessage_guests(nil), do: nil
  defp imessage_guests(guests) when is_list(guests), do: guests

  defp imessage_guests(guests) when is_binary(guests),
    do: guests |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  # A store with nothing to answer is refused by `refuse_unstorable_secrets/1`
  # before this pipeline runs, so a write here either stores the value or is
  # the operator's own doing (a cancelled unlock prompt); a failure unwinds to
  # `commit_answers_or_refuse/3`, which turns it into the typed refusal.
  defp secret_snapshot_value(_key, value) when value in [nil, ""], do: nil

  defp secret_snapshot_value(key, value) when is_atom(key) and is_binary(value),
    do: write_secret_sentinel!(key, value)

  defp write_secret_sentinel!(key, value) do
    case SecretWriteLog.put(key, value) do
      :ok -> SecretWriter.current_sentinel()
      {:error, reason} -> throw({:secret_store_failed, key, reason})
    end
  end

  defp put_personalization(snapshot, answers) do
    values =
      [
        user_name: Keyword.get(answers, :user_name),
        timezone: Keyword.get(answers, :timezone),
        communication_style: Keyword.get(answers, :communication_style)
      ]
      |> reject_blank_values()

    if values == [] do
      snapshot
    else
      fermix_core = Map.get(snapshot, :fermix_core, [])
      existing = Keyword.get(fermix_core, :personalization, [])
      merged = Keyword.merge(existing, values)
      Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :personalization, merged))
    end
  end

  # The bot's NAME is identity, not a user preference: it persists to
  # `[fermix_core.agent].name` (the source of truth that seeds IDENTITY.md), even
  # though the input is collected in the personalization step. Blank leaves the
  # existing/default name untouched.
  defp put_bot_name(snapshot, answers) do
    case reject_blank_values(name: Keyword.get(answers, :bot_name)) do
      [] ->
        snapshot

      [name: name] ->
        fermix_core = Map.get(snapshot, :fermix_core, [])
        agent = Keyword.get(fermix_core, :agent, [])
        merged = Keyword.put(agent, :name, name)
        Map.put(snapshot, :fermix_core, Keyword.put(fermix_core, :agent, merged))
    end
  end

  # Every save seeds, and the first boot seeds before any save
  # (`Setup.HomeSeeder`): the seeder is per-file idempotent and never
  # overwrites, so a later save can only add back a file someone deleted.
  # Until 2026-09-27 the seed waited for readiness to gate on nothing, which
  # tied the prompt files to the last screen of setup and left every home that
  # never reached it on in-memory placeholders.
  defp seed_prompt_files(snapshot) do
    case prompt_seeder().seed(personalization_map(snapshot)) do
      {:ok, results} ->
        {:ok, results}

      {:error, reason} = error ->
        Logger.warning("setup wizard prompt seed failed: #{inspect(reason)}")
        error
    end
  end

  # `SetupSeeder` never rewrites a `USER.md` that exists, and the first boot
  # seeds one from the machine's facts, so the person's own answers would never
  # reach the file the model reads. The seed has upserted them as memory rows;
  # the rebuild renders the file from those rows.
  defp refresh_user_document(answers) do
    if Enum.any?(@personalization_keys, &answered?(answers, &1)) do
      case prompt_seeder().rebuild_user_document([]) do
        {:ok, _rendered} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "USER.md was not rebuilt after a personalization save: #{inspect(reason)}"
          )
      end
    end

    :ok
  end

  # The prompt seeder needs the resource registry and the memory repo, which a
  # test that saves a setting has no reason to run; `config/test.exs` pins a
  # stub here and the seeding tests put the real one back.
  defp prompt_seeder, do: Application.get_env(:fermix_core, :prompt_seeder, SetupSeeder)

  defp personalization_map(snapshot) do
    snapshot
    |> Map.get(:fermix_core, [])
    |> Keyword.get(:personalization, [])
    |> Enum.into(%{})
  end

  defp reject_blank_values(values) do
    Enum.reject(values, fn {_key, value} ->
      value in [nil, ""]
    end)
  end

  defp reject_nil_values(values) do
    Enum.reject(values, fn {_key, value} -> is_nil(value) end)
  end
end
