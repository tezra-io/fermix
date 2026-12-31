defmodule FermixWebWeb.SetupLive do
  use FermixWebWeb, :live_view

  alias Fermix.CLI.Doctor.Checks
  alias FermixCore.Agents.SkillRegistry
  alias FermixCore.Auth.AnthropicLogin
  alias FermixCore.Auth.ChatGPT
  alias FermixCore.Auth.ClientRejection
  alias FermixCore.Auth.OAuthProviders
  alias FermixCore.Auth.Redaction
  alias FermixCore.Auth.Store
  alias FermixCore.Auth.TokenExpiry
  alias FermixCore.Auth.XAILogin
  alias FermixCore.Capabilities.MCP.RuntimeStatus
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.ComputerHistory
  alias FermixCore.ComputerHistory.Config, as: ComputerHistoryConfig
  alias FermixCore.ComputerHistory.Gate, as: ComputerHistoryGate
  alias FermixCore.ComputerHistory.InstalledApps
  alias FermixCore.ComputerUse
  alias FermixCore.ComputerUse.SidecarInstaller
  alias FermixCore.Delivery.OwnerInbox
  alias FermixCore.Harness.SignIn, as: HarnessSignIn
  alias FermixCore.Harness.Vendors, as: HarnessVendors
  alias FermixCore.Home.Role
  alias FermixCore.IMessage
  alias FermixCore.IMessage.Control, as: IMessageControl
  alias FermixCore.Management.Lifecycle
  alias FermixCore.Management.Plugins, as: ManagementPlugins
  alias FermixCore.Management.Plugins.Connection, as: PluginConnection
  alias FermixCore.Management.Plugins.Row, as: PluginRow
  alias FermixCore.Management.Protocol, as: ManagementProtocol
  alias FermixCore.Management.Settings, as: ManagementSettings
  alias FermixCore.Management.Settings.Voice, as: VoiceSettings
  alias FermixCore.Meetings
  alias FermixCore.Meetings.BrowserInstall
  alias FermixCore.Meetings.Config, as: MeetingsConfig
  alias FermixCore.Meetings.SidecarInstaller, as: MeetbotInstaller
  alias FermixCore.Meetings.SignIn
  alias FermixCore.Memory.CompactionConfig
  alias FermixCore.Plugins.Auth, as: PluginAuth
  alias FermixCore.Plugins.Catalog, as: PluginCatalog
  alias FermixCore.Plugins.Config, as: PluginConfig
  alias FermixCore.Plugins.Dist.Installer, as: DistInstaller
  alias FermixCore.Plugins.Registry, as: PluginRegistry
  alias FermixCore.Plugins.RemoteSetup
  alias FermixCore.Plugins.Status, as: PluginStatus
  alias FermixCore.Providers.Descriptor
  alias FermixCore.Providers.ModelCatalog
  alias FermixCore.Providers.PrimaryConfig
  alias FermixCore.Providers.ReasoningEffort
  alias FermixCore.Providers.Selection
  alias FermixCore.Realtime.Config, as: RealtimeConfig
  alias FermixCore.Sandbox.Config, as: SandboxConfig
  alias FermixCore.Setup.AccessToken
  alias FermixCore.Setup.Doctor
  alias FermixCore.Setup.LiveModel
  alias FermixCore.Setup.MachineFacts
  alias FermixCore.Setup.RestartState
  alias FermixCore.Setup.Wizard
  alias FermixCore.SkillCuration.Delivery, as: SkillCurationDelivery
  alias FermixCore.Tools.Media.Registry, as: MediaRegistry
  alias FermixCore.Tools.PlaceSearch
  alias FermixCore.Transcription.Local, as: LocalTranscription
  alias FermixCore.Transcription.Local.SidecarInstaller, as: LocalSttInstaller
  alias FermixCore.Transcription.Registry, as: TranscriptionRegistry
  alias FermixWebWeb.SetupLive.Accessories
  alias FermixWebWeb.SetupLive.AlwaysOn
  alias FermixWebWeb.SetupLive.Components
  alias FermixWebWeb.SetupLive.CuesState
  alias FermixWebWeb.SetupLive.ModelSource
  alias FermixWebWeb.SetupLive.Phone
  alias FermixWebWeb.SetupLive.PhoneCalls
  alias FermixWebWeb.SetupLive.TerminalRequests

  require AnthropicLogin
  require Logger

  # Computer use is a core feature, not a plugin whose branding we receive, so its
  # card name + logo are owned here. The SVG is inlined as a data URI at compile
  # time (the same shape plugin logos render as); @external_resource recompiles
  # this module whenever the asset changes.
  @computer_use_logo_path Path.join(__DIR__, "setup_live/computer_use_logo.svg")
  @external_resource @computer_use_logo_path
  @computer_use_logo_uri "data:image/svg+xml;base64," <>
                           Base.encode64(File.read!(@computer_use_logo_path))

  @computer_history_logo_path Path.join(__DIR__, "setup_live/computer_history_logo.svg")
  @external_resource @computer_history_logo_path
  @computer_history_logo_uri "data:image/svg+xml;base64," <>
                               Base.encode64(File.read!(@computer_history_logo_path))

  @meetings_logo_path Path.join(__DIR__, "setup_live/meetings_logo.svg")
  @external_resource @meetings_logo_path
  @meetings_logo_uri "data:image/svg+xml;base64," <>
                       Base.encode64(File.read!(@meetings_logo_path))

  @tabs [
    %{id: "provider", label: "Provider", component: "provider:*", description: "Model and key"},
    %{id: "realtime", label: "Voice", component: "realtime:*", description: "Talk to Fermix"},
    %{id: "phone_calls", label: "Phone calls", component: nil, description: "Outbound calls"},
    %{id: "channels", label: "Channels", component: "channel:*", description: "Message ingress"},
    %{id: "transcription", label: "Voice notes", component: nil, description: "Speech-to-text"},
    %{id: "plugins", label: "Plugins", component: nil, description: "Integrations"},
    %{id: "search", label: "Search", component: nil, description: "Web search"},
    %{id: "media", label: "Media", component: nil, description: "Image generation"},
    %{id: "sandbox", label: "Sandbox", component: nil, description: "Execution policy"},
    %{
      id: "coding",
      label: "Coding Harnesses",
      component: nil,
      description: "Delegated coding CLIs"
    },
    %{id: "memory", label: "Memory", component: nil, description: "Recall tuning"},
    %{
      id: "personalization",
      label: "Personalization",
      component: "personalization",
      description: "User profile"
    },
    %{id: "cues", label: "Cues", component: nil, description: "Outside input"},
    %{id: "always_on", label: "Always On", component: nil, description: "Where Fermix runs"},
    %{id: "doctor", label: "Doctor", component: nil, description: "Final checks"}
  ]

  @default_plugin_auth_url_timeout_ms 300_000
  # Past the minute a server has to answer its first start (`MCP.Server`).
  @plugin_start_ms 70_000
  @reload_settings_action "Reload settings from disk"
  @settings_reloaded_message "Settings reloaded from the settings file."
  @local_installing_message "Installing speech on your computer…"
  @local_ready_message "Speech on your computer is installed and ready."
  @meetbot_installing_message "Downloading the meeting notetaker…"
  @meetbot_browser_installing_message "Downloading the browser the notetaker uses…"
  @meetbot_signin_running_message "A browser window is opening; sign the bot's Google account in there, and it closes when done."
  @meetbot_signin_done_message "The bot is signed in. Google Meet joins can use its account now."
  @meetbot_signin_cancelled_message "Sign-in was cancelled; the window closed before the account signed in."
  @meetbot_signin_timeout_message "Sign-in timed out. Open it again and complete the Google sign-in."
  # Providers the per-provider OAuth-client form supports — mirrors
  # FermixCore.Auth.OAuthProviders. Default ports: google 1455, github 1457,
  # notion 1458, x 1459, slack 1460, tesla 1461.
  @oauth_client_providers ~w(google github notion x slack tesla)
  # Derived from the descriptor registry: every provider setup field plus
  # each multi-auth-mode provider's auth_mode answer (M12 §6.2).
  @provider_restart_keys [:provider, :default_model, :reasoning_effort, :fast] ++
                           Enum.flat_map(
                             FermixCore.Providers.Descriptor.all(),
                             fn descriptor -> Enum.map(descriptor.setup_fields, & &1.key) end
                           ) ++
                           (FermixCore.Providers.Descriptor.all()
                            |> Enum.filter(&FermixCore.Providers.Descriptor.multi_auth_mode?/1)
                            |> Enum.map(&:"#{&1.id}_auth_mode"))
  @realtime_restart_keys [
    :realtime_enabled,
    :realtime_api_key,
    :realtime_engine,
    :realtime_model,
    :realtime_reasoning_effort,
    :realtime_voice,
    :realtime_max_session_minutes,
    :realtime_persist_transcripts
  ]
  @channel_restart_keys [
    :telegram_bot_token,
    :telegram_owner_user_id,
    :whatsapp_access_token,
    :whatsapp_phone_number_id,
    :whatsapp_verify_token,
    :whatsapp_app_secret,
    :whatsapp_owner_user_id,
    :discord_bot_token,
    :discord_bot_user_id,
    :discord_owner_user_id,
    :slack_mode,
    :slack_bot_token,
    :slack_signing_secret,
    :slack_app_token,
    :slack_owner_user_id,
    :signal_account,
    :signal_owner_user_id,
    :imessage_owner_user_id,
    :imessage_allowed_sender_ids,
    # The ACP listener is a supervised transport child started at boot, so
    # flipping it needs a restart before the socket appears (or disappears).
    :acp_enabled
  ]
  # `default_vendor` gates which run tool advertises AND feeds the runtime prompt
  # steer (rendered from the cached profile), so a change wants a daemon restart
  # to fully take effect. Consent (`approved`) is read live at execute time AND
  # now gates whether the harness section renders at all (design §23.4), so it is
  # restart-flagged for the same cached-profile reason.
  @harness_restart_keys [:harness_default_vendor, :harness_approved]
  # Flipping skill curation adds/removes the Scheduler child (child-absent
  # gating), so it only takes effect on a daemon restart.
  @skill_curation_restart_keys [:skill_curation_enabled]
  # `[fermix_core.meetings]` is written as a section rather than through wizard
  # answers, so these never reach `runtime_restart_answers?/1`; they are the keys
  # `Meetings.ready?/0` and `Meetings.offered?/1` read, and tool registration
  # reads the second only at boot.
  @meetings_restart_keys [
    :enabled,
    :zoom_account_id,
    :zoom_client_id,
    :zoom_client_secret,
    :zoom_ws_subscription_id
  ]

  @impl true
  def mount(params, session, socket) do
    if AccessToken.session_authorized?(setup_authorization(session)) do
      embed? = params["embed"] == "1"
      mount_authorized(socket, requested_tab(params, shown_tabs(embed?)), embed?)
    else
      {:ok, redirect(socket, to: ~p"/")}
    end
  end

  # push_patch from apply_restart sets `?tab=`; with no patch this is a no-op.
  @impl true
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  # `embed?` is the macOS app's in-app presentation (`?embed=1` on the minted
  # session url). It is decided once at mount and held in the socket for the
  # whole session: patch navigation never re-reads it, and the restart patch
  # re-states it in the url so the post-restart reload stays native.
  defp mount_authorized(socket, requested_tab, embed?) do
    report = Wizard.report()
    record = engine_record()
    active_tab = requested_tab || first_tab(record, report, embed?)

    socket =
      socket
      |> assign(:page_title, "Fermix setup")
      |> assign(:embed?, embed?)
      |> assign(:engine_record, record)
      |> assign(:always_on, AlwaysOn.initial(record))
      |> assign(:active_tab, active_tab)
      |> assign(:saved_flash, nil)
      |> assign(:doctor_result, nil)
      |> assign(:doctor_probe_pending, MapSet.new())
      |> assign(:doctor_probe_running?, false)
      |> assign(:restarting, false)
      |> assign(:restart_pending?, false)
      |> assign(:xai_auth_tasks, %{})
      |> assign(:xai_auth_url, nil)
      |> assign(:chatgpt_auth_task, nil)
      |> assign(:chatgpt_auth_url, nil)
      |> assign(:chatgpt_notice?, false)
      |> assign(:chatgpt_signing_out?, false)
      |> assign(:anthropic_importing?, false)
      |> assign(:plugin_auth_tasks, %{})
      |> assign(:plugin_auth_url, nil)
      |> assign(:plugin_install_tasks, %{})
      |> assign(:local_install, nil)
      |> assign(:meetbot_install, nil)
      |> assign(:meetbot_signin, nil)
      |> assign(:oauth_modal, nil)
      |> assign(:resource_picker, nil)
      |> assign(:computer_history_picker, nil)
      |> assign(:meetings_config_open?, false)
      |> assign(:phone, Phone.initial())
      |> assign(:accessories, Accessories.initial())
      |> Accessories.load()
      |> Accessories.watch()
      |> assign(:phone_calls, PhoneCalls.initial())
      |> PhoneCalls.load()
      |> assign(:terminal_requests, TerminalRequests.initial())
      |> TerminalRequests.on_tab(active_tab)
      |> ModelSource.init()
      |> assign_report(report)
      |> AlwaysOn.watch()
      |> AlwaysOn.on_tab(active_tab)

    {:ok, socket}
  end

  # A device-role page opens on Always On, which says whether this computer
  # reaches the server (M75 B14): the rest of the setup is the primary's.
  # Embedded in the Mac app the page has no Always On: the app's own pane is
  # the one surface there.
  defp first_tab(%{role: :device}, _report, false), do: "always_on"
  defp first_tab(_record, report, _embed?), do: next_action_tab(report)

  # Every tab the page lists: all but Always On when embedded in the Mac app.
  defp shown_tabs(true), do: Enum.reject(@tabs, &(&1.id == "always_on"))
  defp shown_tabs(false), do: @tabs

  # A pairing window this page still shows is cancelled when the page goes away
  # (the tab closed or the socket dropped).
  @impl true
  def terminate(_reason, socket), do: Phone.terminate(socket)

  defp setup_authorization(session) do
    session["setup_authorized"] || session[:setup_authorized]
  end

  @impl true
  def handle_event("select_tab", %{"tab" => tab_id}, socket) do
    active_tab =
      if tab_known?(tab_id, socket.assigns.tabs), do: tab_id, else: socket.assigns.active_tab

    {:noreply,
     socket
     |> assign_tab(active_tab)
     |> assign(:saved_flash, nil)
     |> refresh_cues_on(active_tab)
     |> AlwaysOn.on_tab(active_tab)}
  end

  def handle_event("next_step", _params, socket) do
    {:noreply,
     assign_tab(socket, adjacent_tab(socket.assigns.tabs, socket.assigns.active_tab, 1))}
  end

  def handle_event("previous_step", _params, socket) do
    {:noreply,
     assign_tab(socket, adjacent_tab(socket.assigns.tabs, socket.assigns.active_tab, -1))}
  end

  def handle_event("provider_changed", %{"provider_form" => params}, socket) do
    current = socket.assigns.provider_form
    provider = parse_provider_field(Map.get(params, "provider"), current.provider)

    form =
      if provider == current.provider do
        edited_provider_form(current, params)
      else
        # Switched provider via the cards — load that provider's saved config.
        build_provider_form(socket.assigns.report.wizard.config_snapshot, provider)
      end

    {:noreply,
     socket
     |> assign(:provider_form, form)
     |> ModelSource.sync(params)}
  end

  # The picker's Refresh: the provider's list read again for the same source.
  def handle_event("refresh_models", _params, socket),
    do: {:noreply, ModelSource.refresh(socket)}

  def handle_event("save_provider", %{"provider_form" => params} = root, socket) do
    case maybe_store_anthropic_setup_token(params) do
      :ok ->
        answers =
          []
          # :edit_provider (not :provider) — saving a provider's settings configures
          # THAT provider's block without promoting it to primary. Primary is set
          # only on initial setup (first provider) or via the "Set primary" action.
          |> maybe_put_string(:edit_provider, params["provider"])
          |> maybe_put_string(:default_model, params["default_model"])
          |> maybe_put_string(:reasoning_effort, params["reasoning_effort"])
          |> put_fast_answer(params["provider"], params["fast"])
          |> put_provider_field_answers(params)
          |> put_auth_mode_answer(params["provider"], params["auth_mode"])
          |> put_subagent_model_answer(params)

        {:noreply,
         save_answers(socket, answers, "Provider saved.", Map.get(root, "__nav"),
           restart_required?: runtime_restart_answers?(answers)
         )}

      {:error, reason} ->
        {:noreply, flash_error(socket, sign_in_failure("Anthropic", reason))}
    end
  end

  # Flip the primary flag to an already-configured provider without re-entering
  # its credentials (the "Set primary" card action).
  def handle_event("set_primary", %{"provider" => provider_string}, socket) do
    provider = parse_provider_field(provider_string, socket.assigns.provider_form.provider)
    status = Enum.find(socket.assigns.provider_statuses, &(&1.provider == provider))

    if status && status.configured? && not status.primary? do
      {:noreply,
       save_answers(
         socket,
         # Flipping primary resets the sub-agent model to "same as main": a pin
         # chosen for the old primary (e.g. a Codex model) is not meaningful for
         # the new one, and the picker is scoped to the primary's pane. "" clears
         # the [fermix_core.routing] override (Wizard.put_subagent_model).
         [provider: provider_string, subagent_model: ""],
         "Primary provider set to #{provider}.",
         nil,
         restart_required?: true
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_event("xai_login", _params, socket) do
    if xai_auth_running?(socket.assigns.xai_auth_tasks) do
      {:noreply, flash_info(socket, "Grok sign-in is already open.")}
    else
      {:noreply, with_provider_access(socket, fn -> start_xai_auth(socket) end)}
    end
  end

  def handle_event("chatgpt_login", _params, socket) do
    if socket.assigns.chatgpt_auth_task do
      {:noreply, flash_info(socket, "ChatGPT sign-in is already open.")}
    else
      {:noreply, with_provider_access(socket, fn -> start_chatgpt_auth(socket) end)}
    end
  end

  def handle_event("chatgpt_cancel", _params, socket) do
    {:noreply, cancel_chatgpt_auth(socket)}
  end

  def handle_event("chatgpt_paste", %{"callback_url" => url}, socket) when is_binary(url) do
    {:noreply, paste_chatgpt_callback(socket, String.trim(url))}
  end

  def handle_event("chatgpt_logout", _params, socket) do
    if socket.assigns.chatgpt_signing_out? do
      {:noreply, socket}
    else
      {:noreply, with_provider_access(socket, fn -> start_chatgpt_logout(socket) end)}
    end
  end

  # One read: the import itself says when there is no login to import.
  def handle_event("anthropic_import", _params, socket) do
    if socket.assigns.anthropic_importing? do
      {:noreply, socket}
    else
      {:noreply, with_provider_access(socket, fn -> start_anthropic_import(socket) end)}
    end
  end

  def handle_event("change_realtime", %{"realtime_form" => params}, socket) do
    form = edited_realtime_form(socket.assigns.realtime_form, params)
    {:noreply, assign(socket, :realtime_form, form)}
  end

  def handle_event("save_realtime", %{"realtime_form" => params} = root, socket) do
    answers =
      []
      |> maybe_put_string(:realtime_enabled, params["enabled"])
      |> maybe_put_string(:realtime_api_key, params["api_key"])
      |> realtime_model_answers(params, socket.assigns.realtime_form)
      |> maybe_put_string(:realtime_voice, params["voice"])
      |> maybe_put_string(:realtime_max_session_minutes, params["max_session_minutes"])
      |> maybe_put_string(:realtime_persist_transcripts, params["persist_transcripts"])

    {:noreply,
     save_answers(socket, answers, "Voice saved.", Map.get(root, "__nav"),
       restart_required?: runtime_restart_answers?(answers)
     )}
  end

  def handle_event("save_channels", %{"channels_form" => params} = root, socket) do
    editing = socket.assigns.channels_form.editing

    answers =
      []
      |> maybe_put_string(:telegram_bot_token, params["telegram_bot_token"])
      |> maybe_put_string(:telegram_owner_user_id, params["telegram_owner_user_id"])
      |> maybe_put_string(:whatsapp_access_token, params["whatsapp_access_token"])
      |> maybe_put_string(:whatsapp_phone_number_id, params["whatsapp_phone_number_id"])
      |> maybe_put_string(:whatsapp_verify_token, params["whatsapp_verify_token"])
      |> maybe_put_string(:whatsapp_app_secret, params["whatsapp_app_secret"])
      |> maybe_put_string(:whatsapp_owner_user_id, params["whatsapp_owner_user_id"])
      |> maybe_put_string(:discord_bot_token, params["discord_bot_token"])
      |> maybe_put_string(:discord_bot_user_id, params["discord_bot_user_id"])
      |> maybe_put_string(:discord_owner_user_id, params["discord_owner_user_id"])
      |> maybe_put_string(:slack_mode, params["slack_mode"])
      |> maybe_put_string(:slack_bot_token, params["slack_bot_token"])
      |> maybe_put_string(:slack_signing_secret, params["slack_signing_secret"])
      |> maybe_put_string(:slack_app_token, params["slack_app_token"])
      |> maybe_put_string(:slack_owner_user_id, params["slack_owner_user_id"])
      |> maybe_put_string(:signal_account, params["signal_account"])
      |> maybe_put_string(:signal_owner_user_id, params["signal_owner_user_id"])
      |> put_imessage_answers(params, imessage_available?())
      |> maybe_put_string(:acp_enabled, params["acp_enabled"])

    socket =
      save_answers(socket, answers, "Channels saved.", Map.get(root, "__nav"),
        restart_required?: runtime_restart_answers?(answers)
      )

    # assign_report rebuilds channels_form (editing -> default); keep the
    # operator on the channel they just saved.
    {:noreply, assign(socket, :channels_form, %{socket.assigns.channels_form | editing: editing})}
  end

  def handle_event("select_channel", %{"channel" => channel}, socket) do
    channel = parse_channel_field(channel, socket.assigns.channels_form.editing)
    socket = assign(socket, :channels_form, %{socket.assigns.channels_form | editing: channel})

    # The Phone card reads the phone channel only while it is the one shown.
    {:noreply, if(channel == :mobile, do: Phone.load(socket), else: socket)}
  end

  # The StackChan section's events (M91 E3): the switch, its own setter, never
  # part of the voice form's draft, and pairing and the paired robots, through
  # the `accessories.*` methods. A switch write refreshes the report and the
  # restart notice.
  def handle_event("accessories_" <> _rest = event, params, socket) do
    case Accessories.handle_event(event, params, socket) do
      {socket, nil} -> {:noreply, socket}
      {socket, _write} -> {:noreply, assign_report(socket, Wizard.report())}
    end
  end

  # The Phone calls tab's events (M94 §12), before the Phone card's, whose
  # prefix they share: its switch, its settings, a stop, the owner's word that
  # an unresolved call ended. A settings write refreshes the report, and the
  # form's save answers as every other step's does (`phone_calls_saved/3`). A
  # refused write stays on the tab, which says why.
  def handle_event("phone_calls_" <> _rest = event, params, socket) do
    case PhoneCalls.handle_event(event, params, assign(socket, :saved_flash, nil)) do
      {socket, nil} ->
        {:noreply, socket}

      {socket, _write} ->
        {:noreply, socket |> assign_report(Wizard.report()) |> phone_calls_saved(event, params)}
    end
  end

  # The Phone card's events. A settings write refreshes the report, so the card,
  # the banner and the restart notice follow it, and keeps the Phone card shown.
  def handle_event("phone_" <> _rest = event, params, socket) do
    case Phone.handle_event(event, params, socket) do
      {socket, nil} -> {:noreply, socket}
      {socket, write} -> {:noreply, refresh_after_phone_write(socket, write)}
    end
  end

  def handle_event("search_changed", %{"search_form" => params}, socket) do
    backend = normalize_search_backend(Map.get(params, "backend"))
    {:noreply, assign(socket, :search_form, %{socket.assigns.search_form | backend: backend})}
  end

  def handle_event("save_search", %{"search_form" => params} = root, socket) do
    answers =
      []
      |> maybe_put_string(:web_search_backend, params["backend"])
      |> maybe_put_string(:tavily_api_key, params["tavily_api_key"])
      |> maybe_put_string(:exa_api_key, params["exa_api_key"])
      |> maybe_put_string(:parallel_api_key, params["parallel_api_key"])
      |> maybe_put_string(:brave_api_key, params["brave_api_key"])
      |> maybe_put_string(:perplexity_api_key, params["perplexity_api_key"])
      |> maybe_put_string(:firecrawl_api_key, params["firecrawl_api_key"])

    {:noreply, save_answers(socket, answers, "Search saved.", Map.get(root, "__nav"))}
  end

  def handle_event("image_changed", %{"image_form" => params}, socket) do
    backend = normalize_image_backend(Map.get(params, "backend"))
    form = update_image_selection(socket.assigns.image_form, backend, Map.get(params, "model"))
    {:noreply, assign(socket, :image_form, form)}
  end

  def handle_event("save_image", %{"image_form" => params} = root, socket) do
    # The OpenAI/xAI key fields submit under their provider secret keys
    # (openai_api_key/xai_api_key), so put_provider_field_answers folds them
    # straight to providers.<p>.api_key — the same key those providers use for
    # chat. google_api_key is a tool-block secret, routed on its own line.
    answers =
      []
      |> maybe_put_string(:image_backend, params["backend"])
      |> maybe_put_string(:image_model, params["model"])
      |> maybe_put_string(:google_api_key, params["google_api_key"])
      |> put_provider_field_answers(params)

    {:noreply,
     save_answers(socket, answers, "Media saved.", Map.get(root, "__nav"),
       restart_required?: runtime_restart_answers?(answers)
     )}
  end

  def handle_event("transcription_changed", %{"transcription_form" => params}, socket) do
    form = socket.assigns.transcription_form
    previous = form.backend
    backend = normalize_transcription_backend(Map.get(params, "backend"))

    refusal =
      local_switch_refusal(backend, previous, form.local_offer) ||
        local_switch_refusal(
          params["dictation_backend"],
          form.dictation_backend,
          form.local_offer
        )

    if is_binary(refusal) do
      {:noreply, flash_error(socket, refusal)}
    else
      selected =
        form
        |> update_transcription_selection(backend, Map.get(params, "model"))
        |> put_dictation_selection(params["dictation_backend"])

      {:noreply,
       socket
       |> assign(:transcription_form, selected)
       |> maybe_install_local_stt(local_chosen?(form), local_chosen?(selected))}
    end
  end

  def handle_event("save_transcription", %{"transcription_form" => params} = root, socket) do
    form = socket.assigns.transcription_form

    refusal =
      local_switch_refusal(params["backend"], form.backend, form.local_offer) ||
        local_switch_refusal(
          params["dictation_backend"],
          form.dictation_backend,
          form.local_offer
        )

    if is_binary(refusal) do
      {:noreply, flash_error(socket, refusal)}
    else
      # The single `api_key` field carries the selected backend's transcription key;
      # the wizard routes it to that backend's slot (openai/xai override the reused
      # chat key, deepgram is its only source). `model` is snapped to the selected
      # backend's default by the wizard when no explicit model rides along, so a
      # backend switch never leaves an OpenAI-shaped model on Deepgram (xai is
      # modelless and sends none).
      answers =
        []
        |> maybe_put_string(:transcription_backend, params["backend"])
        |> maybe_put_string(:transcription_model, params["model"])
        |> maybe_put_string(:transcription_api_key, params["api_key"])
        |> put_dictation_backend(params)
        |> maybe_put_string(:dictation_api_key, params["dictation_api_key"])

      # Backends read [fermix_core.transcription] per call, so no daemon restart.
      {:noreply, save_answers(socket, answers, "Transcription saved.", Map.get(root, "__nav"))}
    end
  end

  # Text and toggle values are always written (a cleared `announce_message` means
  # "use the built-in consent line", so blank is a real value here); the Zoom
  # secret is written only when the operator typed one, so an untouched password
  # field keeps the stored credential.
  def handle_event("save_meetings", %{"meetings_form" => params} = root, socket) do
    form = socket.assigns.meetings_form

    refusal =
      local_switch_refusal(
        params["transcription_backend"],
        form.transcription_backend,
        form.local_offer
      )

    if is_binary(refusal) do
      {:noreply, flash_error(socket, refusal)}
    else
      changes =
        [
          enabled: checked?(params["enabled"]),
          bot_name: safe_string(params["bot_name"]),
          announce: checked?(params["announce"]),
          announce_message: safe_string(params["announce_message"]),
          zoom_account_id: safe_string(params["zoom_account_id"]),
          zoom_client_id: safe_string(params["zoom_client_id"]),
          zoom_ws_subscription_id: safe_string(params["zoom_ws_subscription_id"])
        ]
        |> put_meetings_backend(params)
        |> maybe_put_string(:zoom_client_secret, params["zoom_client_secret"])

      {:noreply, save_meetings(socket, changes, Map.get(root, "__nav"))}
    end
  end

  # `set_oauth_provider/2` rebuilds the provider block from `opts` alone, so a
  # key left out is erased: every stored value the form does not render
  # (`redirect_uri`) or leaves blank (`region`) is carried through explicitly.
  def handle_event(
        "save_oauth_client",
        %{"provider" => provider, "oauth_client_form" => params},
        socket
      )
      when provider in @oauth_client_providers do
    current = current_oauth_provider(socket, provider)

    opts = [
      client_id: present_or(params["client_id"], Keyword.get(current, :client_id)),
      client_secret: present_or(params["client_secret"], Keyword.get(current, :client_secret)),
      redirect_port:
        parse_int(
          params["redirect_port"],
          Keyword.get(current, :redirect_port, oauth_default_port(provider))
        ),
      region: present_or(params["region"], Keyword.get(current, :region)),
      redirect_uri: Keyword.get(current, :redirect_uri)
    ]

    result = PluginConfig.set_oauth_provider(provider, opts)
    message = "#{oauth_display_name(provider)} OAuth client saved."
    {:noreply, save_oauth_client_result(result, socket, provider, message)}
  end

  # An unknown name is a not-yet-installed catalog plugin: pull it from the
  # plugin repo first (§11 install → enable), async so the page stays live.
  # Computer use is special-cased: it registers no tools, so it never enters the
  # plugin registry — enabling it means "ensure the sidecar binary, flip the
  # feature flag", not the generic install→register→enable path.
  # Computer-history is enabled through its app-picker modal (open_computer_history_apps),
  # never this generic handler — enabling it with no allowlist would be refused.
  def handle_event("plugin_enable", %{"name" => name}, socket) do
    if computer_use_plugin?(name) do
      {:noreply, enable_computer_use(socket)}
    else
      {:noreply, enable_registry_plugin(socket, name)}
    end
  end

  def handle_event("plugin_disable", %{"name" => name}, socket) do
    cond do
      computer_use_plugin?(name) -> {:noreply, set_computer_use_feature(socket, false)}
      computer_history_feature?(name) -> {:noreply, set_computer_history_feature(socket, false)}
      true -> {:noreply, disable_registry_plugin(socket, name)}
    end
  end

  # Raise the macOS Screen Recording + Accessibility prompts up front (registering the
  # sidecar bundle first) so the app appears in System Settings at enable time instead
  # of on the model's first screenshot. Re-probes after so the pane reflects reality.
  def handle_event("computer_use_grant", _params, socket) do
    {:noreply, request_computer_use_permissions(socket)}
  end

  # The iMessage helper's two grants (M54 §10.3), the `computer_use_grant` door
  # for a helper of its own. Each waits on a person, so it runs off the
  # LiveView process and reports when it lands.
  def handle_event("imessage_grant", %{"service" => service}, socket)
      when service in ["full_disk_access", "automation"] do
    grant = imessage_grant_impl()
    atom = String.to_existing_atom(service)

    {:noreply, start_async(socket, :imessage_grant, fn -> grant.(atom) end)}
  end

  # The recipient confirmation: the helper shows its own dialog naming every
  # handle in the saved settings.
  def handle_event("imessage_policy_confirm", _params, socket) do
    {:noreply, start_async(socket, :imessage_policy_confirm, imessage_confirm_impl())}
  end

  # Computer-history's Accessibility grant (MILESTONE_32 §22.3) — the shared compux
  # driver, so the same TCC identity as computer-use.
  def handle_event("computer_history_grant", _params, socket) do
    {:noreply, request_computer_history_permissions(socket)}
  end

  # The app-allowlist picker (§22.7): Enable / Edit apps opens a modal listing the
  # host's installed apps; the operator checks the ones to record. Filter and toggles
  # are server-driven so the checked set survives searching. Save persists the selected
  # bundle ids and enables the feature in one act — an empty selection cannot be saved
  # (the Save button is disabled), since consent to capture nothing is not consent.
  def handle_event("open_computer_history_apps", _params, socket) do
    {:noreply, open_computer_history_picker(socket)}
  end

  def handle_event("computer_history_apps_filter", %{"q" => query}, socket) do
    {:noreply, update_computer_history_picker(socket, &%{&1 | query: query})}
  end

  def handle_event("toggle_computer_history_app", %{"bundle" => bundle}, socket) do
    {:noreply, update_computer_history_picker(socket, &toggle_picker_app(&1, bundle))}
  end

  def handle_event("close_computer_history_picker", _params, socket) do
    {:noreply, assign(socket, :computer_history_picker, nil)}
  end

  def handle_event("save_computer_history_apps", _params, socket) do
    {:noreply, save_computer_history_picker(socket)}
  end

  # The Meeting Notetaker config panel opens from the card's Configure button and
  # holds everything the removed Meetings tab did (the same mechanism the
  # computer-history app picker uses).
  def handle_event("open_meetings_config", _params, socket) do
    # A notetaker that is enabled but whose pinned sidecar is not on disk — a
    # fresh enable, or a version bump that stranded an older install — finishes
    # installing here. Otherwise sign-in stays disabled with no way forward once
    # the install-on-enable transition has already passed.
    socket = assign(socket, :meetings_config_open?, true)
    {:noreply, maybe_install_meetbot(socket, socket.assigns.meetings_form.enabled)}
  end

  def handle_event("close_meetings_config", _params, socket) do
    {:noreply, assign(socket, :meetings_config_open?, false)}
  end

  # Meeting notetaker (M21 Phase 3) toggle. Both paths route through `save_meetings/3`,
  # which installs the meetbot sidecar on enable and asks for a restart (the tools are
  # boot-seeded). Only the `enabled` flag changes here; the rest of the config is
  # edited in the config panel.
  def handle_event("enable_meetings", _params, socket) do
    {:noreply, save_meetings(socket, [enabled: true], nil)}
  end

  # Opens the meetbot's headed browser so the operator signs the bot's Google
  # account in. A no-op while one is already running or if the sidecar isn't
  # installed yet (the button is disabled in that case — this is belt). On an
  # Always On server, which has no screen and cannot run Google Meet (M97
  # D24), no browser opens: the banner says Google Meet's sentence.
  def handle_event("meetbot_signin", _params, socket) do
    cond do
      installing?(socket.assigns.meetbot_signin) ->
        {:noreply, socket}

      meet_here() != :ok ->
        {:noreply, assign(socket, :meetbot_signin, failed(Meetings.meet_unavailable_sentence()))}

      not MeetbotInstaller.installed?() ->
        {:noreply, socket}

      true ->
        {:noreply, with_provider_access(socket, fn -> start_meetbot_signin(socket) end)}
    end
  end

  def handle_event("disable_meetings", _params, socket) do
    {:noreply, save_meetings(socket, [enabled: false], nil)}
  end

  # The §4.4 Connect-time collection: the needs_config card form posts the
  # plugin's missing required manifest config entries.
  def handle_event(
        "save_plugin_config",
        %{"name" => name, "plugin_config_form" => params},
        socket
      ) do
    case save_plugin_settings(name, params) do
      :ok ->
        {:noreply, refresh_report(socket, "Plugin configuration saved.")}

      {:error, reason} ->
        {:noreply, save_refused(socket, reason)}
    end
  end

  # A `kind: :boolean` manifest entry is a switch on the card, not a field in
  # that form: the click carries the word it stores, so it applies at once. The
  # card keeps the switch afterwards, since "off" is an answer the operator can
  # give again.
  def handle_event(
        "set_plugin_switch",
        %{"name" => name, "key" => key, "value" => value},
        socket
      )
      when value in ["true", "false"] do
    case PluginConfig.set_plugin_setting(name, key, value) do
      {:ok, _snapshot} ->
        {:noreply, refresh_report(socket, "Plugin configuration saved.")}

      {:error, reason} ->
        {:noreply, save_refused(socket, reason)}
    end
  end

  # Connect is a plugin's OAuth sign-in (an api_key plugin's secret form posts
  # `set_plugin_secret`), so it passes the role gate first.
  def handle_event("plugin_connect", %{"name" => name}, socket) do
    {:noreply, with_provider_access(socket, fn -> connect_plugin(socket, name) end)}
  end

  # api_key plugins (M16): the card's secret form posts the keychained credential
  # (Discord bot token, AgentMail key). It is set, not redirected like OAuth.
  def handle_event(
        "set_plugin_secret",
        %{"name" => name, "plugin_secret_form" => %{"value" => value}},
        socket
      ) do
    case PluginConfig.set_plugin_secret(name, value) do
      {:ok, _snapshot} ->
        {:noreply, refresh_report(socket, "Plugin connected.")}

      {:error, reason} ->
        {:noreply, flash_error(socket, "Save failed: #{Redaction.format(reason)}")}
    end
  end

  def handle_event("plugin_disconnect", %{"name" => name}, socket) do
    case disconnect_plugin(name) do
      :ok ->
        {:noreply, refresh_report(socket, "Plugin disconnected.")}

      {:error, {:device_role, sentence}} ->
        {:noreply, flash_error(socket, sentence)}

      {:error, reason} ->
        {:noreply, flash_error(socket, "Disconnect failed: #{Redaction.format(reason)}")}
    end
  end

  # The app's own check, which reaches the plugin's provider and starts a
  # stopped helper again: it can take its whole budget, so it runs off the page.
  def handle_event("plugin_check", %{"name" => name}, socket) do
    check = fn -> plugin_check_impl().(name) end

    {:noreply,
     with_provider_access(socket, fn ->
       socket
       |> flash_info("Checking the plugin…")
       |> start_async({:plugin_check, name}, check)
     end)}
  end

  # Open the OAuth-client modal on the credentials step (Connect on an
  # unconfigured provider, or Edit on a configured one — both land on :creds).
  def handle_event("open_oauth_modal", %{"provider" => provider}, socket)
      when provider in @oauth_client_providers do
    {:noreply, assign(socket, :oauth_modal, %{provider: provider, step: :creds})}
  end

  def handle_event("close_oauth_modal", _params, socket) do
    {:noreply, assign(socket, :oauth_modal, nil)}
  end

  # The M27 §7.5 step between "credential stored" and "ready": the operator picks
  # the access profile and the ONE resource the plugin will be scoped to.
  # Discovery is a network round trip, so it runs async and the picker opens on
  # its pending step — the pane never blocks on a hosted service.
  def handle_event("open_resource_picker", %{"name" => name}, socket) do
    case PluginRegistry.find(name) do
      {:ok, plugin} -> {:noreply, open_resource_picker(socket, plugin)}
      :error -> {:noreply, flash_error(socket, "Plugin not found: #{name}")}
      {:error, reason} -> {:noreply, flash_error(socket, Redaction.format(reason))}
    end
  end

  def handle_event("close_resource_picker", _params, socket) do
    {:noreply, assign(socket, :resource_picker, nil)}
  end

  # Selecting a non-default profile is a deliberate act, never a side effect of
  # picking a workspace: the card states what the profile widens before the
  # operator can commit it (§8.1).
  def handle_event("pick_access_profile", %{"profile" => profile}, socket) do
    {:noreply, put_picker_profile(socket, profile)}
  end

  def handle_event("select_workspace", %{"id" => id, "label" => label}, socket) do
    {:noreply, commit_workspace(socket, id, label)}
  end

  def handle_event("save_memory", %{"memory_form" => params} = root, socket) do
    answers =
      []
      |> maybe_put_string(:compaction_threshold, params["compaction_threshold"])
      |> maybe_put_string(:review_interval_hours, params["review_interval_hours"])

    {:noreply, save_answers(socket, answers, "Memory saved.", Map.get(root, "__nav"))}
  end

  def handle_event("save_sandbox", %{"sandbox_form" => params} = root, socket) do
    current = socket.assigns.sandbox_form
    mode = parse_sandbox_mode(Map.get(params, "mode"), current.mode)
    profile = parse_sandbox_profile(Map.get(params, "profile"), current.profile)
    env_allow = parse_env_allow(Map.get(params, "env_allow", ""))

    result = Wizard.set_sandbox_overrides(mode, profile, env_allow)

    {:noreply,
     save_result(result, socket, "Sandbox saved.", Map.get(root, "__nav"),
       restart_required?: true
     )}
  end

  def handle_event("save_personalization", %{"personalization_form" => params} = root, socket) do
    answers =
      []
      |> maybe_put_string(:bot_name, params["bot_name"])
      |> maybe_put_string(:user_name, params["user_name"])
      |> maybe_put_string(:timezone, params["timezone"])
      |> maybe_put_string(:communication_style, params["communication_style"])
      |> maybe_put_skill_curation_enabled(params)

    {:noreply,
     save_answers(socket, answers, "Personalization saved.", Map.get(root, "__nav"),
       restart_required?: runtime_restart_answers?(answers)
     )}
  end

  # The Coding Agents tab: consent (`approved`) + the default-vendor selector,
  # both routed through the same `[fermix_core.harness]` wizard reducers the
  # personalization card used before this tab existed.
  def handle_event("save_coding", %{"coding_form" => params} = root, socket) do
    answers =
      []
      |> maybe_put_harness_vendor(params)
      |> maybe_put_harness_approved(params)

    {:noreply,
     save_answers(socket, answers, "Coding harnesses saved.", Map.get(root, "__nav"),
       restart_required?: runtime_restart_answers?(answers)
     )}
  end

  # The switch below it for a terminal's Claude Code (M61, D10), its own setter.
  def handle_event("terminal_requests_" <> _rest = event, params, socket),
    do: {:noreply, TerminalRequests.handle_event(event, params, socket)}

  # The Always On tab (Always On setup §8.1).
  def handle_event("always_on_" <> _rest = event, params, socket),
    do: {:noreply, AlwaysOn.handle_event(event, params, socket)}

  # The Cues tab (M60 §15): `CuesState` turns each `cues_*` event into a
  # change and says what follows.
  def handle_event("cues_" <> action, params, socket) do
    result = CuesState.handle(action, params, socket.assigns.cues, cues_opts())
    {:noreply, socket |> apply_cues(result) |> cues_advance(action, result, params)}
  end

  # The one action offered while the settings file has changed outside this
  # VM. It re-reads the file, applies it, and re-records the baseline, which
  # is what clears the refusal; an unreadable file is never offered it,
  # because the reload runs the parse that just failed.
  def handle_event("reload_settings", _params, socket) do
    case ManagementSettings.reload() do
      {:ok, _report} -> {:noreply, refresh_report(socket, @settings_reloaded_message)}
      {:error, reason} -> {:noreply, reload_refused(socket, reason)}
    end
  end

  def handle_event("run_doctor", _params, socket) do
    if socket.assigns.doctor_probe_running? do
      {:noreply, socket}
    else
      {:noreply, start_doctor_probe(socket)}
    end
  end

  # Only where something brings Fermix back once it stops: the Mac app's
  # engine, Fermix's own systemd unit, a `fermix service` install
  # (`Lifecycle.restarts_itself?/0`, the one predicate a move's review reads).
  # Never while a phone call is in progress, which the stop would hang up
  # with no outcome (M94 §12).
  def handle_event("apply_restart", _params, socket) do
    case PhoneCalls.restart_hold() do
      :ok -> apply_restart(socket)
      {:error, sentence} -> {:noreply, flash_error(socket, sentence)}
    end
  end

  # The post-restart reload re-mounts from this url, so an embedded session
  # must carry `embed=1` forward or it would reconnect in browser presentation.
  defp restart_patch_params(socket) do
    params = [tab: socket.assigns.active_tab]

    if socket.assigns.embed?, do: params ++ [embed: 1], else: params
  end

  @impl true
  def handle_info({:xai_auth_url, url}, socket) do
    Process.send_after(self(), {:clear_xai_auth_url, url}, plugin_auth_url_timeout_ms())

    {:noreply,
     socket
     |> assign(:xai_auth_url, url)
     |> flash_info("Opening Grok sign-in.")
     |> push_event("xai-auth-open", %{url: url})}
  end

  def handle_info({:clear_xai_auth_url, url}, socket) do
    {:noreply, maybe_clear_xai_auth_url(socket, url)}
  end

  def handle_info({:chatgpt_auth_url, url}, socket) do
    {:noreply, show_chatgpt_auth_url(socket, url)}
  end

  def handle_info({:plugin_auth_url, name, url}, socket) do
    auth_url = %{name: name, display_name: plugin_display_name(name), url: url}
    Process.send_after(self(), {:clear_plugin_auth_url, name, url}, plugin_auth_url_timeout_ms())

    {:noreply,
     socket
     |> assign(:plugin_auth_url, auth_url)
     |> flash_info("Opening #{auth_url.display_name} sign-in.")
     |> push_event("plugin-auth-open", %{url: url})}
  end

  def handle_info({:clear_plugin_auth_url, name, url}, socket) do
    {:noreply, maybe_clear_plugin_auth_url(socket, name, url)}
  end

  def handle_info({:local_install_progress, event}, socket) do
    {:noreply, assign(socket, :local_install, installing(local_progress_message(event)))}
  end

  def handle_info({ref, result}, socket) when is_reference(ref) do
    {:noreply, finish_task(socket, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, socket) do
    {:noreply, fail_task(socket, ref, reason)}
  end

  def handle_info({phone_read, _gen} = message, socket)
      when phone_read in [:phone_poll, :phone_reach],
      do: {:noreply, Phone.handle_info(message, socket)}

  # The Phone calls section reads its state again while a call is in progress.
  def handle_info({:phone_calls_poll, _ref} = message, socket),
    do: {:noreply, PhoneCalls.handle_info(message, socket)}

  # The StackChan section follows the accessory watcher: a change notice, the
  # watcher ending, or the time to look for it again.
  def handle_info({:accessories_changed, _version} = message, socket),
    do: {:noreply, Accessories.handle_info(message, socket)}

  def handle_info({:accessories_watch, _ref, :process, _pid, _reason} = message, socket),
    do: {:noreply, Accessories.handle_info(message, socket)}

  def handle_info({:accessories_watch, :retry} = message, socket),
    do: {:noreply, Accessories.handle_info(message, socket)}

  # Always On changed (`Home.StatusWatch`): the tab, when it is open, reads
  # it again.
  def handle_info(:home_status_changed, socket),
    do: {:noreply, AlwaysOn.on_tab(socket, socket.assigns.active_tab)}

  # The watch went away, or the time to look for it again came.
  def handle_info({:always_on_watch, _ref, :process, _pid, _reason} = message, socket),
    do: {:noreply, AlwaysOn.handle_info(message, socket)}

  def handle_info({:always_on_watch, :retry} = message, socket),
    do: {:noreply, AlwaysOn.handle_info(message, socket)}

  def handle_info(:perform_restart, socket) do
    # Only an engine something brings back (gated in apply_restart): exit
    # non-zero so it is relaunched — launchd KeepAlive on any exit, systemd
    # Restart=on-failure on non-zero. The LiveView reconnects once it is back.
    restart_stop().()
    {:noreply, socket}
  end

  defp apply_restart(socket) do
    if restarts_itself?() do
      Process.send_after(self(), :perform_restart, 600)
      # Stamp the current tab into the URL so the post-restart reconnect lands
      # here instead of next_action_tab bouncing the operator to a partial tab.
      # push_patch keeps this process alive so :perform_restart still fires.
      {:noreply,
       socket
       |> assign(:restarting, true)
       |> push_patch(to: ~p"/setup?#{restart_patch_params(socket)}")}
    else
      {:noreply,
       flash_error(
         socket,
         "Nothing to restart from here; no OS-supervised Fermix service is running this process. " <>
           "In dev, stop and re-run `mix fermix.dev`; an installed service restarts itself from this button."
       )}
    end
  end

  defp restarts_itself?,
    do: Application.get_env(:fermix_web, :restarts_itself, &Lifecycle.restarts_itself?/0).()

  defp restart_stop, do: Application.get_env(:fermix_web, :restart_stop, fn -> System.stop(1) end)

  @impl true
  def handle_async({:always_on, _what} = key, result, socket),
    do: {:noreply, AlwaysOn.handle_async(key, result, socket)}

  # A save refused for an outside edit asks for the reload that the banner has.
  def handle_async(:terminal_requests, result, socket),
    do: {:noreply, result |> TerminalRequests.handle_async(socket) |> assign_config_banner()}

  def handle_async({:model_source, _source} = key, result, socket),
    do: {:noreply, ModelSource.handle_async(key, result, socket)}

  def handle_async(:doctor_provider_probe, {:ok, result}, socket) do
    {:noreply, finish_doctor_provider_probe(socket, result)}
  end

  def handle_async(:doctor_provider_probe, {:exit, reason}, socket) do
    result = {:error, {:network, reason}}
    {:noreply, finish_doctor_provider_probe(socket, result)}
  end

  def handle_async({:doctor_channel_probe, channel}, {:ok, result}, socket) do
    {:noreply, finish_doctor_channel_probe(socket, channel, result)}
  end

  def handle_async({:doctor_channel_probe, channel}, {:exit, reason}, socket) do
    result = failed_channel_probe(socket, channel, reason)
    {:noreply, finish_doctor_channel_probe(socket, channel, result)}
  end

  def handle_async(:imessage_grant, {:ok, result}, socket),
    do: {:noreply, on_imessage_card(socket, &imessage_grant_flash(&1, result))}

  def handle_async(:imessage_grant, {:exit, reason}, socket),
    do: {:noreply, on_imessage_card(socket, &imessage_grant_flash(&1, {:error, reason}))}

  def handle_async(:imessage_policy_confirm, {:ok, result}, socket),
    do: {:noreply, on_imessage_card(socket, &imessage_confirm_flash(&1, result))}

  def handle_async(:imessage_policy_confirm, {:exit, reason}, socket),
    do: {:noreply, on_imessage_card(socket, &imessage_confirm_flash(&1, {:error, reason}))}

  def handle_async({:plugin_check, _name}, {:ok, result}, socket),
    do: {:noreply, finish_plugin_check(socket, result)}

  def handle_async({:plugin_check, name}, {:exit, reason}, socket) do
    Logger.error("setup: the check of plugin #{name} crashed: #{Redaction.format(reason)}")

    {:noreply,
     finish_plugin_check(socket, {:error, "The check did not finish. See the daemon log."})}
  end

  # One that never ended its start in all that time is left as it reads: the
  # next save, check or page load looks again.
  def handle_async({:plugin_start, _name}, {:ok, :settled}, socket),
    do: {:noreply, read_plugins_again(socket)}

  def handle_async({:plugin_start, _name}, {:ok, :connecting}, socket), do: {:noreply, socket}

  def handle_async({:plugin_start, name}, {:exit, reason}, socket) do
    Logger.error("setup: waiting for plugin #{name} crashed: #{Redaction.format(reason)}")
    {:noreply, socket}
  end

  def handle_async({:resource_discovery, name}, {:ok, result}, socket) do
    {:noreply, finish_resource_discovery(socket, name, result)}
  end

  def handle_async({:resource_discovery, name}, {:exit, reason}, socket) do
    {:noreply, finish_resource_discovery(socket, name, {:error, reason})}
  end

  def handle_async({:resource_selection, name}, {:ok, result}, socket) do
    {:noreply, finish_workspace_selection(socket, name, result)}
  end

  def handle_async({:resource_selection, name}, {:exit, reason}, socket) do
    {:noreply, finish_workspace_selection(socket, name, {:error, reason})}
  end

  # Re-read only the readiness line: rebuilding the whole report here would
  # throw away the backend the operator just picked but has not saved yet.
  def handle_async(:local_install, {:ok, :ok}, socket) do
    form = %{
      socket.assigns.transcription_form
      | local_state: LocalTranscription.configured?(local_transcription_opts())
    }

    {:noreply,
     socket
     |> assign(:local_install, done(@local_ready_message))
     |> assign(:transcription_form, form)}
  end

  def handle_async(:local_install, {:ok, {:error, reason}}, socket) do
    {:noreply, assign(socket, :local_install, failed(local_install_error(reason)))}
  end

  def handle_async(:local_install, {:exit, reason}, socket) do
    {:noreply, assign(socket, :local_install, failed(local_install_error(reason)))}
  end

  # The binary is on disk; the notetaker also needs its matching browser, so the
  # same flow chains straight into the browser install (one banner, one path).
  def handle_async(:meetbot_install, {:ok, {:ok, _path}}, socket) do
    form = %{socket.assigns.meetings_form | sidecar_installed?: MeetbotInstaller.installed?()}

    {:noreply, socket |> assign(:meetings_form, form) |> continue_meetbot_setup()}
  end

  def handle_async(:meetbot_install, {:ok, {:error, reason}}, socket) do
    {:noreply, assign(socket, :meetbot_install, failed(meetbot_install_error(reason)))}
  end

  def handle_async(:meetbot_install, {:exit, reason}, socket) do
    {:noreply, assign(socket, :meetbot_install, failed(meetbot_install_error(reason)))}
  end

  def handle_async(:meetbot_browser, {:ok, {:ok, _outcome}}, socket) do
    form = %{
      socket.assigns.meetings_form
      | browser_installed?: MeetbotInstaller.browser_installed?()
    }

    # Done: the transient banner clears; the Meet readiness pill is the truth now.
    {:noreply, socket |> assign(:meetbot_install, nil) |> assign(:meetings_form, form)}
  end

  def handle_async(:meetbot_browser, {:ok, {:error, reason}}, socket) do
    {:noreply, assign(socket, :meetbot_install, failed(meetbot_browser_error(reason)))}
  end

  def handle_async(:meetbot_browser, {:exit, reason}, socket) do
    {:noreply, assign(socket, :meetbot_install, failed(meetbot_browser_error(reason)))}
  end

  def handle_async(:meetbot_signin, {:ok, {:ok, :signed_in}}, socket) do
    # The flow returning :signed_in IS the truth (it wrote the marker itself);
    # reflect it without re-reading, so the readiness pill flips immediately.
    form = %{socket.assigns.meetings_form | signed_in?: true}

    {:noreply,
     socket
     |> assign(:meetbot_signin, done(@meetbot_signin_done_message))
     |> assign(:meetings_form, form)}
  end

  def handle_async(:meetbot_signin, {:ok, {:error, reason}}, socket) do
    {:noreply, assign(socket, :meetbot_signin, failed(meetbot_signin_error(reason)))}
  end

  def handle_async(:meetbot_signin, {:exit, reason}, socket) do
    {:noreply, assign(socket, :meetbot_signin, failed(meetbot_signin_error(reason)))}
  end

  def handle_async(:chatgpt_logout, {:ok, result}, socket) do
    {:noreply, finish_chatgpt_logout(socket, result)}
  end

  def handle_async(:chatgpt_logout, {:exit, reason}, socket) do
    {:noreply, finish_chatgpt_logout(socket, {:error, reason})}
  end

  def handle_async(:anthropic_import, {:ok, result}, socket) do
    {:noreply, socket |> assign(:anthropic_importing?, false) |> connect_anthropic(result)}
  end

  # Only the exception's name reaches the log: a crash reason's stack can hold
  # the arguments of the call it stopped in, and those can be the login.
  def handle_async(:anthropic_import, {:exit, reason}, socket) do
    Logger.error("setup: the Claude Code import stopped: #{exit_kind(reason)}")

    {:noreply,
     socket
     |> assign(:anthropic_importing?, false)
     |> flash_error(
       "The Claude Code import stopped before it answered, so nothing was imported. " <>
         "See the daemon log."
     )}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.config_banner banner={@config_banner} />
    <Components.page
      active_tab={@active_tab}
      embed?={@embed?}
      channels_form={@channels_form}
      phone={@phone}
      accessories={@accessories}
      phone_calls={@phone_calls}
      terminal_requests={@terminal_requests}
      doctor_result={@doctor_result}
      memory_form={@memory_form}
      personalization_form={@personalization_form}
      harness_setup={@harness_setup}
      xai_auth={@xai_auth}
      xai_auth_running?={xai_auth_running?(@xai_auth_tasks)}
      xai_auth_url={@xai_auth_url}
      chatgpt_auth={
        chatgpt_auth_view(
          @chatgpt_auth,
          @chatgpt_auth_task,
          @chatgpt_auth_url,
          @chatgpt_notice?,
          @chatgpt_signing_out?
        )
      }
      anthropic_auth={Map.put(@anthropic_auth, :importing?, @anthropic_importing?)}
      anthropic_import_available?={@anthropic_import_available?}
      doctor_probe_running?={@doctor_probe_running?}
      provider_form={@provider_form}
      provider_models={@provider_models}
      live_models={@live_models}
      model_refresh?={@model_refresh?}
      provider_statuses={@provider_statuses}
      plugin_auth_url={@plugin_auth_url}
      plugin_summary={@plugin_summary}
      oauth_modal={@oauth_modal}
      resource_picker={@resource_picker}
      computer_history_picker={@computer_history_picker}
      installing_plugins={plugin_install_names(@plugin_install_tasks)}
      realtime_form={@realtime_form}
      report={@report}
      restart_pending?={@restart_pending?}
      restarting={@restarting or AlwaysOn.restarting?(@always_on)}
      sandbox_form={@sandbox_form}
      search_form={@search_form}
      image_form={@image_form}
      transcription_form={@transcription_form}
      local_install={@local_install}
      meetings_form={@meetings_form}
      meetbot_install={@meetbot_install}
      meetbot_signin={@meetbot_signin}
      meetings_config_open?={@meetings_config_open?}
      saved_flash={@saved_flash}
      skill_summary={@skill_summary}
      tabs={@tabs}
      tool_summary={@tool_summary}
      cues={@cues}
      always_on={@always_on}
      device_notice={AlwaysOn.device_notice(@engine_record)}
      unavailable_tabs={AlwaysOn.primary_tabs(@engine_record, @tabs)}
      unavailable_sentence={unavailable_sentence(@engine_record)}
    />
    """
  end

  defp unavailable_sentence(%{role: :device} = record), do: AlwaysOn.unavailable_sentence(record)
  defp unavailable_sentence(_record), do: nil

  # One banner, one action (M34 native setup §15.1). The state is the daemon's
  # and is re-read here rather than remembered: this is the render every save
  # ends at, so a refusal raised by another door shows up on the next one.
  attr :banner, :map, default: nil

  defp config_banner(assigns) do
    ~H"""
    <div
      :if={@banner}
      class="border-b border-warning/40 bg-warning/10 px-4 py-3 text-sm text-warning"
      role="alert"
    >
      <div class="mx-auto flex max-w-6xl items-center gap-2">
        <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
        <span>{@banner.message}</span>
        <button
          :if={@banner.action}
          type="button"
          class="btn btn-warning btn-xs ml-auto"
          phx-click="reload_settings"
        >
          {@banner.action}
        </button>
      </div>
    </div>
    """
  end

  defp assign_report(socket, report),
    do: assign_report(socket, report, build_provider_form(report.wizard.config_snapshot))

  # `provider_form` is the form the page shows afterwards: one built from these
  # settings, or the one in progress a sign-in finished under.
  defp assign_report(socket, report, provider_form) do
    snapshot = report.wizard.config_snapshot

    socket
    |> assign(:report, report)
    |> assign(:tabs, shown_tabs(socket.assigns.embed?))
    |> assign_config_banner()
    |> assign(:provider_form, provider_form)
    |> ModelSource.sync()
    |> assign(:provider_statuses, build_provider_statuses(snapshot))
    |> assign(:xai_auth, xai_auth_summary())
    |> assign(:chatgpt_auth, ChatGPT.summary())
    |> assign(:anthropic_auth, anthropic_auth_summary())
    |> assign(:anthropic_import_available?, anthropic_import_available?(snapshot))
    |> assign(:realtime_form, build_realtime_form(snapshot))
    |> assign(:channels_form, build_channels_form(snapshot))
    |> assign(:search_form, build_search_form(snapshot))
    |> assign(:image_form, build_image_form(snapshot))
    |> assign(:transcription_form, build_transcription_form(snapshot))
    |> assign(:meetings_form, build_meetings_form(snapshot))
    |> assign(:sandbox_form, build_sandbox_form(snapshot))
    |> assign(:memory_form, build_memory_form(snapshot))
    |> assign(:personalization_form, build_personalization_form(snapshot))
    |> assign(:harness_setup, build_harness_setup(snapshot))
    |> assign(:tool_summary, tool_summary())
    |> assign(:skill_summary, skill_summary())
    |> assign_plugins(snapshot)
    |> assign(:cues, build_cues(snapshot))
  end

  # --- cues (M60 §15) ---

  # Built with every report, so a save in any tab leaves it current.
  defp build_cues(snapshot), do: CuesState.build(snapshot, cues_opts())

  # Opening the tab re-reads what the daemon reports (the door, source rows);
  # leaving it drops a value shown once, so it is not kept off screen.
  defp refresh_cues_on(socket, "cues"),
    do: assign(socket, :cues, build_cues(socket.assigns.report.wizard.config_snapshot))

  defp refresh_cues_on(socket, _tab),
    do: assign(socket, :cues, %{socket.assigns.cues | reveal: nil})

  # The settings' Save & next moves on once the save went through, as every
  # other step's does; a refused save stays on the tab.
  defp cues_advance(socket, "save_settings", {:saved, _message, _opts}, params),
    do: maybe_advance(socket, Map.get(params, "__nav"))

  defp cues_advance(socket, _action, _result, _params), do: socket

  # The Phone calls form's save says it saved and, on Save & next, moves on.
  # The switch is its own setter: the tab says what it did.
  defp phone_calls_saved(socket, "phone_calls_save", params),
    do: socket |> flash_info("Phone calls saved.") |> maybe_advance(Map.get(params, "__nav"))

  defp phone_calls_saved(socket, _event, _params), do: socket

  defp apply_cues(socket, {:edit, cues}), do: assign(socket, :cues, cues)
  defp apply_cues(socket, :refresh), do: refresh_cues_on(socket, "cues")

  # A save re-reads the report (so the section, and any sentinel the change
  # wrote, come from the daemon), then shows a value meant to be seen once. A
  # save that went through while a step after it did not (a new webhook whose
  # URL could not be made) says so in the error tone.
  defp apply_cues(socket, {:saved, message, opts}) do
    restart? = Keyword.get(opts, :restart?, false)

    socket
    |> assign(:restart_pending?, socket.assigns.restart_pending? or restart?)
    |> refresh_report(message, restart_required?: restart?)
    |> cues_flash_tone(Keyword.get(opts, :tone, :info), message)
    |> put_cues_reveal(Keyword.get(opts, :reveal))
  end

  # A refused save is said in the banner and, while the source editor is open,
  # inside it beside Save, where the owner is looking.
  defp apply_cues(socket, {:error, reason, cues}),
    do: socket |> assign(:cues, editor_refusal(cues, reason)) |> save_refused(reason)

  defp editor_refusal(%{source_editor: %{} = editor} = cues, reason),
    do: %{cues | source_editor: %{editor | refusal: format_config_error(reason)}}

  defp editor_refusal(cues, _reason), do: cues

  defp cues_flash_tone(socket, :info, _message), do: socket

  defp cues_flash_tone(socket, :error, message),
    do: socket |> assign_config_banner() |> flash_error(message)

  defp put_cues_reveal(socket, nil), do: socket

  # A step that failed after the save carries its refusal, said in the words
  # every other refused save on this page uses.
  defp put_cues_reveal(%{assigns: %{cues: cues}} = socket, %{reason: reason} = reveal)
       when is_map(cues) do
    reveal = reveal |> Map.delete(:reason) |> Map.put(:sentence, format_config_error(reason))
    assign(socket, :cues, %{cues | reveal: reveal})
  end

  defp put_cues_reveal(%{assigns: %{cues: cues}} = socket, reveal) when is_map(cues),
    do: assign(socket, :cues, %{cues | reveal: reveal})

  # The tab's seams for a LiveView test (`:repo`, `:door`, `:now`,
  # `:mandate_opts`); production reads the daemon's own.
  defp cues_opts, do: Application.get_env(:fermix_web, :cues_pane_opts, [])

  defp assign_config_banner(socket),
    do: assign(socket, :config_banner, config_banner_state(RestartState.config_state()))

  defp config_banner_state(:clear), do: nil

  defp config_banner_state({:external_change, sections}),
    do: %{message: external_change_message(sections), action: @reload_settings_action}

  # An unreadable file is the other state and never offers the reload: the
  # reload re-runs the read that failed, so the button would be a loop.
  defp config_banner_state({:config_unreadable, sentence}),
    do: %{message: sentence, action: nil}

  # After a Phone card write: the card, the banner and the restart notice follow
  # the new settings, and the Phone card stays the one shown.
  defp refresh_after_phone_write(socket, write) do
    editing = socket.assigns.channels_form.editing
    restart? = get_in(write, ["restart", "required"]) == true
    socket = assign_report(socket, Wizard.report())

    socket
    |> assign(:channels_form, %{socket.assigns.channels_form | editing: editing})
    |> assign(:restart_pending?, socket.assigns.restart_pending? or restart?)
  end

  defp save_answers(socket, answers, message, nav, opts \\ []) do
    socket.assigns.report.wizard
    |> Wizard.save_answers(answers, PhoneCalls.wizard_opts())
    |> save_result(socket, message, nav, opts)
  end

  defp save_result({:ok, report}, socket, message, nav, opts) do
    restart_required? = Keyword.get(opts, :restart_required?, false)

    socket
    |> assign_report(report)
    |> assign(:restart_pending?, socket.assigns.restart_pending? or restart_required?)
    |> flash_info(message, restart_required?: restart_required?)
    |> maybe_advance(nav)
  end

  defp save_result({:error, reason}, socket, _message, _nav, _opts) do
    save_refused(socket, reason)
  end

  defp save_config_result({:ok, _snapshot}, socket, message), do: refresh_report(socket, message)

  defp save_config_result({:error, reason}, socket, _message) do
    save_refused(socket, reason)
  end

  # save_oauth_client's own {:ok}/{:error} handling, kept out of the shared
  # save_config_result/3: on success advance the open modal to its sign-in
  # confirmation step (modal stays open); on failure leave it on :creds.
  defp save_oauth_client_result({:ok, _snapshot} = result, socket, provider, message) do
    socket
    |> assign(:oauth_modal, %{provider: provider, step: :signin})
    |> then(&save_config_result(result, &1, message))
  end

  defp save_oauth_client_result({:error, _reason} = result, socket, _provider, message) do
    save_config_result(result, socket, message)
  end

  defp format_config_error({:missing_oauth_client_field, provider, :client_id})
       when provider in @oauth_client_providers do
    "#{oauth_display_name(provider)} OAuth Client ID is required."
  end

  defp format_config_error({:missing_oauth_client_field, provider, :client_secret})
       when provider in @oauth_client_providers do
    "#{oauth_display_name(provider)} OAuth Client secret is required."
  end

  # A regional provider's region is the token-exchange audience and the API
  # host, so it is chosen before connecting and never defaulted.
  defp format_config_error({:missing_oauth_region, provider})
       when provider in @oauth_client_providers do
    "Choose the account's region for the #{oauth_display_name(provider)} sign-in client."
  end

  defp format_config_error({:invalid_oauth_region, provider, region})
       when provider in @oauth_client_providers and is_binary(region) do
    "#{oauth_display_name(provider)} has no region named #{region}."
  end

  defp format_config_error({:unknown_config_key, key}),
    do: "#{key} is not a config key this plugin declares."

  defp format_config_error({:blank_config_value, key}), do: "#{key} requires a value."

  defp format_config_error({:invalid_config_value, key, :boolean}),
    do: "#{key} is a switch: send true or false."

  # The two refusals the shared write tails raise. Both sentences are the
  # daemon's: the external-change one is read from the error catalog both
  # doors render from, and an unreadable file carries the parser's own.
  defp format_config_error({:external_change, sections}),
    do: "#{external_change_message(sections)} #{@reload_settings_action}, then save again."

  defp format_config_error({:config_unreadable, sentence}), do: sentence

  # A save that could not store a credential (design §7.4). The sentence is the
  # daemon's; before this the value was dropped with a log line and the save
  # reported success, so the operator saw a stored key and the runtime had none.
  defp format_config_error({:secret_store_failed, _key, sentence}) when is_binary(sentence),
    do: sentence

  # A credential a phone call in progress reads (M94 §12): nothing was saved,
  # in the hold's own sentence.
  defp format_config_error({:credential_held, _key, sentence}) when is_binary(sentence),
    do: sentence

  # A cue setting the config refused, with its own sentence (M60 §15).
  defp format_config_error({:invalid, sentence}) when is_binary(sentence), do: sentence

  defp format_config_error(reason), do: Redaction.format(reason)

  defp external_change_message(sections) do
    sentence = Map.fetch!(ManagementProtocol.error_messages(), :external_change)

    "#{sentence} Changed sections: #{Enum.join(sections, ", ")}."
  end

  defp save_refused(socket, reason) do
    socket
    |> assign_config_banner()
    |> flash_error("Save failed: #{format_config_error(reason)}")
  end

  defp reload_refused(socket, reason) do
    socket
    |> assign_config_banner()
    |> flash_error("Reload failed: #{format_config_error(reason)}")
  end

  # One commit per key — the form carries only the missing required entries,
  # typically one (e.g. a vault path). Any failure halts and surfaces loud.
  defp save_plugin_settings(name, params) when is_map(params) do
    Enum.reduce_while(params, :ok, fn {key, value}, :ok ->
      case PluginConfig.set_plugin_setting(name, key, value) do
        {:ok, _snapshot} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp oauth_display_name(provider), do: OAuthProviders.display_name(provider)

  defp oauth_default_port("google"), do: 1455
  defp oauth_default_port("github"), do: 1457
  defp oauth_default_port("notion"), do: 1458
  defp oauth_default_port("x"), do: 1459
  defp oauth_default_port("slack"), do: 1460
  defp oauth_default_port("tesla"), do: 1461

  defp refresh_report(socket, message, opts \\ []) do
    Wizard.report()
    |> then(&assign_report(socket, &1))
    |> flash_info(message, opts)
  end

  defp flash_info(socket, message, opts \\ []) do
    assign(socket, :saved_flash, %{
      kind: :info,
      message: message,
      restart_required?: Keyword.get(opts, :restart_required?, false)
    })
  end

  defp flash_error(socket, message),
    do: assign(socket, :saved_flash, %{kind: :error, message: message})

  # The one role gate (`FermixCore.Home.Role.admit/1`) every action that reaches
  # a provider, its session or its token passes first: a device-role engine's
  # token file is a retired copy of the primary's (M75 D5).
  defp admit_provider_action, do: Role.admit(engine_record())

  # The role this engine booted in, as every role decision on the page reads
  # it. `:engine_role` in this app's environment is a 0-arity reader of the
  # record; a test stands in.
  defp engine_record, do: Application.get_env(:fermix_web, :engine_role, &Role.recorded/0).()

  defp with_provider_access(socket, action) when is_function(action, 0) do
    case admit_provider_action() do
      :ok -> action.()
      {:error, {:device_role, sentence}} -> flash_error(socket, sentence)
    end
  end

  defp runtime_restart_answers?(answers) do
    restart_keys =
      @provider_restart_keys ++
        @realtime_restart_keys ++
        @channel_restart_keys ++
        @harness_restart_keys ++
        @skill_curation_restart_keys

    Enum.any?(answers, fn {key, _value} -> key in restart_keys end)
  end

  defp start_doctor_probe(socket) do
    opts = doctor_probe_opts()
    channels = Doctor.channel_probe_specs()
    pending = doctor_probe_pending(channels)

    socket
    |> assign(:doctor_result, running_doctor_result(channels))
    |> assign(:doctor_probe_pending, pending)
    |> assign(:doctor_probe_running?, true)
    |> start_provider_probe(opts)
    |> start_channel_probes(channels, opts)
  end

  # The probe calls the provider, so a device-role engine answers it with the
  # refusal in the probe's own result row.
  defp start_provider_probe(socket, opts) do
    case admit_provider_action() do
      :ok -> start_async(socket, :doctor_provider_probe, fn -> Doctor.probe_active(opts) end)
      {:error, refusal} -> finish_doctor_provider_probe(socket, {:error, refusal})
    end
  end

  defp doctor_probe_opts do
    Application.get_env(:fermix_web, :doctor_probe_opts, [])
  end

  defp doctor_probe_pending(channels) do
    channel_keys = Enum.map(channels, &{:channel, &1.config_key})
    MapSet.new([:provider | channel_keys])
  end

  defp running_doctor_result(channels) do
    %{
      provider: :running,
      channels: Enum.map(channels, &running_channel_probe/1),
      auth_tokens: auth_tokens_result(),
      computer_use: computer_use_permissions_result()
    }
  end

  # Computer-use OS-permission state — same definition as the CLI `fermix doctor`
  # `computer use` check (FermixCore.Setup.Doctor.computer_use_permissions/0). Only
  # the enabled+installed case spawns the sidecar to probe; off/uninstalled resolve
  # cheaply, so this stays on the synchronous up-front path like the token check.
  defp computer_use_permissions_result do
    case computer_use_permissions_impl().() do
      {:ok, %{state: :disabled}} ->
        %{status: :ok, grant?: false, detail: "Off. Computer use is disabled."}

      {:ok, %{state: :not_installed}} ->
        %{status: :warn, grant?: false, detail: "Enabled, but the helper isn't installed yet."}

      {:ok, %{state: :probed} = probe} ->
        computer_use_probe_detail(probe)

      {:error, reason} ->
        %{
          status: :error,
          grant?: false,
          detail: "Couldn't probe the helper: #{Redaction.format(reason)}"
        }
    end
  end

  # Injectable so a LiveView test names the probe it means and spawns no helper.
  defp computer_use_permissions_impl do
    Application.get_env(
      :fermix_web,
      :computer_use_permissions_impl,
      &Doctor.computer_use_permissions/0
    )
  end

  # On Linux nothing is granted: the two booleans say whether this session's pixel
  # route serves screenshots, and the pointer and keys. The card draws the doctor's
  # Linux rows under its sentence (the rows the Linux app's pane shows), and the
  # sentence names the row below that says why, as the doctor's own `computer use`
  # row does; no grant is offered, and no `fermix` command is asked for.
  defp computer_use_probe_detail(%{platform: "linux"} = probe) do
    %{
      status: linux_status(probe),
      grant?: false,
      detail: linux_detail(probe),
      rows: Checks.linux_computer_use_rows({:ok, probe})
    }
  end

  # `grant?` drives the "Grant macOS permissions" button — offered only on macOS when
  # a grant is actually missing (the prompt is a no-op elsewhere).
  defp computer_use_probe_detail(%{screen_capture: true, input_control: true}) do
    %{status: :ok, grant?: false, detail: "Screen capture and input control are granted."}
  end

  defp computer_use_probe_detail(%{screen_capture: true, input_control: false} = probe) do
    %{
      status: :warn,
      grant?: macos_probe?(probe),
      detail:
        "Input control isn't granted; clicks and keystrokes are silently dropped. " <>
          "On macOS, grant Accessibility in System Settings → Privacy & Security."
    }
  end

  defp computer_use_probe_detail(%{screen_capture: false} = probe) do
    %{
      status: :warn,
      grant?: macos_probe?(probe),
      detail:
        "Screen capture isn't granted. On macOS, grant Screen Recording in " <>
          "System Settings → Privacy & Security."
    }
  end

  defp macos_probe?(%{platform: "macos"}), do: true
  defp macos_probe?(_probe), do: false

  defp linux_status(%{screen_capture: true, input_control: true}), do: :ok
  defp linux_status(_missing), do: :warn

  # Off X11 only GNOME's desktop portal serves both halves.
  defp linux_detail(%{screen_capture: true, input_control: true, display_server: "x11"}),
    do: "Screen capture and input control go through this session's X server."

  defp linux_detail(%{screen_capture: true, input_control: true}) do
    "Screen capture and input control go through GNOME's desktop portal, which asks on " <>
      "first use."
  end

  defp linux_detail(probe), do: "#{linux_missing(probe)}: #{linux_why(probe)}"

  defp linux_missing(%{screen_capture: false, input_control: false}),
    do: "Screen capture and input control are not available"

  defp linux_missing(%{screen_capture: false}), do: "Screen capture is not available"
  defp linux_missing(%{input_control: false}), do: "Input control is not available"

  @controls_still_work "Controls still work wherever the accessibility bus answers."

  defp linux_why(%{pixel_route: %{route: "none"}}) do
    "this session has no pixel route, and the pixel route row below says why. " <>
      @controls_still_work
  end

  # On Wayland a point comes only from a screenshot, so a stored no leaves nothing
  # to aim at; keys and the verbs on a control still act.
  defp linux_why(
         %{
           pixel_route: %{route: "portal"},
           portal: %{screenshot_permission: "no"},
           screen_capture: false
         } = probe
       ) do
    "the desktop keeps a \"no\" for Fermix's screenshots, so nothing can be aimed by point " <>
      "until the command in the portal screenshot row below resets it. " <> still_work(probe)
  end

  defp linux_why(%{display_server: "x11", screen_capture: true}) do
    "the X11 pixel route needs XTEST and the keyboard map, and the x11 pixels row below " <>
      "says what this session has. " <> @controls_still_work
  end

  defp linux_why(%{display_server: "x11"}),
    do: "the x11 pixels row below says why. " <> @controls_still_work

  defp linux_why(_probe), do: "the rows below say why. " <> @controls_still_work

  defp still_work(%{input_control: true}),
    do: "Keys and typing still work, and controls wherever the accessibility bus answers."

  defp still_work(%{input_control: false}), do: @controls_still_work

  # The token-freshness check is offline and instant, so it resolves up front
  # alongside the running provider/channel probes rather than going through the
  # async flow. Same definition of "stale" as the per-provider badge and the CLI
  # `fermix doctor` (FermixCore.Setup.Doctor.stale_token_profiles/0).
  defp auth_tokens_result do
    case Doctor.stale_token_profiles() do
      {:ok, []} ->
        %{status: :ok, detail: "All stored tokens are fresh."}

      {:ok, names} ->
        %{status: :warn, detail: "Reconnect needed: #{Enum.join(names, ", ")}"}

      {:error, reason} ->
        %{status: :error, detail: "Couldn't read the auth store: #{Redaction.format(reason)}"}
    end
  end

  defp running_channel_probe(%{config_key: key, name: name}) do
    %{channel: key, name: name, status: :running, detail: "Probe running..."}
  end

  defp start_channel_probes(socket, channels, opts) do
    Enum.reduce(channels, socket, fn channel, acc ->
      name = {:doctor_channel_probe, channel.config_key}
      start_async(acc, name, fn -> Doctor.probe_channel(channel, opts) end)
    end)
  end

  defp finish_doctor_provider_probe(socket, result) do
    socket
    |> put_doctor_provider_result(result)
    |> mark_doctor_probe_done(:provider)
  end

  defp finish_doctor_channel_probe(socket, channel, result) do
    socket
    |> put_doctor_channel_result(channel, result)
    |> mark_doctor_probe_done({:channel, channel})
  end

  defp put_doctor_provider_result(socket, result) do
    doctor_result = socket.assigns.doctor_result || %{provider: nil, channels: nil}
    assign(socket, :doctor_result, Map.put(doctor_result, :provider, result))
  end

  defp put_doctor_channel_result(socket, channel, result) do
    doctor_result = socket.assigns.doctor_result || %{provider: nil, channels: []}
    channels = Enum.map(doctor_result.channels || [], &replace_channel_probe(&1, channel, result))
    assign(socket, :doctor_result, Map.put(doctor_result, :channels, channels))
  end

  defp replace_channel_probe(%{channel: channel}, channel, result), do: result
  defp replace_channel_probe(probe, _channel, _result), do: probe

  defp mark_doctor_probe_done(socket, key) do
    pending = MapSet.delete(socket.assigns.doctor_probe_pending, key)

    socket
    |> assign(:doctor_probe_pending, pending)
    |> assign(:doctor_probe_running?, MapSet.size(pending) > 0)
  end

  defp failed_channel_probe(socket, channel, reason) do
    %{
      channel: channel,
      name: channel_probe_name(socket, channel),
      status: :error,
      detail: "probe failed: #{Redaction.format(reason)}"
    }
  end

  defp channel_probe_name(socket, channel) do
    socket.assigns.doctor_result
    |> Map.get(:channels, [])
    |> Enum.find(%{name: Atom.to_string(channel)}, &(&1.channel == channel))
    |> Map.fetch!(:name)
  end

  defp maybe_advance(socket, "next") do
    assign_tab(socket, adjacent_tab(socket.assigns.tabs, socket.assigns.active_tab, 1))
  end

  defp maybe_advance(socket, _nav), do: socket

  # Every move to another tab. The Provider pane shown afresh asks for its
  # model list when that list's source is one the page has not read.
  defp assign_tab(socket, tab) do
    previous = socket.assigns.active_tab

    socket
    |> assign(:active_tab, tab)
    |> ModelSource.shown(previous)
    |> TerminalRequests.on_tab(tab)
  end

  defp edited_provider_form(current, params) do
    %{
      provider: current.provider,
      default_model: present_or(Map.get(params, "default_model"), current.default_model),
      # "" (same as main) is a meaningful selection — keep it, don't fall back.
      subagent_model: Map.get(params, "subagent_model", current.subagent_model),
      reasoning_effort:
        parse_effort_field(Map.get(params, "reasoning_effort"), current.reasoning_effort),
      fast: parse_fast_field(Map.get(params, "fast"), current.fast),
      auth_mode: parse_auth_mode_field(Map.get(params, "auth_mode"), current.auth_mode),
      generation: current.generation,
      # Carry the plain setup fields (e.g. Ollama's base_url) across an in-place
      # edit; without this the re-render drops them and the input blanks out,
      # risking a saved value being wiped on the next submit (M12 §6.2).
      field_values: edited_field_values(current, params)
    }
  end

  # The Fast mode switch posts "true" or "false" (a hidden "false" sits before
  # the checkbox), and only for a provider that has one; any other provider
  # never sends the answer, so the wizard never sees fast for it.
  defp put_fast_answer(answers, provider, value) when value in ["true", "false"] do
    if fast_provider?(provider), do: Keyword.put(answers, :fast, value), else: answers
  end

  defp put_fast_answer(answers, _provider, _value), do: answers

  defp fast_provider?(provider) when is_binary(provider) do
    Enum.any?(Descriptor.all(), &(Atom.to_string(&1.id) == provider and :fast in &1.config_keys))
  end

  defp fast_provider?(_provider), do: false

  defp parse_fast_field("true", _current), do: true
  defp parse_fast_field("false", _current), do: false
  defp parse_fast_field(_value, current), do: current

  defp edited_field_values(current, params) do
    Map.new(current.field_values || %{}, fn {key, prior} ->
      {key, present_or(Map.get(params, Atom.to_string(key)), prior)}
    end)
  end

  defp build_provider_form(snapshot),
    do: build_provider_form(snapshot, current_provider(snapshot))

  defp machine_timezone do
    case MachineFacts.timezone() do
      {:ok, zone} -> zone
      :error -> ""
    end
  end

  defp build_provider_form(snapshot, provider) do
    provider_block = provider_block(snapshot, provider)

    %{
      provider: provider,
      default_model: ModelCatalog.effective_model(provider, provider_block),
      subagent_model: routing_subagent_model(snapshot),
      reasoning_effort: Keyword.get(provider_block, :reasoning_effort, default_effort(provider)),
      fast: Keyword.get(provider_block, :fast, false),
      auth_mode: Keyword.get(provider_block, :auth_mode, :api_key),
      field_values: plain_field_values(provider, provider_block),
      # Names this build of the form; the key field's id carries it, so a form
      # built again from the saved settings gets a new, empty key field.
      generation: System.unique_integer([:positive, :monotonic])
    }
  end

  # Saved values (or descriptor defaults) for the provider's non-secret
  # setup fields — e.g. Ollama's base_url (M12 §6.2).
  defp plain_field_values(provider, provider_block) do
    for field <- Descriptor.fetch!(provider).setup_fields, not field.secret?, into: %{} do
      {field.key, Keyword.get(provider_block, field.config_key) || field.default}
    end
  end

  # nil = "same as main model"; lives in [fermix_core.routing], not the provider
  # block (docs/design/SUBAGENT_MODEL_SELECTION.md §7c).
  defp routing_subagent_model(snapshot) do
    snapshot
    |> get_fermix_core(:routing)
    |> Keyword.get(:subagent_model)
  end

  defp build_provider_statuses(snapshot) do
    primary = current_provider(snapshot)

    Enum.map(ModelCatalog.providers(), fn provider ->
      block = provider_block(snapshot, provider)

      %{
        provider: provider,
        configured?: Selection.configured?(provider, block),
        primary?: provider == primary,
        model: ModelCatalog.effective_model(provider, block)
      }
    end)
  end

  # Anthropic has no `:none` (its floor is `:low`); its API default is high, so
  # the form pre-selects high. Other providers default to :none (omit the field).
  defp default_effort(:anthropic), do: :high
  defp default_effort(_provider), do: :none

  # The model names its engine, so the two travel together and the pane never
  # sends a pair the configuration would refuse. Reasoning effort is a
  # Realtime-only session setting: the browser posts the effort select it last
  # rendered, which under a Live model belongs to the engine the operator just
  # left, so it is sent only when the chosen model is a Realtime one.
  defp realtime_model_answers(answers, params, form) do
    model = realtime_model_or(params["model"], form.model)
    {:ok, engine} = RealtimeConfig.engine_for_model(model)

    answers
    |> maybe_put_string(:realtime_engine, engine)
    |> maybe_put_string(:realtime_model, model)
    |> realtime_effort_answer(engine, params)
  end

  defp realtime_effort_answer(answers, "openai_realtime", params),
    do: maybe_put_string(answers, :realtime_reasoning_effort, params["reasoning_effort"])

  defp realtime_effort_answer(answers, _task_engine, _params), do: answers

  defp build_realtime_form(snapshot) do
    config = snapshot |> get_fermix_core(:realtime) |> RealtimeConfig.normalize()

    %{
      enabled: config.enabled?,
      models: realtime_model_options(),
      reasoning_efforts: RealtimeConfig.valid_reasoning_efforts(),
      max_session_minutes: config.max_session_minutes,
      persist_transcripts: config.persist_transcripts?,
      api_keys_set: %{
        "openai" => provider_api_key_set?(snapshot, :openai),
        "xai" => provider_api_key_set?(snapshot, :xai)
      }
    }
    |> Map.merge(realtime_model_scope(config.model, config.voice, config.reasoning_effort))
  end

  # `phx-change` posts every input the pane rendered, so the operator's unsaved
  # edits travel back as typed and only the model-scoped fields are re-derived.
  defp edited_realtime_form(form, params) do
    model = realtime_model_or(params["model"], form.model)

    form
    |> Map.merge(%{
      enabled: Map.get(params, "enabled", to_string(form.enabled)) == "true",
      persist_transcripts:
        Map.get(params, "persist_transcripts", to_string(form.persist_transcripts)) == "true",
      max_session_minutes: Map.get(params, "max_session_minutes", form.max_session_minutes)
    })
    |> Map.merge(
      realtime_model_scope(
        model,
        params["voice"],
        Map.get(params, "reasoning_effort", form.reasoning_effort)
      )
    )
  end

  # The model is the one voice choice the pane offers, so it is the axis
  # everything else hangs off: the engine it belongs to, the provider whose key
  # it dials with, the voices that engine speaks, and whether reasoning effort
  # is a setting at all. One derivation serves the saved config and an unsaved
  # pick, so what the pane offers before a save is exactly what the save seam
  # keeps.
  defp realtime_model_scope(model, voice, effort) do
    {:ok, engine} = RealtimeConfig.engine_for_model(model)
    voices = RealtimeConfig.valid_voices(engine)

    %{
      engine: engine,
      provider: RealtimeConfig.provider_for_engine(engine),
      # `hands_off_tasks?/1` reads the one field; asking Config keeps the
      # engines' names out of this module.
      hands_off_tasks?: RealtimeConfig.hands_off_tasks?(%RealtimeConfig{engine: engine}),
      model: model,
      voice: if(voice in voices, do: voice, else: RealtimeConfig.default_voice(engine)),
      voices: voices,
      reasoning_effort: realtime_effort_for(engine, effort)
    }
  end

  # Reasoning effort exists only under Realtime; the task engines normalize it
  # away. A return to a Realtime model therefore has nothing to restore and
  # opens on the same default the save seam writes.
  defp realtime_effort_for("openai_realtime", effort) do
    if effort in RealtimeConfig.valid_reasoning_efforts(),
      do: effort,
      else: %RealtimeConfig{}.reasoning_effort
  end

  defp realtime_effort_for(_task_engine, _effort), do: nil

  # Every engine's models in one list, each option naming the engine it speaks
  # through. The engine is a property of the model, never a second control the
  # operator has to keep in agreement with the first.
  defp realtime_model_options do
    Enum.flat_map(RealtimeConfig.valid_engines(), fn engine ->
      label = VoiceSettings.engine_label(engine)
      Enum.map(RealtimeConfig.valid_models(engine), &%{id: &1, label: "#{&1} · #{label}"})
    end)
  end

  # The <select> offers only models the catalog names, so anything else is a
  # hand-crafted post: keep the model the pane is already scoped to rather than
  # deriving an engine from a slug no release knows.
  defp realtime_model_or(model, current) when is_binary(model) do
    case RealtimeConfig.engine_for_model(model) do
      {:ok, _engine} -> model
      :error -> current
    end
  end

  defp realtime_model_or(_model, current), do: current

  defp build_channels_form(snapshot) do
    channels = Map.get(snapshot, :fermix_channels, [])

    %{
      editing: :telegram,
      telegram: telegram_form(channels),
      whatsapp: whatsapp_form(channels),
      discord: discord_form(channels),
      slack: slack_form(channels),
      signal: signal_form(channels),
      imessage: imessage_form(channels),
      acp: acp_form(channels),
      mobile: mobile_form(channels),
      imessage_available?: imessage_available?()
    }
  end

  defp telegram_form(channels) do
    config = Keyword.get(channels, :telegram, [])

    %{
      enabled: channel_enabled?(config, true),
      bot_token_set: secret_set?(config, :bot_token),
      owner_user_id: safe_string(Keyword.get(config, :owner_user_id))
    }
  end

  defp whatsapp_form(channels) do
    config = Keyword.get(channels, :whatsapp, [])

    %{
      enabled: channel_enabled?(config, false),
      access_token_set: secret_set?(config, :access_token),
      phone_number_id: safe_string(Keyword.get(config, :phone_number_id)),
      verify_token_set: secret_set?(config, :verify_token),
      app_secret_set: secret_set?(config, :app_secret),
      owner_user_id: safe_string(Keyword.get(config, :owner_user_id))
    }
  end

  defp discord_form(channels) do
    config = Keyword.get(channels, :discord, [])

    %{
      enabled: channel_enabled?(config, false),
      bot_token_set: secret_set?(config, :bot_token),
      bot_user_id: safe_string(Keyword.get(config, :bot_user_id)),
      owner_user_id: safe_string(Keyword.get(config, :owner_user_id))
    }
  end

  defp slack_form(channels) do
    config = Keyword.get(channels, :slack, [])

    %{
      enabled: channel_enabled?(config, false),
      mode: safe_string(Keyword.get(config, :mode, :webhook)),
      bot_token_set: secret_set?(config, :bot_token),
      signing_secret_set: secret_set?(config, :signing_secret),
      app_token_set: secret_set?(config, :app_token),
      owner_user_id: safe_string(Keyword.get(config, :owner_user_id))
    }
  end

  defp signal_form(channels) do
    config = Keyword.get(channels, :signal, [])

    %{
      enabled: channel_enabled?(config, false),
      account: safe_string(Keyword.get(config, :account)),
      owner_user_id: safe_string(Keyword.get(config, :owner_user_id))
    }
  end

  # No account choice: the helper derives it when it confirms the recipients.
  defp imessage_form(channels) do
    config = Keyword.get(channels, :imessage, [])

    %{
      enabled: channel_enabled?(config, false),
      owner_user_id: safe_string(Keyword.get(config, :owner_user_id)),
      allowed_sender_ids: Enum.join(Keyword.get(config, :allowed_sender_ids, []), ", ")
    }
  end

  # ACP carries no credential and no owner id — the toggle is the whole form.
  # The default mirrors config/config.exs: an install whose TOML predates the
  # surface has no acp section, and the toggle must show the surface as it is
  # actually running rather than offering to turn off something already on.
  defp acp_form(channels) do
    %{enabled: channel_enabled?(Keyword.get(channels, :acp, []), true)}
  end

  # The card's pill only; the Phone panel reads the channel itself
  # (`FermixWebWeb.SetupLive.Phone`). Off unless the block says on, as the
  # `channels.mobile` switch row reads it.
  defp mobile_form(channels) do
    %{enabled: channel_enabled?(Keyword.get(channels, :mobile, []), false)}
  end

  defp build_sandbox_form(snapshot) do
    sandbox = snapshot |> Map.get(:sandbox) |> SandboxConfig.normalize()

    %{
      mode: sandbox.mode,
      profile: sandbox.commands.profile,
      env_allow: Enum.join(sandbox.env.allow, "\n")
    }
  end

  defp build_search_form(snapshot) do
    web_search =
      snapshot
      |> get_fermix_core(:tools)
      |> Keyword.get(:web_search, [])

    %{
      backend: normalize_search_backend(Keyword.get(web_search, :backend)),
      tavily_api_key_set: secret_set?(web_search, :tavily_api_key),
      exa_api_key_set: secret_set?(web_search, :exa_api_key),
      parallel_api_key_set: secret_set?(web_search, :parallel_api_key),
      brave_api_key_set: secret_set?(web_search, :brave_api_key),
      perplexity_api_key_set: secret_set?(web_search, :perplexity_api_key),
      firecrawl_api_key_set: secret_set?(web_search, :firecrawl_api_key),
      place_backend: PlaceSearch.resolution(%{}).name,
      place_ready: PlaceSearch.readiness(%{}) == :ok
    }
  end

  defp build_image_form(snapshot) do
    generate_image =
      snapshot
      |> get_fermix_core(:tools)
      |> Keyword.get(:generate_image, [])

    backend = normalize_image_backend(Keyword.get(generate_image, :backend))
    [default | _rest] = options = image_models_for(backend)

    %{
      backend: backend,
      model_options: options,
      model: image_model_or_default(Keyword.get(generate_image, :model), options, default),
      openai_api_key_set: provider_api_key_set?(snapshot, :openai),
      xai_api_key_set: provider_api_key_set?(snapshot, :xai),
      google_api_key_set: secret_set?(generate_image, :google_api_key)
    }
  end

  # A backend switch resets the model to the new backend's default (a model from
  # the prior backend is invalid here); a same-backend change keeps the selected
  # model, snapped to a valid option.
  defp update_image_selection(form, backend, _model) when backend != form.backend do
    [default | _rest] = options = image_models_for(backend)
    %{form | backend: backend, model_options: options, model: default}
  end

  defp update_image_selection(form, backend, model) do
    [default | _rest] = form.model_options
    %{form | backend: backend, model: image_model_or_default(model, form.model_options, default)}
  end

  # Curated model ids ship with each backend; `normalize_image_backend/1`
  # guarantees a wired backend, so a `{:error, _}` here is a broken invariant —
  # fail loud (Rule #12), never silently degrade to an empty dropdown.
  defp image_models_for(backend) do
    {:ok, models} = MediaRegistry.supported_models(:image, Atom.to_string(backend))
    models
  end

  defp image_model_or_default(configured, options, default) do
    case to_string(configured || "") do
      "" -> default
      model -> if model in options, do: model, else: default
    end
  end

  defp provider_api_key_set?(snapshot, provider) do
    snapshot
    |> get_fermix_core(:providers)
    |> Keyword.get(provider, [])
    |> Keyword.get(:api_key)
    |> present?()
  end

  defp build_transcription_form(snapshot) do
    transcription = get_fermix_core(snapshot, :transcription)
    backend = normalize_transcription_backend(Keyword.get(transcription, :backend))
    options = transcription_models_for(backend)
    local_opts = local_transcription_opts()
    dictation = safe_string(Keyword.get(transcription, :dictation_backend))
    local_offer = LocalTranscription.offer(Atom.to_string(backend), local_opts)

    %{
      backend: backend,
      model_options: options,
      model: transcription_model_for_options(Keyword.get(transcription, :model), options),
      dictation_backend: dictation,
      dictation_options: dictation_options(dictation, local_offer),
      local_offer: local_offer,
      local_state: LocalTranscription.configured?(local_opts),
      openai_api_key_set: secret_set?(transcription, :openai_api_key),
      xai_api_key_set: secret_set?(transcription, :xai_api_key),
      deepgram_api_key_set: secret_set?(transcription, :deepgram_api_key)
    }
  end

  # What a person may dictate with: voice notes' backend, or one of its own that
  # writes words as they are spoken. On-device speech is listed where this
  # machine can run it, or where it is already chosen.
  defp dictation_options(chosen, local_offer) do
    live =
      for {name, _module} <- TranscriptionRegistry.live_backends(),
          name = Atom.to_string(name),
          name != "local" or local_offer == :offer or chosen == "local",
          do: name

    [{"", "Same as voice notes"} | Enum.map(live, &{&1, TranscriptionRegistry.label(&1)})]
  end

  defp local_chosen?(form), do: form.backend == :local or form.dictation_backend == "local"

  defp put_dictation_selection(form, chosen) do
    if List.keymember?(form.dictation_options, chosen, 0),
      do: %{form | dictation_backend: chosen},
      else: form
  end

  # A blank is a choice here, "the same as voice notes", so it is written too.
  defp put_dictation_backend(answers, %{"dictation_backend" => chosen}) when is_binary(chosen),
    do: [{:dictation_backend, chosen} | answers]

  defp put_dictation_backend(answers, _params), do: answers

  # A backend switch resets the model to the new backend's default (the prior
  # backend's model is invalid on a single shared `model` key); a same-backend
  # change keeps the selected model, snapped to a valid option. A modelless
  # backend (xai, local) carries an empty option list and a `nil` model — the
  # card hides the model field.
  defp update_transcription_selection(form, backend, _model) when backend != form.backend do
    options = transcription_models_for(backend)
    %{form | backend: backend, model_options: options, model: default_model_for_options(options)}
  end

  defp update_transcription_selection(form, backend, model) do
    %{form | backend: backend, model: transcription_model_for_options(model, form.model_options)}
  end

  # `normalize_transcription_backend/1` guarantees a shipped backend, so a
  # `{:error, _}` here is a broken invariant — fail loud (Rule #12), never
  # silently degrade to an empty dropdown. A modelless backend (xai) resolves to
  # `{:ok, []}` — a known backend with no selectable model, not an error.
  defp transcription_models_for(backend) do
    {:ok, models} = TranscriptionRegistry.supported_models(Atom.to_string(backend))
    models
  end

  defp default_model_for_options([]), do: nil
  defp default_model_for_options([default | _rest]), do: default

  defp transcription_model_for_options(_configured, []), do: nil

  defp transcription_model_for_options(configured, [default | _rest] = options),
    do: transcription_model_or_default(configured, options, default)

  defp transcription_model_or_default(configured, options, default) do
    case to_string(configured || "") do
      "" -> default
      model -> if model in options, do: model, else: default
    end
  end

  # `transcription_backend` is a NAME string, blank meaning "whatever the
  # Transcription tab is set to" — so the picker offers a blank entry alongside
  # the shipped backend names rather than repeating the global default here.
  defp build_meetings_form(snapshot) do
    meetings = get_fermix_core(snapshot, :meetings)
    in_force = normalize_meetings_backend(Keyword.get(meetings, :transcription_backend))

    offer = LocalTranscription.offer(in_force, local_transcription_opts())

    %{
      enabled: Keyword.get(meetings, :enabled, false) == true,
      bot_name: safe_string(Keyword.get(meetings, :bot_name, "Fermix Notetaker")),
      announce: Keyword.get(meetings, :announce, true) == true,
      announce_message: safe_string(Keyword.get(meetings, :announce_message)),
      transcription_backend: in_force,
      backend_options: meetings_backend_options(offer),
      local_offer: offer,
      zoom_account_id: safe_string(Keyword.get(meetings, :zoom_account_id)),
      zoom_client_id: safe_string(Keyword.get(meetings, :zoom_client_id)),
      zoom_ws_subscription_id: safe_string(Keyword.get(meetings, :zoom_ws_subscription_id)),
      zoom_client_secret_set: secret_set?(meetings, :zoom_client_secret),
      sidecar_installed?: MeetbotInstaller.installed?(),
      browser_installed?: MeetbotInstaller.browser_installed?(),
      signed_in?: MeetbotInstaller.signed_in?()
    }
  end

  # The blank global-default entry, then every shipped backend the notetaker can
  # be pointed at. On-device speech is listed only where it is not hidden, the
  # same rule the Voice notes tab follows.
  defp meetings_backend_options(local_offer) do
    Enum.reject(
      meetings_backend_names(),
      &(&1 == "local" and match?({:hidden, _sentence}, local_offer))
    )
  end

  # Every name the picker may carry, which is also the vocabulary a submitted
  # value is normalized against: what setup OFFERS is narrower.
  defp meetings_backend_names do
    ["" | Enum.map(TranscriptionRegistry.backends(), fn {name, _module} -> to_string(name) end)]
  end

  # The picker only ever offers the shipped names plus the blank global-default
  # entry, so anything else off the wire is normalized back to the blank.
  defp normalize_meetings_backend(value) do
    name = safe_string(value)
    if name in meetings_backend_names(), do: name, else: ""
  end

  # A browser leaves a disabled selected option (on-device speech on a machine
  # with no build for it) out of the submission, so an absent field is the
  # operator not touching it, never a clear back to the voice-notes default.
  defp put_meetings_backend(changes, %{"transcription_backend" => value}),
    do: Keyword.put(changes, :transcription_backend, normalize_meetings_backend(value))

  defp put_meetings_backend(changes, _params), do: changes

  # `[fermix_core.meetings]` is written as a section rather than through wizard
  # answers, but through the same shared write tail every other setup writer
  # uses: that tail is where the external-change refusal executes and where the
  # persisted baseline is re-recorded, so a save-plus-apply of its own here
  # would revert an outside edit silently and then leave every later write in
  # both doors refusing against a file this daemon had just written.
  defp save_meetings(socket, changes, nav) do
    restart? = meetings_restart_required?(MeetingsConfig.load(), changes)

    case MeetingsConfig.save(changes) do
      {:ok, _report} ->
        socket
        |> assign(:restart_pending?, socket.assigns.restart_pending? or restart?)
        |> refresh_report(meetings_saved_message(restart?), restart_required?: restart?)
        |> maybe_install_meetbot(Keyword.fetch!(changes, :enabled))
        |> maybe_advance(nav)

      {:error, reason} ->
        save_refused(socket, reason)
    end
  end

  defp meetings_saved_message(true), do: "Meetings saved. Restart to apply."
  defp meetings_saved_message(false), do: "Meetings saved."

  # The meetings tools are registered once, at boot, from `Meetings.offered?/1`
  # (enabled plus either the notetaker binary or the full Zoom credential set,
  # or an Always On server), so a change to any of those keys only reaches the
  # model after a restart — the same boot-seeded gate the computer-use save asks
  # a restart for. The remaining keys (bot name, announcement, backend) are read
  # per meeting. The comparison runs against the loaded config so an unset key
  # reads as its default rather than as a change.
  defp meetings_restart_required?(%MeetingsConfig{} = previous, changes) do
    Enum.any?(@meetings_restart_keys, fn key ->
      Keyword.has_key?(changes, key) and Keyword.get(changes, key) != Map.fetch!(previous, key)
    end)
  end

  # Enabling meetings is what fetches the Meet notetaker binary — the Zoom RTMS
  # lane needs no sidecar, so a refusal here never blocks the save. On an
  # Always On server Google Meet cannot run (M97 D24), so neither the notetaker
  # nor its browser downloads there: the banner says Google Meet's sentence.
  defp maybe_install_meetbot(socket, false), do: socket

  defp maybe_install_meetbot(socket, true) do
    cond do
      installing?(socket.assigns.meetbot_install) ->
        socket

      meet_here() != :ok ->
        assign(socket, :meetbot_install, failed(Meetings.meet_unavailable_sentence()))

      not MeetbotInstaller.installed?() ->
        start_meetbot_install(socket)

      true ->
        continue_meetbot_setup(socket)
    end
  end

  # Whether Google Meet can run on the engine serving this page; injectable so
  # a LiveView test names the server it means (`Meetings.meet_here/0`).
  defp meet_here, do: Application.get_env(:fermix_web, :meet_here, &Meetings.meet_here/0).()

  defp start_meetbot_install(socket) do
    install = meetbot_installer()

    socket
    |> assign(:meetbot_install, installing(@meetbot_installing_message))
    |> start_async(:meetbot_install, install)
  end

  # After the binary is present, ensure the notetaker's matching browser is too —
  # the sign-in and the join both need it. Idempotent: a present browser is a
  # no-op that clears the banner; a missing one downloads it (no npx).
  defp continue_meetbot_setup(socket) do
    if MeetbotInstaller.browser_installed?() do
      assign(socket, :meetbot_install, nil)
    else
      socket
      |> assign(:meetbot_install, installing(@meetbot_browser_installing_message))
      |> start_async(:meetbot_browser, meetbot_browser_installer())
    end
  end

  # Injectable so a LiveView test never reaches the network (mirrors the
  # `:plugin_auth_runner` seam). Defaults to the real pinned download.
  defp meetbot_installer do
    Application.get_env(:fermix_web, :meetbot_installer, &MeetbotInstaller.install/0)
  end

  # Injectable so a LiveView test never downloads a browser (mirrors the
  # `:meetbot_installer` seam). Defaults to the real sidecar install-browser.
  defp meetbot_browser_installer do
    Application.get_env(:fermix_web, :meetbot_browser_installer, &BrowserInstall.run/0)
  end

  defp meetbot_install_error(:no_pinned_release),
    do: MeetbotInstaller.error_message(:no_pinned_release)

  defp meetbot_install_error({:unsupported_target, target}),
    do: "No meeting notetaker build for this machine (#{target})."

  # The dominant real-world refusal: a supported OS whose target has no pinned
  # artifact yet (Intel Mac, Linux). Same operator copy as unsupported_target —
  # never the raw tuple.
  defp meetbot_install_error({:no_pinned_artifact, _tag, target}),
    do: "No meeting notetaker build for this machine (#{target})."

  defp meetbot_install_error(reason),
    do: "Meeting notetaker install failed: #{Redaction.format(reason)}"

  defp meetbot_browser_error(:not_installed),
    do: "Install the meeting notetaker first; its browser installs right after."

  defp meetbot_browser_error(reason),
    do: "The notetaker's browser install failed: #{Redaction.format(reason)}"

  defp start_meetbot_signin(socket) do
    socket
    |> assign(:meetbot_signin, installing(@meetbot_signin_running_message))
    |> start_async(:meetbot_signin, meetbot_signin_runner())
  end

  # Injectable so a LiveView test never launches a real browser (mirrors the
  # `:meetbot_installer` seam). Defaults to the real headed sign-in flow.
  defp meetbot_signin_runner do
    Application.get_env(:fermix_web, :meetbot_signin_runner, &SignIn.run/0)
  end

  defp meetbot_signin_error(:cancelled), do: @meetbot_signin_cancelled_message
  defp meetbot_signin_error(:timeout), do: @meetbot_signin_timeout_message

  defp meetbot_signin_error(:not_installed),
    do: "Enable the meeting notetaker first; it installs the sidecar the sign-in needs."

  # A bare sidecar failure most often means the browser isn't installed yet
  # (the sidecar can't launch it), so name that rather than a bare exit code.
  defp meetbot_signin_error(reason) do
    if MeetbotInstaller.browser_installed?() do
      "Sign-in failed: #{Redaction.format(reason)}"
    else
      "Sign-in couldn't start; the notetaker's browser isn't installed yet. " <>
        "Re-open the notetaker config to finish setting it up."
    end
  end

  # Choosing the on-device backend, for voice notes or for dictation, is the
  # install trigger (§2b: nothing downloads at boot, and hand-editing config.toml
  # installs nothing). Already-installed selects say so instead of re-running
  # the installer.
  defp maybe_install_local_stt(socket, false, true) do
    cond do
      LocalTranscription.configured?(local_transcription_opts()) == :ok ->
        assign(socket, :local_install, done(@local_ready_message))

      installing?(socket.assigns.local_install) ->
        socket

      true ->
        start_local_install(socket)
    end
  end

  defp maybe_install_local_stt(socket, _had_local?, _wants_local?), do: socket

  defp start_local_install(socket) do
    parent = self()
    install = local_installer()

    socket
    |> assign(:local_install, installing(@local_installing_message))
    |> start_async(:local_install, fn ->
      install.(progress: fn event -> send(parent, {:local_install_progress, event}) end)
    end)
  end

  # Injectable so a LiveView test never reaches the network, and so a fail-loud
  # refusal (`:no_release_pinned`) can be rendered without a half-installed host.
  defp local_installer do
    Application.get_env(:fermix_web, :local_installer, &LocalTranscription.ensure_installed/1)
  end

  # The control is presentation; the handlers are the boundary. A request that
  # switches to on-device speech while it is not offered, or on a machine with
  # no build for it, is refused in the sentence that says which — whatever sent
  # it. A value already in force passes through, so the rest of a form saves.
  defp local_switch_refusal(requested, in_force, local_offer) do
    if to_string(requested) == "local" and to_string(in_force) != "local" do
      refusal_sentence(local_offer)
    end
  end

  defp refusal_sentence(:offer), do: nil
  defp refusal_sentence({_listing, sentence}), do: sentence

  # Injectable like `:doctor_probe_opts`: whether on-device speech runs here is a
  # fact about the machine, so a LiveView test names the machine it means (its
  # `releases:` pin) instead of inheriting the CI host's. Production passes none.
  defp local_transcription_opts do
    Application.get_env(:fermix_web, :local_transcription_opts, [])
  end

  defp local_progress_message({:bytes, done, total}),
    do: "Installing speech on your computer… #{div(done * 100, total)}%"

  defp local_install_error(:no_release_pinned),
    do: LocalSttInstaller.error_message(:no_release_pinned)

  defp local_install_error({:unsupported_target, target}),
    do: "Speech on your computer has no build for this machine (#{target})."

  defp local_install_error(reason),
    do: "Speech on your computer could not be installed: #{Redaction.format(reason)}"

  defp installing(message), do: %{kind: :info, running?: true, message: message}
  defp done(message), do: %{kind: :info, running?: false, message: message}
  defp failed(message), do: %{kind: :error, running?: false, message: message}

  defp installing?(%{running?: true}), do: true
  defp installing?(_state), do: false

  defp build_memory_form(snapshot) do
    compaction = snapshot |> get_fermix_core(:compaction) |> CompactionConfig.normalize()
    memory = get_fermix_core(snapshot, :memory)

    %{
      compaction_threshold: safe_string(CompactionConfig.threshold(compaction)),
      review_interval_hours: safe_string(Keyword.get(memory, :review_interval_hours, 24))
    }
  end

  # The harness card (design §7.4): detected vendor CLIs + their network-free
  # auth state, plus the configured default_vendor. The detector is a `:fermix_web`
  # test seam (like `:doctor_probe_opts`): production defaults to the real
  # `Vendors.detect_all/0` (which probes each CLI's `--version` in a subprocess and
  # reads `~/.codex`/`~/.claude`), while `config/test.exs` overrides it with an
  # inert stub so `mix test` never spawns a vendor CLI or touches host auth.
  # Each vendor also carries its sign-in state (`Harness.SignIn`, M98 D10), from
  # this machine's coding store read on a connection of its own.
  defp build_harness_setup(snapshot) do
    marks = harness_sign_in_marks()

    detections =
      harness_detector().()
      |> Map.values()
      |> Enum.sort_by(& &1.vendor)
      |> Enum.map(&Map.put(&1, :sign_in, HarnessSignIn.view(&1.auth, Map.get(marks, &1.vendor))))

    harness = get_fermix_core(snapshot, :harness)

    %{
      vendors: detections,
      both_detected?: length(detections) >= 2 and Enum.all?(detections, & &1.available?),
      default_vendor: Keyword.get(harness, :default_vendor),
      approved: Keyword.get(harness, :approved, false)
    }
  end

  defp harness_detector do
    Application.get_env(:fermix_web, :harness_detector, &HarnessVendors.detect_all/0)
  end

  # Marks that cannot be read are logged and the page shows each sign-in as
  # its file reads; doctor's coding harness row says the marks are unreadable.
  defp harness_sign_in_marks do
    reader =
      Application.get_env(:fermix_web, :harness_sign_in_marks, fn -> HarnessSignIn.marks([]) end)

    case reader.() do
      {:ok, marks} ->
        marks

      {:error, reason} ->
        Logger.warning(
          "setup: coding harnesses' sign-in marks could not be read: #{inspect(reason)}"
        )

        %{}
    end
  end

  defp build_personalization_form(snapshot) do
    personalization = get_fermix_core(snapshot, :personalization)

    %{
      # The bot's name is identity (the agent block), surfaced here so the field
      # shows the current name; blank on save keeps it.
      bot_name: snapshot |> get_fermix_core(:agent) |> Keyword.get(:name, ""),
      user_name: Keyword.get(personalization, :user_name, ""),
      # The machine's own zone, the one the first boot seeds; blank where the
      # machine cannot say. The agent reads the saved value (via Application
      # env) to stamp each turn with the current local date.
      timezone: Keyword.get_lazy(personalization, :timezone, &machine_timezone/0),
      communication_style: Keyword.get(personalization, :communication_style, ""),
      skill_curation_enabled:
        snapshot |> get_fermix_core(:skill_curation) |> Keyword.get(:enabled, true),
      skill_curation_destination: skill_curation_destination()
    }
  end

  # Names where proposals will actually arrive (§6.1) — the same ladder the
  # delivery pass uses, pure config reads.
  defp skill_curation_destination do
    case SkillCurationDelivery.resolve_target() do
      {:ok, target} -> "Proposals arrive in #{OwnerInbox.place(target)}."
      :no_delivery_target -> "Proposals wait in /skills proposals until a channel owner is set."
    end
  end

  defp tool_summary do
    if Process.whereis(CapabilityRegistry) do
      tools = CapabilityRegistry.list(CapabilityRegistry, kind: :builtin, include_hidden?: true)

      %{
        available: true,
        count: length(tools),
        hidden_count: Enum.count(tools, & &1.hidden_from_agent?),
        policy_counts: Enum.frequencies_by(tools, & &1.policy_class),
        web_search: Enum.any?(tools, &(&1.name == "web_search"))
      }
    else
      empty_tool_summary()
    end
  end

  defp empty_tool_summary do
    %{available: false, count: 0, hidden_count: 0, policy_counts: %{}, web_search: false}
  end

  defp skill_summary do
    if Process.whereis(SkillRegistry) do
      skills = SkillRegistry.list_detailed()

      %{
        available: true,
        count: length(skills),
        operator_count: Enum.count(skills, &(&1.trust == :operator)),
        guest_count: Enum.count(skills, &(&1.trust == :guest)),
        names: skills |> Enum.map(& &1.name) |> Enum.take(6)
      }
    else
      empty_skill_summary()
    end
  end

  defp empty_skill_summary do
    %{available: false, count: 0, operator_count: 0, guest_count: 0, names: []}
  end

  # The card grid is the §6 union: installed plugins (registry) plus the
  # not-yet-installed remainder of the distribution index as catalog cards.
  defp plugin_summary(snapshot) do
    case PluginCatalog.overview(plugins_dist_opts()) do
      {:ok, overview} ->
        # Core-feature cards (computer-use, computer-history) render in their own
        # "Native driver features" section (§22.6), NOT mixed with the integration
        # catalog — so drop computer-use from BOTH the installed and catalog lists
        # (it moves between them by sidecar-install state) and surface both there.
        plugins =
          overview
          |> installed_cards(snapshot)
          |> Enum.reject(&computer_use_plugin?(&1.name))

        catalog =
          overview.available
          |> Enum.reject(&computer_use_plugin?(&1.name))
          |> Enum.map(&catalog_card(&1, snapshot))

        %{
          available: true,
          oauth_clients: oauth_client_forms(snapshot, plugins ++ catalog),
          plugins: plugins,
          catalog: catalog,
          core_features: core_feature_cards(snapshot),
          index_error: format_index_error(overview.index_error)
        }

      {:error, reason} ->
        %{
          available: false,
          error: Redaction.format(reason),
          oauth_clients: %{},
          plugins: [],
          catalog: [],
          core_features: core_feature_cards(snapshot),
          index_error: nil
        }
    end
  end

  # The native-driver features: capabilities that run on a bundled sidecar rather
  # than a plugin, presented together so their toggles sit in one place instead of
  # scattered across tabs. Computer-history is macOS-only (`ComputerHistory.macos?/0`,
  # where its AXObserver capture runs); the meeting notetaker installs its sidecar
  # on enable. On-device speech is not a card: it is a backend on the Voice notes tab.
  defp core_feature_cards(snapshot) do
    [computer_use_card(snapshot)] ++
      if(ComputerHistory.macos?(), do: [computer_history_card(snapshot)], else: []) ++
      [meetings_card(snapshot)]
  end

  # Meeting notetaker (M21 Phase 3): enabling installs the meetbot sidecar and flips
  # the boot-seeded tool gate (hence the restart). Detailed config — bot name,
  # announcement, Zoom RTMS credentials — opens in the card's Configure panel.
  defp meetings_card(snapshot) do
    {enabled?, status} = meetings_card_state(snapshot)

    %{
      kind: :meetings,
      name: "meetings",
      display_name: "Meeting Notetaker",
      description: "Joins Google Meet or Zoom on your ask and summarizes it.",
      tooltip:
        "Fermix joins a Google Meet as a named bot (or a Zoom meeting over RTMS), transcribes " <>
          "it, and delivers the notes. Operator-only, off by default.",
      docs_url: "https://fermix.ai/docs/meeting-notetaker/",
      enabled?: enabled?,
      status: status,
      version: nil,
      logo: @meetings_logo_uri,
      app_count: 0
    }
  end

  defp meetings_card_state(snapshot) do
    cond do
      not meetings_config_enabled?(snapshot) -> {false, :not_configured}
      Meetings.ready?() -> {true, meetings_ready_status()}
      true -> {true, :partial}
    end
  end

  # `Meetings.ready?/0` is enabled + (sidecar installed OR RTMS configured) —
  # but an installed Meet sidecar whose bot is not signed in cannot join
  # (1838680: "installed alone is NOT ready"), so the card must not green-check
  # the state its own Configure modal labels amber "Sign-in needed". A
  # configured Zoom RTMS lane keeps the card green: that lane is usable as-is.
  defp meetings_ready_status do
    cond do
      MeetingsConfig.rtms_configured?() -> :ready
      MeetbotInstaller.signed_in?() -> :ready
      true -> :needs_signin
    end
  end

  defp meetings_config_enabled?(snapshot) do
    snapshot
    |> get_fermix_core(:meetings)
    |> Keyword.get(:enabled, false) == true
  end

  # Computer-use as a core-feature card (same clean shape as computer_history_card),
  # so both render through one component in the dedicated section.
  defp computer_use_card(snapshot) do
    {enabled?, status} = computer_use_card_state(snapshot)

    %{
      kind: :computer_use,
      name: SidecarInstaller.plugin_name(),
      display_name: "Computer Use",
      description: "Let Fermix drive the screen: click, type, and navigate apps.",
      tooltip:
        "Fermix sees your screen and controls the mouse and keyboard in the apps you drive. " <>
          "Operator-only, off by default.",
      docs_url: "https://fermix.ai/docs/computer-use/",
      enabled?: enabled?,
      status: status,
      version: compux_version(),
      logo: @computer_use_logo_uri,
      app_count: 0
    }
  end

  # The shared compux driver version (both features run on it). `Application.spec/2`
  # returns nil when compux isn't loaded — keep the nil so the card drops the version
  # rather than rendering a bare "v".
  defp compux_version do
    case Application.spec(:compux, :vsn) do
      nil -> nil
      vsn -> to_string(vsn)
    end
  end

  defp installed_cards(overview, snapshot) do
    Enum.map(overview.installed, &plugin_card(&1, snapshot, overview.yanked_installed))
  end

  defp format_index_error(nil), do: nil
  defp format_index_error(reason), do: Redaction.format(reason)

  defp read_plugins_again(socket),
    do: assign_plugins(socket, socket.assigns.report.wizard.config_snapshot)

  # A save starts a helper and is answered before the helper is up, so a card
  # drawn then says Connecting. The page waits for the end of that start, once
  # for each start, and reads the cards again.
  defp assign_plugins(socket, snapshot) do
    summary = plugin_summary(snapshot)
    socket = assign(socket, :plugin_summary, summary)

    if connected?(socket),
      do: summary.plugins |> connecting() |> Enum.reduce(socket, &follow_start/2),
      else: socket
  end

  defp connecting(cards),
    do: for(%{name: name, live: %{status: :connecting}} <- cards, do: name)

  defp follow_start(name, socket) do
    start_async(socket, {:plugin_start, name}, fn ->
      PluginConnection.await_start(name, @plugin_start_ms)
    end)
  end

  # `Management.Plugins.check/1`, or a test's stand-in.
  defp plugin_check_impl,
    do: Application.get_env(:fermix_web, :plugin_check, &ManagementPlugins.check/1)

  # The cards are read again, since a check can start what a card says stopped;
  # nothing else is, so a form in progress keeps what was typed.
  defp finish_plugin_check(socket, result) do
    socket = read_plugins_again(socket)

    case result do
      :ok -> flash_info(socket, "Plugin check passed.")
      {:error, sentence} -> flash_error(socket, "Plugin check failed: " <> sentence)
    end
  end

  defp plugin_card(plugin, snapshot, yanked_installed) do
    {enabled?, status} = plugin_card_state(plugin, snapshot)
    configured = PluginConfig.plugin_settings(plugin.name)

    %{
      name: plugin.name,
      display_name: card_display_name(plugin.name, plugin.display_name),
      description: plugin.description,
      category: plugin.category,
      provider: Map.get(plugin.auth, :provider),
      logo: plugin_card_logo(plugin),
      auth_type: plugin.auth.type,
      secret_prompt: Map.get(plugin.auth, :prompt),
      account: PluginStatus.account_label(plugin),
      credential_present?: PluginRow.credential_present?(plugin),
      enabled?: enabled?,
      status: status,
      # What runs for it, beside its own setup: the badge and the sentence are
      # the live one's, while the buttons stay the setup's, so a helper that
      # stopped never offers a new sign-in.
      live: ManagementPlugins.live(plugin, status),
      client_rejection: client_rejection(plugin, status),
      checkable?: not computer_use_plugin?(plugin.name),
      # Manifest data, not a plugin name: a `resource_scope` is what earns the
      # card its workspace step (M27 §8.1).
      resource_scope?: plugin.resource_scope != nil,
      config_entries: config_entries(plugin, configured, status),
      config_switches: config_switches(plugin, configured, enabled?),
      yanked_version: Map.get(yanked_installed, plugin.name)
    }
  end

  # Computer use is config-gated (`[fermix_core.computer_use]`), not a registry
  # `enabled_plugins` entry, and it never registers as a plugin (no tools). Its card
  # mirrors the catalog card's flags instead of the generic registry status, which
  # would read `:not_configured` + "Enable" for an already-on feature. `checkable?` is
  # false for it too: the registry health check requires `Status.status == :ready`,
  # which a config-gated sidecar never reaches, so the Check button would mislead.
  defp plugin_card_state(plugin, snapshot) do
    if computer_use_plugin?(plugin.name) do
      computer_use_card_state(snapshot)
    else
      {plugin.name in enabled_plugins(snapshot), PluginStatus.status(plugin)}
    end
  end

  defp computer_use_card_state(snapshot) do
    cond do
      not computer_use_config_enabled?(snapshot) -> {false, :not_configured}
      ComputerUse.ready?() -> {true, :ready}
      true -> {true, :partial}
    end
  end

  # The cause of a quarantined grant whose sign-in client the provider refused,
  # in the one owner's words the app's row renders too; nil for every other card.
  defp client_rejection(plugin, :reauthorization_required) do
    if PluginStatus.client_rejected?(plugin),
      do: ClientRejection.grant_sentence(plugin.auth.provider),
      else: nil
  end

  defp client_rejection(_plugin, _status), do: nil

  # The card's config form (§4.4): one input per manifest text entry the operator
  # still owes, labelled with the manifest prompt. A boolean entry is never here
  # — it is a switch, and a switch is answered in place.
  defp config_entries(plugin, configured, status) do
    plugin.config
    |> Enum.filter(&owed_text_entry?(&1, configured, status))
    |> Enum.map(&config_form_entry(&1, configured))
  end

  defp owed_text_entry?(%{kind: :boolean}, _configured, _status), do: false

  defp owed_text_entry?(%{kind: :text} = entry, configured, status) do
    status == :needs_config and entry.required and unanswered?(entry, configured)
  end

  # Every boolean entry an enabled plugin declares is an instant switch beside
  # the card's other controls — "off" is a real answer, so a switch stays on the
  # card after it is given instead of vanishing the way a filled-in path does.
  # `next` is the word one click stores.
  defp config_switches(_plugin, _configured, false), do: []

  defp config_switches(plugin, configured, true) do
    plugin.config
    |> Enum.filter(&boolean_entry?/1)
    |> Enum.map(&config_switch_entry(&1, configured))
  end

  defp boolean_entry?(%{kind: :boolean}), do: true
  defp boolean_entry?(%{kind: :text}), do: false

  defp unanswered?(entry, configured), do: not Map.has_key?(configured, entry.key)

  defp config_form_entry(entry, configured) do
    %{
      key: entry.key,
      prompt: entry.prompt,
      value: Map.get(configured, entry.key, "")
    }
  end

  defp config_switch_entry(entry, configured) do
    checked? = Map.get(configured, entry.key) == "true"

    %{
      key: entry.key,
      prompt: entry.prompt,
      checked: checked?,
      next: to_string(not checked?)
    }
  end

  # A not-yet-installed catalog entry: branding straight from the index (§6 —
  # no artifact on disk yet, so the logo is the index's inline data URI).
  defp catalog_card(entry, snapshot) do
    %{
      name: entry.name,
      display_name: card_display_name(entry.name, entry.display_name),
      description: entry.description,
      category: entry.category,
      auth_type: entry.auth_type,
      provider: entry.provider,
      logo: catalog_card_logo(entry),
      latest: card_latest(entry),
      mcp?: "mcp" in entry.rails,
      # M27 §12 Stage 2: the index's additive runtime disclosure drives the
      # card's pre-install consent copy. `nil` on every pre-M27 entry.
      runtime_kind: entry.runtime_kind,
      compat: entry.compat,
      # Until its sidecar installs, computer use shows here as a catalog entry; the
      # config flag can already be on (enabled, then the binary removed), so reflect
      # its real state (Disable + Ready/Needs setup) instead of a bare "Enable".
      # Once installed it moves to the installed list and renders via plugin_card,
      # which mirrors these flags. False for every other catalog entry.
      enabled?: computer_use_plugin?(entry.name) and computer_use_config_enabled?(snapshot),
      ready?: computer_use_plugin?(entry.name) and ComputerUse.ready?()
    }
  end

  # The sidecar ships via the pinned compux release, not the plugin catalog;
  # the catalog entry predates that move, so its version is core-owned like
  # the card's name and logo. `Application.spec/2` returns nil when compux is
  # not loaded — keep that nil rather than collapsing it to `to_string(nil)`
  # ("", which the card's `:if={@entry.latest}` guard treats as truthy and
  # renders as a bare "v") so the version simply drops instead.
  defp card_latest(entry) do
    if computer_use_plugin?(entry.name) do
      case Application.spec(:compux, :vsn) do
        nil -> nil
        vsn -> to_string(vsn)
      end
    else
      entry.latest
    end
  end

  defp computer_use_config_enabled?(snapshot) do
    snapshot
    |> get_fermix_core(:computer_use)
    |> Keyword.get(:enabled, false) == true
  end

  defp index_logo_data_uri(%{"mime" => mime, "data_base64" => data}),
    do: "data:#{mime};base64,#{data}"

  defp index_logo_data_uri(_logo), do: nil

  defp plugin_asset_data_uri(plugin, key) do
    plugin.interface
    |> Map.get(key)
    |> asset_data_uri(Path.dirname(plugin.path))
  end

  # Computer use carries no plugin-supplied branding (toolless sidecar), so the
  # card name + logo are core-owned: "Computer Use" (not "…Sidecar") and the
  # bundled blue-monitor mark, on both the installed and not-yet-installed cards.
  defp card_display_name(name, fallback) do
    if computer_use_plugin?(name), do: "Computer Use", else: fallback
  end

  defp plugin_card_logo(plugin) do
    if computer_use_plugin?(plugin.name) do
      @computer_use_logo_uri
    else
      plugin_asset_data_uri(plugin, "logo") || plugin_asset_data_uri(plugin, "icon")
    end
  end

  defp catalog_card_logo(entry) do
    if computer_use_plugin?(entry.name) do
      @computer_use_logo_uri
    else
      index_logo_data_uri(entry.logo)
    end
  end

  defp asset_data_uri(nil, _plugin_dir), do: nil

  defp asset_data_uri(rel_path, plugin_dir) when is_binary(rel_path) do
    path = Path.join(plugin_dir, rel_path)
    mime = asset_mime!(Path.extname(path))

    "data:#{mime};base64,#{Base.encode64(File.read!(path))}"
  end

  defp asset_mime!(".png"), do: "image/png"
  defp asset_mime!(".svg"), do: "image/svg+xml"
  defp asset_mime!(ext), do: raise(ArgumentError, "unsupported plugin asset type: #{ext}")

  defp enabled_plugins(snapshot) do
    snapshot
    |> get_fermix_core(:plugins)
    |> Keyword.get(:enabled, [])
  end

  # One client form per distinct oauth2 provider among the installed ∪ catalog
  # cards (both shapes carry an atom `auth_type` and a `provider`), so the
  # client can be saved before its plugin is installed; Google's is always
  # present (its plugins ship bundled).
  defp oauth_client_forms(snapshot, cards) do
    cards
    |> Enum.filter(&(&1.auth_type == :oauth2 and &1.provider in @oauth_client_providers))
    |> Enum.map(& &1.provider)
    |> Kernel.++(["google"])
    |> Enum.uniq()
    |> Map.new(fn provider -> {provider, oauth_client_form(snapshot, provider)} end)
  end

  defp oauth_client_form(snapshot, provider) do
    config = snapshot |> get_fermix_core(:oauth) |> oauth_provider(provider)

    %{
      provider: provider,
      display_name: oauth_display_name(provider),
      client_id: Keyword.get(config, :client_id, ""),
      client_secret_set: Keyword.get(config, :client_secret) |> present?(),
      redirect_port: Keyword.get(config, :redirect_port, oauth_default_port(provider)),
      region: Keyword.get(config, :region),
      regions: OAuthProviders.regions(provider)
    }
  end

  defp current_oauth_provider(socket, provider) do
    socket.assigns.report.wizard.config_snapshot
    |> get_fermix_core(:oauth)
    |> oauth_provider(provider)
  end

  defp oauth_provider(oauth, provider) when is_map(oauth), do: Map.get(oauth, provider, [])

  defp oauth_provider(oauth, provider) when is_list(oauth) do
    Enum.find_value(oauth, [], fn {key, value} ->
      if to_string(key) == provider, do: value
    end)
  end

  defp oauth_provider(_oauth, _provider), do: []

  # OAuth plugins log out (clear the token store); api_key plugins forget their
  # credential — the OS-keychain item is deleted and only then is the config
  # reference dropped — returning to `:needs_secret`. Neither revokes anything
  # upstream; the operator must do that with the provider.
  defp disconnect_plugin(name) do
    case PluginRegistry.find(name) do
      {:ok, %{auth: %{type: :api_key}}} -> forget_plugin_secret(name)
      # An OAuth sign-out reaches the provider's session.
      _other -> with :ok <- admit_provider_action(), do: PluginAuth.logout(name)
    end
  end

  defp forget_plugin_secret(name) do
    case PluginConfig.forget_plugin_secret(name) do
      {:ok, _snapshot} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # --- resource picker (M27 §7.5 steps 3–7) -------------------------------

  # Discovery is a network round trip to a hosted service, so it runs async and
  # the picker opens on its pending step: the pane must stay live even when the
  # remote is slow or unreachable.
  defp open_resource_picker(socket, plugin) do
    socket
    |> assign(:resource_picker, new_picker(plugin))
    |> start_async({:resource_discovery, plugin.name}, fn ->
      RemoteSetup.discover_workspaces(plugin, remote_setup_opts())
    end)
  end

  # `Plugins.RemoteSetup`'s own seams (transport, MCP supervisor), forwarded
  # verbatim so this flow is exercisable without a socket or a live MCP tree.
  # Empty in production, exactly like `:computer_use_grant_impl`.
  defp remote_setup_opts, do: Application.get_env(:fermix_web, :remote_setup_opts, [])

  # Every word the picker renders comes from the manifest — profile names, their
  # display names, and which of them widens the credential's scope. No plugin
  # name appears in any conditional here or in the component, so a second plugin
  # declaring a `resource_scope` gets this step for free.
  defp new_picker(plugin) do
    %{
      plugin: plugin.name,
      display_name: plugin.display_name,
      step: :pending,
      profile: default_profile_name(plugin),
      profiles: profile_options(plugin),
      resources: [],
      error: nil
    }
  end

  defp profile_options(plugin) do
    Enum.map(plugin.tool_profiles, fn profile ->
      %{
        name: Map.get(profile, "name"),
        display_name: Map.get(profile, "display_name"),
        default?: Map.get(profile, "default") == true,
        write?: Map.get(profile, "required_credential_scope") == "write"
      }
    end)
  end

  defp default_profile_name(plugin) do
    plugin.tool_profiles
    |> Enum.find(%{}, &(Map.get(&1, "default") == true))
    |> Map.get("name")
  end

  # A late answer for a picker the operator already closed, or for a different
  # plugin, is dropped rather than rendered over the current one.
  defp finish_resource_discovery(socket, name, result) do
    case socket.assigns.resource_picker do
      %{plugin: ^name} = picker -> assign(socket, :resource_picker, settle_picker(picker, result))
      _closed_or_replaced -> socket
    end
  end

  defp settle_picker(picker, {:ok, resources}),
    do: %{picker | step: :choose, resources: resources, error: nil}

  defp settle_picker(picker, {:error, reason}),
    do: %{picker | step: :error, resources: [], error: setup_error(reason)}

  # Redacted like every other reason in this pane, and then bounded: a crashed
  # discovery task exits with a term that can carry a whole stacktrace, and a
  # modal is not a log viewer. The classified prefix is the part that names the
  # failure; the daemon log keeps the rest.
  # A classified remote refusal renders through the SAME resolver the daemon log
  # and `fermix doctor` use, so the operator reads one description of one fact —
  # including which capability the upstream withdrew, which is the only question
  # a contract mismatch actually raises. Every other reason keeps the redacted
  # inspect: it may carry an endpoint or a peer message.
  defp setup_error({status, detail, subject} = classified)
       when is_atom(status) and is_atom(detail) and (is_binary(subject) or is_nil(subject)) do
    # Shape is NOT provenance. `{:remote_jsonrpc_error, code, message}` has this
    # exact shape whenever the peer sends a null code, and its third element is
    # a peer-authored string — which would then render in the slot reserved for
    # a capability Fermix vouched for, and skip the redaction bound below.
    if status in RuntimeStatus.statuses(),
      do: RuntimeStatus.describe(classified),
      else: redacted_error(classified)
  end

  defp setup_error(reason), do: redacted_error(reason)

  defp redacted_error(reason) do
    reason
    |> Redaction.format()
    |> String.slice(0, 200)
  end

  defp put_picker_profile(socket, profile) do
    case socket.assigns.resource_picker do
      %{profiles: profiles} = picker -> pick_profile(socket, picker, profiles, profile)
      nil -> socket
    end
  end

  defp pick_profile(socket, picker, profiles, profile) do
    if Enum.any?(profiles, &(&1.name == profile)),
      do: assign(socket, :resource_picker, %{picker | profile: profile}),
      else: flash_error(socket, "Unknown access profile: #{profile}")
  end

  defp commit_workspace(socket, id, label) do
    case socket.assigns.resource_picker do
      nil -> socket
      picker -> start_workspace_selection(socket, picker, id, label)
    end
  end

  # Selection is ASYNC for the same reason discovery is: it stops the old
  # client, persists, restarts, and then waits for the replacement to reach
  # `:ready` — up to the 60s remote startup budget. Run inline in the event
  # handler it blocks the LiveView process, so the operator sees no spinner, no
  # error, and no re-render until it returns: a click that appears to do
  # nothing. The in-flight step is what makes the wait legible.
  defp start_workspace_selection(socket, picker, id, label) do
    case fetch_plugin(picker.plugin) do
      {:ok, plugin} ->
        opts = selection_opts(picker, id, label)

        socket
        |> assign(:resource_picker, %{picker | step: :selecting, error: nil})
        |> start_async({:resource_selection, picker.plugin}, fn ->
          RemoteSetup.select_workspace(plugin, opts)
        end)

      {:error, reason} ->
        assign(socket, :resource_picker, %{picker | step: :error, error: setup_error(reason)})
    end
  end

  # Success means the replacement client reached `:ready` — authenticated and
  # contract-checked — not that a config value was written.
  defp finish_workspace_selection(socket, name, result) do
    case socket.assigns.resource_picker do
      %{plugin: ^name} = picker -> settle_selection(socket, picker, result)
      _closed_or_replaced -> socket
    end
  end

  defp settle_selection(socket, _picker, :ok) do
    socket
    |> assign(:resource_picker, nil)
    |> refresh_report("Workspace selected.")
  end

  # Back to `:choose`, not `:error`: the workspace list is still valid and the
  # operator's next move is to retry or pick another one. `:error` is for a
  # discovery that produced no list at all.
  defp settle_selection(socket, picker, {:error, reason}) do
    assign(socket, :resource_picker, %{picker | step: :choose, error: setup_error(reason)})
  end

  defp selection_opts(picker, id, label) do
    [access_profile: picker.profile, workspace_id: id, workspace_label: label] ++
      remote_setup_opts()
  end

  defp fetch_plugin(name) do
    case PluginRegistry.find(name) do
      {:ok, plugin} -> {:ok, plugin}
      :error -> {:error, {:unknown_plugin, name}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp enable_or_connect_plugin(socket, %{auth: %{type: :oauth2}} = plugin) do
    start_plugin_auth_or_explain(socket, plugin)
  end

  defp enable_or_connect_plugin(socket, plugin) do
    case PluginConfig.enable(plugin.name) do
      {:ok, _snapshot} -> refresh_report(socket, "Plugin enabled.")
      {:error, reason} -> flash_error(socket, "Save failed: #{Redaction.format(reason)}")
    end
  end

  defp enable_registry_plugin(socket, name) do
    case PluginRegistry.find(name) do
      {:ok, plugin} -> enable_or_connect_plugin(socket, plugin)
      :error -> install_catalog_plugin(socket, name)
      {:error, reason} -> flash_error(socket, "Save failed: #{Redaction.format(reason)}")
    end
  end

  defp disable_registry_plugin(socket, name) do
    name
    |> PluginConfig.disable()
    |> save_config_result(socket, "Plugin disabled.")
  end

  # Computer use is NOT a registry plugin (it registers no tools, has no plugin.json),
  # so it never flows through find→enable. Enabling it = ensure the native sidecar
  # binary is present, then flip the feature flag. A dev_local build (or an already
  # downloaded binary) means `installed?` is already true → skip the fetch and just
  # flip the flag. Otherwise a fresh machine downloads the sidecar via the compux
  # library (`install_work`); `continue_after_install/2` flips the flag once it lands.
  defp enable_computer_use(socket) do
    if SidecarInstaller.installed?() do
      set_computer_use_feature(socket, true)
    else
      install_catalog_plugin(socket, SidecarInstaller.plugin_name())
    end
  end

  # Flips `[fermix_core.computer_use] enabled` so `ComputerUse.ready?/0` (tool
  # registration + the session supervisor) turns on/off. Re-reads the freshly
  # committed config first so a prior write isn't clobbered, then commits the
  # feature flag and asks for a restart (the accepted save+restart UX).
  defp set_computer_use_feature(socket, enabled?) do
    message =
      if enabled?,
        do: "Computer Use enabled. Restart to apply.",
        else: "Computer Use disabled. Restart to apply."

    socket
    |> assign_report(Wizard.report())
    |> save_answers([computer_use_enabled: enabled?], message, nil, restart_required?: true)
  end

  # Spawns the sidecar (as its own signed TCC identity) to raise the OS grant
  # dialogs, then refreshes the report so the permission pane re-probes. The prompts
  # are async, so a fresh grant may only show on the next probe.
  defp request_computer_use_permissions(socket) do
    case computer_use_grant_impl().() do
      {:ok, %{screen_capture: true, input_control: true}} ->
        refresh_report(socket, "macOS permissions granted.")

      {:ok, _partial} ->
        refresh_report(
          socket,
          "Approve the Screen Recording and Accessibility prompts, then the next " <>
            "computer-use action will use them."
        )

      {:error, reason} ->
        flash_error(socket, "Couldn't open the permission prompts: #{Redaction.format(reason)}")
    end
  end

  # --- iMessage (M54 §10.3, macOS only) ---

  # Whether this host has the channel at all. A seam only so a LiveView test
  # names the platform it means; production reads the host.
  defp imessage_available?,
    do: Application.get_env(:fermix_web, :imessage_macos?, IMessage.macos?())

  # Injectable so a LiveView test never spawns the helper or raises a real
  # prompt or dialog (the `:computer_use_grant_impl` seam).
  defp imessage_grant_impl,
    do: Application.get_env(:fermix_web, :imessage_grant_impl, &IMessageControl.grant/1)

  defp imessage_confirm_impl,
    do: Application.get_env(:fermix_web, :imessage_confirm_impl, &confirm_saved_recipients/0)

  # The policy a confirmation stores is built from the saved section, never
  # from the form: the helper confirms what the daemon will run with.
  defp confirm_saved_recipients do
    config = Application.get_env(:fermix_channels, :imessage, [])

    with {:ok, policy} <- IMessageControl.policy_for_config(config) do
      IMessageControl.policy_set(policy)
    end
  end

  # A grant or a confirmation refreshes the report, which rebuilds the channels
  # form; the operator stays on the card whose button they pressed.
  defp on_imessage_card(socket, update) do
    editing = socket.assigns.channels_form.editing
    socket = update.(socket)

    assign(socket, :channels_form, %{socket.assigns.channels_form | editing: editing})
  end

  # Off a Mac the form has no iMessage fields, and posted ones are ignored
  # rather than saved for a channel this host cannot run.
  defp put_imessage_answers(answers, _params, false), do: answers

  defp put_imessage_answers(answers, params, true) do
    answers
    |> maybe_put_string(:imessage_owner_user_id, params["imessage_owner_user_id"])
    |> put_imessage_guests(params["imessage_allowed_sender_ids"])
  end

  # A blank guests field is an answer ("no guests"), unlike every other field
  # here, so it is passed through rather than skipped.
  defp put_imessage_guests(answers, guests) when is_binary(guests),
    do: [{:imessage_allowed_sender_ids, guests} | answers]

  defp put_imessage_guests(answers, nil), do: answers

  defp imessage_grant_flash(socket, {:ok, %{full_disk_access: fda, automation: automation}}) do
    refresh_report(
      socket,
      "Fermix Messages: Full Disk Access #{grant_word(fda)}, Messages automation " <>
        "#{grant_word(automation)}."
    )
  end

  defp imessage_grant_flash(socket, {:error, :not_installed}),
    do: flash_error(socket, "Fermix Messages is not installed on this Mac yet.")

  defp imessage_grant_flash(socket, {:error, reason}),
    do: flash_error(socket, "Couldn't reach Fermix Messages: #{Redaction.format(reason)}")

  defp grant_word(:granted), do: "granted"
  defp grant_word(:not_determined), do: "not asked yet"
  defp grant_word(_denied_or_unknown), do: "not granted"

  defp imessage_confirm_flash(socket, {:ok, _confirmation}),
    do: refresh_report(socket, "Fermix may now message the recipients you saved.")

  defp imessage_confirm_flash(socket, {:error, {:helper_error, :policy_refused, _message}}),
    do: flash_info(socket, "The recipients were not confirmed: the dialog was cancelled.")

  defp imessage_confirm_flash(socket, {:error, {:helper_error, :owner_not_self, _message}}),
    do: flash_error(socket, "That is not a handle of the Messages account on this Mac.")

  defp imessage_confirm_flash(socket, {:error, {:helper_error, :owner_is_this_mac, _message}}),
    do:
      flash_error(
        socket,
        "Messages on this Mac is signed in as this address. Sign Messages in with a " <>
          "separate Apple ID for Fermix, then confirm again."
      )

  defp imessage_confirm_flash(socket, {:error, :owner_missing}),
    do: flash_error(socket, "Save your Apple ID or phone number for iMessage, then confirm.")

  defp imessage_confirm_flash(socket, {:error, reason}),
    do: flash_error(socket, "Couldn't confirm the recipients: #{Redaction.format(reason)}")

  # Injectable so a LiveView test never fires a real OS permission dialog (mirrors the
  # `:plugin_auth_runner` seam). Defaults to the real prompt.
  defp computer_use_grant_impl do
    Application.get_env(:fermix_web, :computer_use_grant_impl, &ComputerUse.request_permissions/0)
  end

  defp computer_use_plugin?(name), do: name == SidecarInstaller.plugin_name()

  # --- computer history (MILESTONE_32 §22.3, a native-driver feature, macOS-only) ---

  @computer_history_name "computer_history"

  defp computer_history_feature?(name), do: name == @computer_history_name

  # Enable = ensure the SHARED compux sidecar, then flip the flag. Independent of
  # computer-use: this card installs the sidecar itself if computer-use has not.
  defp enable_computer_history(socket, extra_answers) do
    if SidecarInstaller.installed?() do
      set_computer_history_feature(socket, true, extra_answers)
    else
      # Sidecar missing: persist the chosen apps and install the shared driver; the
      # operator re-enables from the card once the async install finishes (mirrors
      # computer-use). Flipping enabled before the driver exists would only refuse
      # at runtime. Both steps set a flash, so state one accurate message last —
      # otherwise the generic "Downloading the Computer Use helper…" install flash
      # wins and names the wrong feature.
      socket
      |> persist_computer_history_answers(extra_answers)
      |> install_catalog_plugin(SidecarInstaller.plugin_name(), :computer_history)
      |> flash_info(
        "Apps saved. Installing the capture driver; Computer History will turn on when it finishes."
      )
    end
  end

  defp set_computer_history_feature(socket, enabled?, extra_answers \\ []) do
    message =
      if enabled?,
        do: "Computer History enabled. Restart to apply.",
        else: "Computer History disabled. Restart to apply."

    socket
    |> assign_report(Wizard.report())
    |> save_answers(
      [computer_history_enabled: enabled?] ++ extra_answers,
      message,
      nil,
      restart_required?: true
    )
  end

  defp persist_computer_history_answers(socket, []), do: socket

  defp persist_computer_history_answers(socket, answers) do
    save_answers(
      socket,
      answers,
      "App selection saved. Finish installing the driver, then enable.",
      nil,
      restart_required?: false
    )
  end

  # Capture needs only the Accessibility grant (via the shared compux driver, so the
  # same TCC identity as computer-use). The prompt is async, so a fresh grant may
  # only show on the next probe.
  defp request_computer_history_permissions(socket) do
    case ComputerHistory.request_permissions() do
      {:ok, %{input_control: true}} ->
        refresh_report(socket, "Accessibility granted.")

      {:ok, _partial} ->
        refresh_report(
          socket,
          "Approve the Accessibility prompt, then restart to start capturing."
        )

      {:error, reason} ->
        flash_error(socket, "Couldn't open the Accessibility prompt: #{Redaction.format(reason)}")
    end
  end

  defp computer_history_card_state(snapshot) do
    cond do
      not computer_history_config_enabled?(snapshot) -> {false, :not_configured}
      ComputerHistory.operative?() and SidecarInstaller.installed?() -> {true, :ready}
      true -> {true, :partial}
    end
  end

  defp computer_history_config_enabled?(snapshot) do
    snapshot
    |> get_fermix_core(:computer_history)
    |> Keyword.get(:enabled, false) == true
  end

  # The card's data. Rendered ONLY on macOS (`ComputerHistory.macos?/0`); the
  # `apps` allowlist round-trips as a comma-separated string for a single clean
  # input, and the disclosure names the resolved summarizer provider (§22.4).
  defp computer_history_card(snapshot) do
    {enabled?, status} = computer_history_card_state(snapshot)
    config = get_fermix_core(snapshot, :computer_history)

    %{
      kind: :computer_history,
      name: @computer_history_name,
      display_name: "Computer History",
      description: "Passive activity memory from the apps you allow.",
      tooltip:
        "Opt-in activity memory from the apps you allow: window titles, and in browsers " <>
          "the page titles and addresses of every site you visit, plus typed text outside " <>
          "private windows. Passwords and secure fields are never captured. " <>
          computer_history_summarizer_sentence(),
      docs_url: "https://fermix.ai/docs/computer-history/",
      enabled?: enabled?,
      status: status,
      version: compux_version(),
      logo: @computer_history_logo_uri,
      app_count: length(Keyword.get(config, :apps, []))
    }
  end

  # --- app-allowlist picker (§22.7) --------------------------------------

  defp open_computer_history_picker(socket) do
    config =
      socket.assigns.report.wizard.config_snapshot
      |> get_fermix_core(:computer_history)

    selected = config |> Keyword.get(:apps, []) |> MapSet.new()

    picker = %{
      apps: installed_apps_impl().(),
      selected: selected,
      query: "",
      save_label: computer_history_save_label(config)
    }

    assign(socket, :computer_history_picker, picker)
  end

  # Honest about what Save does: it flips the flag only when already enabled (edit) or
  # when the shared driver is present; with the driver missing it saves + installs and
  # the operator enables on a second pass, so don't promise "enable".
  defp computer_history_save_label(config) do
    cond do
      ComputerHistoryConfig.enabled?(config) -> "Save"
      SidecarInstaller.installed?() -> "Save & enable"
      true -> "Save & install driver"
    end
  end

  # Injectable so tests supply a fixed app list instead of scanning the host.
  defp installed_apps_impl,
    do: Application.get_env(:fermix_web, :installed_apps_impl, &InstalledApps.list/0)

  defp update_computer_history_picker(socket, fun) do
    case socket.assigns.computer_history_picker do
      nil -> socket
      picker -> assign(socket, :computer_history_picker, fun.(picker))
    end
  end

  defp toggle_picker_app(picker, bundle) do
    selected =
      if MapSet.member?(picker.selected, bundle),
        do: MapSet.delete(picker.selected, bundle),
        else: MapSet.put(picker.selected, bundle)

    %{picker | selected: selected}
  end

  defp save_computer_history_picker(%{assigns: %{computer_history_picker: nil}} = socket),
    do: socket

  defp save_computer_history_picker(socket) do
    apps = socket.assigns.computer_history_picker.selected |> MapSet.to_list() |> Enum.sort()

    if apps == [] do
      flash_error(socket, "Pick at least one app before enabling Computer History.")
    else
      socket
      |> assign(:computer_history_picker, nil)
      |> enable_computer_history(computer_history_apps: Enum.join(apps, ", "))
    end
  end

  # "Off-device" is false when summarization runs on this Mac, so the local
  # summarizer gets its own sentence; every other posture names the destination
  # raw activity actually reaches (§22.3, §23.3).
  defp computer_history_summarizer_sentence do
    case ComputerHistoryConfig.summarizer() do
      :local ->
        "Summarized #{computer_history_summarizer_label(:local)}; off by default." <>
          computer_history_recall_sentence()

      remote ->
        "Summarized off-device by #{computer_history_summarizer_label(remote)}; off by default." <>
          computer_history_recall_sentence()
    end
  end

  # Where recall will actually surface once enabled (§9.4), in the Gate's own
  # words — no second wording, so this card, `/history status` and the doctor row
  # cannot describe one chain three ways (including which failover hops go quiet).
  # The posture is resolved against an ENABLED copy of the config because the card
  # is read BEFORE the enable act: the live posture would read "off" and disclose
  # nothing about chat.
  defp computer_history_recall_sentence do
    ComputerHistoryConfig.current()
    |> Keyword.put(:enabled, true)
    |> then(&ComputerHistoryGate.chain_posture(config: &1, surfaces?: true))
    |> ComputerHistoryGate.chain_posture_sentence()
    |> then(&" #{&1}")
  end

  # Where summarization runs, shown on the card so the operator sees exactly which
  # model reads their activity (§22.3): the on-device model, the pinned Tier-3
  # provider, or the resolved subagent tier (provider + model).
  defp computer_history_summarizer_label(:local), do: "on-device (local model)"
  defp computer_history_summarizer_label({:provider, provider}), do: to_string(provider)

  defp computer_history_summarizer_label(:default_provider) do
    provider =
      case ComputerHistoryConfig.default_summarizer_provider() do
        {:ok, p} -> to_string(p)
        {:error, _reason} -> "your default provider"
      end

    case Keyword.get(ComputerHistoryConfig.default_summarizer_route_opts(), :model) do
      nil -> provider
      model -> "#{provider} · #{model}"
    end
  end

  defp connect_plugin(socket, name) do
    case PluginRegistry.find(name) do
      {:ok, plugin} -> start_plugin_auth_or_explain(socket, plugin)
      :error -> flash_error(socket, "Plugin not found: #{name}")
      {:error, reason} -> flash_error(socket, Redaction.format(reason))
    end
  end

  defp start_plugin_auth_or_explain(socket, plugin) do
    cond do
      missing_plugin_client_config?(plugin) ->
        provider = oauth_display_name(plugin.auth.provider)

        flash_error(
          socket,
          "Save a #{provider} OAuth client first, then connect #{plugin.display_name}."
        )

      plugin_auth_running?(socket, plugin.name) ->
        flash_info(socket, "#{plugin.display_name} sign-in is already open.")

      true ->
        start_plugin_auth(socket, plugin)
    end
  end

  defp start_plugin_auth(socket, plugin) do
    parent = self()

    task =
      Task.Supervisor.async_nolink(FermixCore.TaskSupervisor, fn ->
        plugin_auth_runner().(plugin.name,
          opener: plugin_auth_opener(parent, plugin.name),
          puts: fn _message -> :ok end
        )
      end)

    tasks = Map.put(socket.assigns.plugin_auth_tasks, task.ref, plugin_auth_task(plugin))

    socket
    |> assign(:plugin_auth_tasks, tasks)
    |> assign(:plugin_auth_url, nil)
    |> flash_info("Opening #{plugin.display_name} sign-in.")
  end

  defp plugin_auth_runner do
    Application.get_env(:fermix_web, :plugin_auth_runner, &PluginAuth.login/2)
  end

  defp plugin_auth_opener(parent, name) do
    fn url ->
      send(parent, {:plugin_auth_url, name, url})
      :ok
    end
  end

  defp plugin_auth_task(plugin), do: %{name: plugin.name, display_name: plugin.display_name}

  defp plugin_auth_running?(socket, name) do
    socket.assigns.plugin_auth_tasks
    |> Map.values()
    |> Enum.any?(&(&1.name == name))
  end

  defp finish_plugin_auth(socket, task, tasks, {:ok, _entry}) do
    socket
    |> assign(:plugin_auth_tasks, tasks)
    |> assign(:plugin_auth_url, nil)
    |> refresh_report("#{task.display_name} connected.")
  end

  defp finish_plugin_auth(socket, task, tasks, {:error, reason}) do
    fail_plugin_auth(socket, task, tasks, reason)
  end

  defp fail_plugin_auth(socket, task, tasks, reason) do
    socket
    |> assign(:plugin_auth_tasks, tasks)
    |> assign(:plugin_auth_url, nil)
    |> flash_error(plugin_auth_failure(task, reason))
  end

  # The provider refused the saved sign-in client: the flash names the fix in
  # the words every surface uses, never the vendor's body.
  defp plugin_auth_failure(_task, {:oauth_client_rejected, detail}),
    do: ClientRejection.sentence(detail)

  defp plugin_auth_failure(task, reason), do: sign_in_failure(task.display_name, reason)

  # Another Fermix process held the account's profile lock past the wait, and
  # nothing was spent: the flash says to retry rather than naming the reason.
  defp sign_in_failure(_label, :profile_busy), do: Store.busy_sentence()
  defp sign_in_failure(_label, {:device_role, sentence}), do: sentence

  # A Claude Code import's own failure, in the words every surface uses.
  defp sign_in_failure("Anthropic", reason) when AnthropicLogin.is_import_failure(reason),
    do: AnthropicLogin.failure_sentence(reason)

  defp sign_in_failure(label, reason),
    do: "#{label} sign-in failed: #{Redaction.format(reason)}"

  defp maybe_clear_plugin_auth_url(socket, name, url) do
    case socket.assigns.plugin_auth_url do
      %{name: ^name, url: ^url} -> assign(socket, :plugin_auth_url, nil)
      _other -> socket
    end
  end

  defp plugin_auth_url_timeout_ms do
    case Application.get_env(:fermix_web, :plugin_auth_url_timeout_ms) do
      value when is_integer(value) and value > 0 -> value
      _other -> @default_plugin_auth_url_timeout_ms
    end
  end

  defp missing_plugin_client_config?(%{auth: %{type: :oauth2, provider: provider}})
       when provider in @oauth_client_providers do
    config = PluginConfig.oauth_provider(provider)
    blank?(Keyword.get(config, :client_id)) or blank?(Keyword.get(config, :client_secret))
  end

  defp missing_plugin_client_config?(_plugin), do: false

  defp plugin_display_name(name) do
    case PluginRegistry.find(name) do
      {:ok, plugin} -> plugin.display_name
      _other -> name
    end
  end

  # --- catalog install (§11: enable on a not-installed card = install first) -

  # `on_done` records WHICH feature requested this install, so completion
  # continues the feature the operator actually consented to. The shared compux
  # driver is installed by both the Computer Use card and the Computer History
  # picker — keying completion on the plugin name alone once enabled Computer
  # Use (mouse/keyboard control) for an operator who had only consented to
  # Computer History.
  defp install_catalog_plugin(socket, name, on_done \\ :plugin) do
    if plugin_install_running?(socket, name) do
      flash_info(socket, "#{name} install is already running.")
    else
      start_plugin_install(socket, name, on_done)
    end
  end

  defp plugin_install_running?(socket, name) do
    socket.assigns.plugin_install_tasks
    |> Map.values()
    |> Enum.any?(&(&1.name == name))
  end

  defp start_plugin_install(socket, name, on_done) do
    {work, message} = install_work(name)
    task = Task.Supervisor.async_nolink(FermixCore.TaskSupervisor, work)
    entry = %{name: name, on_done: on_done}
    tasks = Map.put(socket.assigns.plugin_install_tasks, task.ref, entry)

    socket
    |> assign(:plugin_install_tasks, tasks)
    |> flash_info(message)
  end

  # Computer-use installs its native helper via the compux library — a direct,
  # sha256-verified download of the compux release binary, NOT the signed plugin
  # catalog. Every other plugin uses the catalog pipeline. Both return the same
  # {:ok, _} | {:error, reason} shape, so the finish/continue machinery is shared.
  defp install_work(name) do
    if computer_use_plugin?(name) do
      {computer_use_installer(), "Downloading the Computer Use helper…"}
    else
      opts = plugins_dist_opts()

      {fn -> DistInstaller.run_install(name, opts) end,
       "Installing #{name} from the plugin catalog…"}
    end
  end

  # Injectable so a LiveView test never downloads the compux binary (mirrors the
  # `:meetbot_installer` seam). Defaults to the real sha256-verified download.
  defp computer_use_installer do
    Application.get_env(:fermix_web, :computer_use_installer, &SidecarInstaller.install/0)
  end

  defp finish_plugin_install(socket, task, tasks, {:ok, _status}) do
    socket
    |> assign(:plugin_install_tasks, tasks)
    |> continue_after_install(task)
  end

  defp finish_plugin_install(socket, task, tasks, {:error, reason}) do
    fail_plugin_install(socket, task, tasks, reason)
  end

  defp fail_plugin_install(socket, task, tasks, reason) do
    # Use the card's display name ("Computer Use"), not the raw registry name
    # ("computer_use_sidecar"), so the one place a user sees an error matches the
    # card they clicked — including when the shared driver was installing for
    # the Computer History card.
    display =
      if Map.get(task, :on_done) == :computer_history,
        do: "Computer History (capture driver)",
        else: card_display_name(task.name, task.name)

    socket
    |> assign(:plugin_install_tasks, tasks)
    |> flash_error("#{display} install failed: #{install_error(reason)}")
  end

  # Install done — continue with the same enable/connect sequence an installed
  # card uses. Config.commit hot-applies via Runtime.reload inside the daemon.
  # The computer-use sidecar never registers as a plugin (no tools), so after its
  # binary lands we flip the feature flag — the one the requesting card asked
  # for. A Computer History-initiated driver install must NEVER flip Computer
  # Use on (the apps were persisted before the install started, so enabling
  # completes the operator's original consent, nothing more).
  defp continue_after_install(socket, %{name: name} = task) do
    cond do
      computer_use_plugin?(name) and Map.get(task, :on_done) == :computer_history ->
        set_computer_history_feature(socket, true)

      computer_use_plugin?(name) ->
        set_computer_use_feature(socket, true)

      true ->
        continue_registry_plugin_after_install(socket, name)
    end
  end

  defp continue_registry_plugin_after_install(socket, name) do
    case PluginRegistry.find(name) do
      {:ok, plugin} ->
        enable_or_connect_plugin(socket, plugin)

      :error ->
        flash_error(socket, "#{name} installed but did not register; check the daemon logs.")

      {:error, reason} ->
        flash_error(socket, "Save failed: #{Redaction.format(reason)}")
    end
  end

  # Per-stage install error prose (§6) — same vocabulary as the CLI dist verbs.
  defp install_error({:download_failed, _reason, _url}), do: "download failed (network)."
  defp install_error({:download_status, status, _url}), do: "download failed (HTTP #{status})."
  defp install_error({:sha256_mismatch, _details}), do: "checksum mismatch; refusing."

  defp install_error({:verification_failed, :cosign_not_installed}),
    do: "cosign not found; install it to verify plugin signatures (e.g. `brew install cosign`)."

  defp install_error({:verification_failed, _reason}), do: "signature invalid; refusing."

  defp install_error({:incompatible, {:needs_newer_core, :min_core_version, floor}}),
    do: "needs Fermix ≥ #{floor}; update Fermix first."

  defp install_error({:incompatible, {:needs_newer_core, :plugin_api, api}}),
    do: "needs a newer Fermix (plugin API #{api}); update Fermix first."

  defp install_error({:incompatible, {:plugin_too_old, :plugin_api, _api}}),
    do: "built for an older Fermix; awaiting a plugin update."

  defp install_error({:yanked, name, version}),
    do: "#{name} #{version} was yanked; not installing."

  defp install_error({:unknown_plugin, _name}),
    do: "not in the plugin catalog; update Fermix to get the latest catalog."

  defp install_error({:no_build_for_target, target}), do: "no build for this machine (#{target})."

  # Computer-use (compux library) download errors.
  defp install_error({:no_checksum_for_target, _target}),
    do: "the Computer Use helper hasn't been published for this platform yet."

  defp install_error({:checksum_mismatch, _details}), do: "checksum mismatch; refusing."
  defp install_error({:http_status, status}), do: "download failed (HTTP #{status})."
  defp install_error({:http_error, _reason}), do: "download failed (network or timeout)."
  defp install_error({:untar, _reason}), do: "the downloaded Computer Use archive was invalid."

  defp install_error({:binary_not_in_archive, _name}),
    do: "the downloaded Computer Use archive was invalid."

  defp install_error({:unsupported_target, os, arch}),
    do: "no Computer Use build for this machine (#{os}-#{arch})."

  defp install_error({:unsupported_os, _os}),
    do: "Computer Use isn't supported on this operating system."

  defp install_error({:unsupported_arch, _arch}),
    do: "Computer Use isn't supported on this CPU architecture."

  defp install_error(reason), do: Redaction.format(reason)

  defp plugins_dist_opts do
    Application.get_env(:fermix_core, :plugins_dist_opts, [])
  end

  defp plugin_install_names(tasks), do: tasks |> Map.values() |> Enum.map(& &1.name)

  defp finish_task(socket, ref, result) do
    cond do
      Map.has_key?(socket.assigns.plugin_install_tasks, ref) ->
        {task, tasks} = Map.pop(socket.assigns.plugin_install_tasks, ref)
        Process.demonitor(ref, [:flush])
        finish_plugin_install(socket, task, tasks, result)

      Map.has_key?(socket.assigns.plugin_auth_tasks, ref) ->
        {task, tasks} = Map.pop(socket.assigns.plugin_auth_tasks, ref)
        finish_known_plugin_auth(socket, ref, task, tasks, result)

      Map.has_key?(socket.assigns.xai_auth_tasks, ref) ->
        finish_xai_auth_task(socket, ref, result)

      chatgpt_auth_ref?(socket, ref) ->
        finish_chatgpt_auth_task(socket, ref, result)

      true ->
        socket
    end
  end

  defp finish_known_plugin_auth(socket, ref, task, tasks, result) do
    Process.demonitor(ref, [:flush])
    finish_plugin_auth(socket, task, tasks, result)
  end

  defp fail_task(socket, ref, reason) do
    cond do
      Map.has_key?(socket.assigns.plugin_install_tasks, ref) ->
        {task, tasks} = Map.pop(socket.assigns.plugin_install_tasks, ref)
        fail_plugin_install(socket, task, tasks, reason)

      Map.has_key?(socket.assigns.plugin_auth_tasks, ref) ->
        {task, tasks} = Map.pop(socket.assigns.plugin_auth_tasks, ref)
        fail_plugin_auth(socket, task, tasks, reason)

      Map.has_key?(socket.assigns.xai_auth_tasks, ref) ->
        fail_xai_auth_task(socket, ref, reason)

      chatgpt_auth_ref?(socket, ref) ->
        fail_chatgpt_auth_task(socket, reason)

      true ->
        socket
    end
  end

  # A completed OAuth connection in setup means the user chose this provider, so
  # persist it as primary now. Otherwise the credential is stored but the config
  # pointer the end-of-setup probe and runtime routing resolve through
  # PrimaryConfig.primary/0 is set only if a later "Save provider" submit happens
  # to carry the selection — the gap that left a freshly-connected Codex provider
  # reported "not configured". Idempotent with that save; Wizard.mark_primary
  # reads the current snapshot so an auth_mode the login flow just wrote stays.
  defp connect_oauth_provider(socket, provider, message) do
    case Wizard.mark_primary(provider) do
      {:ok, _report} ->
        refresh_report_preserving_provider_form(socket, message)

      {:error, reason} ->
        flash_error(
          socket,
          "#{provider} connected, but setting it as the primary provider failed: " <>
            Redaction.format(reason)
        )
    end
  end

  defp refresh_report_preserving_provider_form(socket, message) do
    socket
    |> assign_report(Wizard.report(), socket.assigns.provider_form)
    |> flash_info(message)
  end

  # --- xAI (Grok) loopback OAuth ---------------------------------------------

  defp start_xai_auth(socket) do
    parent = self()

    task =
      Task.Supervisor.async_nolink(FermixCore.TaskSupervisor, fn -> run_xai_login(parent) end)

    tasks = Map.put(socket.assigns.xai_auth_tasks, task.ref, %{display_name: "Grok"})

    socket
    |> assign(:xai_auth_tasks, tasks)
    |> assign(:xai_auth_url, nil)
    |> flash_info("Opening Grok sign-in.")
  end

  # Connecting also switches the config route to OAuth — a stored token is inert
  # until [providers.xai].auth_mode = oauth. Both land before we report success.
  defp run_xai_login(parent) do
    with {:ok, entry} <-
           xai_login_runner().(opener: xai_auth_opener(parent), puts: fn _msg -> :ok end),
         {:ok, _report} <- Wizard.set_provider_auth_mode(:xai, :oauth) do
      {:ok, entry}
    end
  end

  defp xai_login_runner do
    Application.get_env(:fermix_web, :xai_login_runner, &XAILogin.login/1)
  end

  defp xai_auth_opener(parent) do
    fn url ->
      send(parent, {:xai_auth_url, url})
      :ok
    end
  end

  defp finish_xai_auth_task(socket, ref, result) do
    case Map.pop(socket.assigns.xai_auth_tasks, ref) do
      {nil, _tasks} -> socket
      {task, tasks} -> finish_known_xai_auth(socket, ref, task, tasks, result)
    end
  end

  defp finish_known_xai_auth(socket, ref, task, tasks, result) do
    Process.demonitor(ref, [:flush])
    finish_xai_auth(socket, task, tasks, result)
  end

  defp finish_xai_auth(socket, task, tasks, {:ok, _entry}) do
    socket
    |> assign(:xai_auth_tasks, tasks)
    |> assign(:xai_auth_url, nil)
    |> assign(:restart_pending?, true)
    |> connect_oauth_provider(
      :xai,
      "#{task.display_name} OAuth connected. Restart the daemon to apply."
    )
  end

  defp finish_xai_auth(socket, task, tasks, {:error, reason}) do
    fail_xai_auth(socket, task, tasks, reason)
  end

  defp fail_xai_auth_task(socket, ref, reason) do
    case Map.pop(socket.assigns.xai_auth_tasks, ref) do
      {nil, _tasks} -> socket
      {task, tasks} -> fail_xai_auth(socket, task, tasks, reason)
    end
  end

  defp fail_xai_auth(socket, task, tasks, reason) do
    socket
    |> assign(:xai_auth_tasks, tasks)
    |> assign(:xai_auth_url, nil)
    |> flash_error(sign_in_failure(task.display_name, reason))
  end

  defp xai_auth_running?(tasks), do: map_size(tasks) > 0

  defp maybe_clear_xai_auth_url(socket, url) do
    if socket.assigns.xai_auth_url == url do
      assign(socket, :xai_auth_url, nil)
    else
      socket
    end
  end

  defp xai_auth_summary, do: oauth_profile_summary(Store.profile(:xai))

  # --- Sign in with ChatGPT (M57): how OpenAI Codex signs in -----------------
  # One sign-in at a time. `Auth.ChatGPT` owns every rule (consent, the plan
  # scope, revocation, the sentences) and `Setup.LiveModel` the model check;
  # this orchestrates.

  defp chatgpt_auth_view(summary, task, url, notice?, signing_out?) do
    Map.merge(summary, %{
      running?: task != nil,
      url: url,
      notice?: notice?,
      signing_out?: signing_out?
    })
  end

  defp start_chatgpt_auth(socket) do
    parent = self()
    runner = chatgpt_login_runner()

    task =
      Task.Supervisor.async_nolink(FermixCore.TaskSupervisor, fn ->
        runner.(opener: chatgpt_auth_opener(parent), puts: fn _message -> :ok end)
      end)

    socket
    |> assign(:chatgpt_auth_task, task)
    |> assign(:chatgpt_auth_url, nil)
    |> flash_info("Opening ChatGPT sign-in.")
  end

  defp chatgpt_login_runner do
    Application.get_env(:fermix_web, :chatgpt_login_runner, &ChatGPT.login/1)
  end

  defp chatgpt_logout_runner do
    Application.get_env(:fermix_web, :chatgpt_logout_runner, &ChatGPT.logout/1)
  end

  defp chatgpt_auth_opener(parent) do
    fn url ->
      send(parent, {:chatgpt_auth_url, url})
      :ok
    end
  end

  # The link is shown while the sign-in that minted it waits: a url from an
  # attempt cancelled meanwhile opens nothing.
  defp show_chatgpt_auth_url(%{assigns: %{chatgpt_auth_task: nil}} = socket, _url), do: socket

  defp show_chatgpt_auth_url(socket, url) do
    socket
    |> assign(:chatgpt_auth_url, url)
    |> push_event("chatgpt-auth-open", %{url: url})
  end

  defp paste_chatgpt_callback(socket, ""),
    do: flash_error(socket, "Paste the address your browser ended on.")

  defp paste_chatgpt_callback(%{assigns: %{chatgpt_auth_task: nil}} = socket, _url),
    do: flash_error(socket, "No ChatGPT sign-in is waiting. Continue with ChatGPT first.")

  defp paste_chatgpt_callback(socket, url) do
    :ok = ChatGPT.paste_callback(socket.assigns.chatgpt_auth_task.pid, url)
    flash_info(socket, "Checking the pasted address.")
  end

  # A reply that landed before the cancel is the sign-in's real outcome, and a
  # sign-in that died on its own failed; only a live one is cancelled.
  defp cancel_chatgpt_auth(%{assigns: %{chatgpt_auth_task: nil}} = socket), do: socket

  defp cancel_chatgpt_auth(socket) do
    outcome = Task.shutdown(socket.assigns.chatgpt_auth_task, :brutal_kill)
    socket = clear_chatgpt_auth(socket)

    case outcome do
      {:ok, result} -> finish_chatgpt_auth(socket, result)
      {:exit, reason} -> finish_chatgpt_auth(socket, {:error, reason})
      nil -> flash_info(socket, "ChatGPT sign-in cancelled.")
    end
  end

  defp chatgpt_auth_ref?(%{assigns: %{chatgpt_auth_task: %Task{ref: ref}}}, ref), do: true
  defp chatgpt_auth_ref?(_socket, _ref), do: false

  defp finish_chatgpt_auth_task(socket, ref, result) do
    Process.demonitor(ref, [:flush])
    socket |> clear_chatgpt_auth() |> finish_chatgpt_auth(result)
  end

  defp fail_chatgpt_auth_task(socket, reason) do
    socket |> clear_chatgpt_auth() |> finish_chatgpt_auth({:error, reason})
  end

  # Every end of a sign-in re-reads the registration, so the card shows what
  # the attempt left behind whichever way it ended.
  defp clear_chatgpt_auth(socket) do
    socket
    |> assign(:chatgpt_auth_task, nil)
    |> assign(:chatgpt_auth_url, nil)
    |> assign(:chatgpt_auth, ChatGPT.summary())
  end

  # Plan usage granted: OpenAI Codex gets a model its live list offers, because
  # its route refuses one it cannot run, then becomes primary (the OAuth
  # exception, O7).
  defp finish_chatgpt_auth(socket, {:ok, %{plan_usage: :on}}) do
    model = ensure_codex_model(socket.assigns.report.wizard)

    socket
    |> assign(:chatgpt_notice?, true)
    |> connect_oauth_provider(:openai_codex, codex_connected_message(model))
    |> show_codex_model(model)
  end

  # Signed in without plan usage: shown, but never primary and no model (D7).
  defp finish_chatgpt_auth(socket, {:ok, %{plan_usage: :off}}) do
    refresh_report_preserving_provider_form(socket, ChatGPT.failure_sentence(:plan_usage_off))
  end

  defp finish_chatgpt_auth(socket, {:error, reason}),
    do: flash_error(socket, ChatGPT.failure_sentence(reason))

  # The web's listing seam feeds the one model check every sign-in door runs.
  defp ensure_codex_model(wizard) do
    impl = ModelSource.listing_impl()

    case admit_provider_action() do
      :ok -> LiveModel.ensure(:openai_codex, listing: &impl.live_models/2, wizard: wizard)
      {:error, {:device_role, sentence}} -> {:error, sentence}
    end
  end

  defp codex_connected_message({:ok, %{changed?: true, model: slug}}),
    do: "#{codex_label()} connected. Its model is now #{slug}."

  defp codex_connected_message(_model), do: "#{codex_label()} connected."

  defp codex_label, do: Descriptor.fetch!(:openai_codex).label

  defp show_codex_model(socket, {:error, sentence}), do: flash_error(socket, sentence)
  defp show_codex_model(socket, {:ok, %{changed?: false}}), do: socket

  # The preserved form still carries the model the sign-in started from.
  defp show_codex_model(socket, {:ok, %{changed?: true, model: slug}}) do
    case socket.assigns.provider_form do
      %{provider: :openai_codex} = form ->
        assign(socket, :provider_form, %{form | default_model: slug})

      _other ->
        socket
    end
  end

  defp start_chatgpt_logout(socket) do
    runner = chatgpt_logout_runner()

    socket
    |> assign(:chatgpt_signing_out?, true)
    |> start_async(:chatgpt_logout, fn -> runner.([]) end)
  end

  defp finish_chatgpt_logout(socket, result) do
    socket
    |> assign(:chatgpt_signing_out?, false)
    |> chatgpt_logout_outcome(result)
  end

  defp chatgpt_logout_outcome(socket, {:ok, %{revoked: revoked?}}) do
    message =
      if revoked?,
        do: "Signed out of ChatGPT.",
        else: ChatGPT.failure_sentence(:revoke_not_confirmed)

    socket
    |> assign(:chatgpt_notice?, false)
    |> refresh_report_preserving_provider_form(message)
  end

  defp chatgpt_logout_outcome(socket, {:error, reason}),
    do: flash_error(socket, ChatGPT.failure_sentence(reason))

  # --- Claude Code import (off the page's process, no loopback) --------------

  # The read can wait on the login keychain's prompt for as long as a pushed
  # event waits for its reply, and the browser reloads the page when that wait
  # runs out, so the import answers the page through `handle_async/3`.
  defp start_anthropic_import(socket) do
    impl = anthropic_login_impl()

    socket
    |> assign(:anthropic_importing?, true)
    |> start_async(:anthropic_import, fn -> impl.import_claude_code() end)
  end

  defp connect_anthropic(socket, login_result) do
    with {:ok, _entry} <- login_result,
         {:ok, _report} <- Wizard.set_provider_auth_mode(:anthropic, :oauth) do
      socket
      |> assign(:restart_pending?, true)
      |> connect_oauth_provider(
        :anthropic,
        "Anthropic OAuth connected. Restart the daemon to apply."
      )
    else
      {:error, reason} ->
        flash_error(socket, sign_in_failure("Anthropic", reason))
    end
  end

  defp anthropic_auth_summary, do: oauth_profile_summary(Store.profile(:anthropic))

  defp exit_kind({%{__exception__: true, __struct__: module}, _stacktrace}), do: inspect(module)
  defp exit_kind(reason) when is_atom(reason), do: inspect(reason)
  defp exit_kind(_reason), do: "an exit"

  defp anthropic_login_impl do
    Application.get_env(:fermix_web, :anthropic_login_impl, AnthropicLogin)
  end

  # Asked on every report (mount and each save) in this process, so it asks
  # only whether a Claude Code login exists, which reads no secret and raises
  # no keychain prompt, and only while Anthropic is the active provider.
  defp anthropic_import_available?(snapshot) do
    current_provider(snapshot) == :anthropic and anthropic_login_impl().claude_code_present?()
  end

  # Shared connected/error read for the oauth profiles: a missing auth file or
  # missing provider is "not connected, no error".
  defp oauth_profile_summary(profile) do
    case Store.read(profile) do
      {:ok, entry} ->
        %{connected?: true, stale?: TokenExpiry.stale?(entry.expires_at), error: nil}

      {:error, reason} ->
        %{connected?: false, error: oauth_store_error(reason)}
    end
  rescue
    error in ArgumentError ->
      %{connected?: false, error: Exception.message(error)}
  end

  defp oauth_store_error(:no_auth_file), do: nil
  defp oauth_store_error({:provider_missing, _provider}), do: nil
  defp oauth_store_error(reason), do: Redaction.format(reason)

  defp parse_auth_mode_field("api_key", _default), do: :api_key
  defp parse_auth_mode_field("oauth", _default), do: :oauth
  defp parse_auth_mode_field(_other, default), do: default

  # Every descriptor setup field (secrets and plain fields alike) submits
  # under its answer-key name; blank values are dropped (keep-existing).
  defp put_provider_field_answers(answers, params) do
    Enum.reduce(Descriptor.all(), answers, fn descriptor, acc ->
      Enum.reduce(descriptor.setup_fields, acc, fn field, inner ->
        maybe_put_string(inner, field.key, params[Atom.to_string(field.key)])
      end)
    end)
  end

  # The radio submits one `auth_mode` for the currently selected provider;
  # route it to the per-provider answer key (only multi-auth-mode
  # descriptors expose the picker). Compile-time map — no runtime atom
  # creation from user input.
  @auth_mode_answer_keys FermixCore.Providers.Descriptor.all()
                         |> Enum.filter(&FermixCore.Providers.Descriptor.multi_auth_mode?/1)
                         |> Map.new(&{Atom.to_string(&1.id), :"#{&1.id}_auth_mode"})

  defp put_auth_mode_answer(answers, provider, mode) do
    case Map.fetch(@auth_mode_answer_keys, provider) do
      {:ok, answer_key} -> maybe_put_string(answers, answer_key, mode)
      :error -> answers
    end
  end

  # A pasted Anthropic setup token is stored to the auth store as part of "Save
  # provider" (no separate button); blank keeps the existing token. The radio
  # already routes auth_mode = oauth through `put_auth_mode_answer`.
  defp maybe_store_anthropic_setup_token(%{
         "provider" => "anthropic",
         "auth_mode" => "oauth",
         "anthropic_setup_token" => token
       }) do
    case String.trim(token || "") do
      "" ->
        :ok

      # Storing the token is a sign-in, refused on a device before anything is stored.
      trimmed ->
        with :ok <- admit_provider_action(),
             do: store_result(anthropic_login_impl().store_setup_token(trimmed))
    end
  end

  defp maybe_store_anthropic_setup_token(_params), do: :ok

  defp store_result(:ok), do: :ok
  defp store_result({:ok, _entry}), do: :ok
  defp store_result({:error, reason}), do: {:error, reason}

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: false

  # Primary flag first, legacy agent.provider as migration input. Multiple
  # hand-edited primaries map to the default so the setup page stays usable
  # as the repair surface.
  defp current_provider(snapshot) do
    chosen =
      PrimaryConfig.chosen_in(
        get_fermix_core(snapshot, :providers),
        get_fermix_core(snapshot, :agent)
      )

    case chosen do
      {:ok, provider} -> normalize_provider(provider)
      {:error, :multiple_primary} -> normalize_provider(nil)
    end
  end

  defp get_fermix_core(snapshot, key) do
    snapshot |> Map.get(:fermix_core, []) |> Keyword.get(key, [])
  end

  defp normalize_provider(provider) when is_atom(provider) and not is_nil(provider) do
    if provider in Descriptor.ids(), do: provider, else: :openai
  end

  defp normalize_provider(provider) when is_binary(provider) do
    Enum.find(Descriptor.ids(), :openai, &(Atom.to_string(&1) == provider))
  end

  defp normalize_provider(_provider), do: :openai

  defp parse_provider_field(value, default) when is_binary(value) do
    Enum.find(Descriptor.ids(), default, &(Atom.to_string(&1) == value))
  end

  defp parse_provider_field(_value, default), do: default

  defp parse_channel_field("telegram", _default), do: :telegram
  defp parse_channel_field("whatsapp", _default), do: :whatsapp
  defp parse_channel_field("discord", _default), do: :discord
  defp parse_channel_field("slack", _default), do: :slack
  defp parse_channel_field("signal", _default), do: :signal
  defp parse_channel_field("imessage", _default), do: :imessage
  defp parse_channel_field("acp", _default), do: :acp
  defp parse_channel_field("mobile", _default), do: :mobile
  defp parse_channel_field(_, default), do: default

  defp parse_effort_field(field, default) do
    case ReasoningEffort.parse(field) do
      {:ok, level} -> level
      :error -> default
    end
  end

  defp parse_sandbox_mode("strict", _default), do: :strict
  defp parse_sandbox_mode("standard", _default), do: :standard
  defp parse_sandbox_mode("open", _default), do: :open
  defp parse_sandbox_mode(_value, default), do: default

  defp parse_sandbox_profile("bare", _default), do: :bare
  defp parse_sandbox_profile("assistant", _default), do: :assistant
  defp parse_sandbox_profile("extended", _default), do: :extended
  defp parse_sandbox_profile(_value, default), do: default

  defp normalize_search_backend(nil), do: :duckduckgo
  defp normalize_search_backend(:duckduckgo), do: :duckduckgo
  defp normalize_search_backend(:tavily), do: :tavily
  defp normalize_search_backend(:exa), do: :exa
  defp normalize_search_backend(:parallel), do: :parallel
  defp normalize_search_backend(:brave), do: :brave
  defp normalize_search_backend(:perplexity), do: :perplexity
  defp normalize_search_backend(:firecrawl), do: :firecrawl
  defp normalize_search_backend("duckduckgo"), do: :duckduckgo
  defp normalize_search_backend("tavily"), do: :tavily
  defp normalize_search_backend("exa"), do: :exa
  defp normalize_search_backend("parallel"), do: :parallel
  defp normalize_search_backend("brave"), do: :brave
  defp normalize_search_backend("perplexity"), do: :perplexity
  defp normalize_search_backend("firecrawl"), do: :firecrawl
  defp normalize_search_backend(_value), do: :duckduckgo

  # Image generation has no keyless default, so the form defaults its selection
  # to OpenAI (most operators already hold an OpenAI key from the Provider tab).
  # Nothing is written to config until the operator saves the Media tab.
  defp normalize_image_backend(nil), do: :openai
  defp normalize_image_backend(:openai), do: :openai
  defp normalize_image_backend(:xai), do: :xai
  defp normalize_image_backend(:google), do: :google
  defp normalize_image_backend("openai"), do: :openai
  defp normalize_image_backend("xai"), do: :xai
  defp normalize_image_backend("google"), do: :google
  defp normalize_image_backend(_value), do: :openai

  # Transcription has no keyless default; the form defaults to OpenAI (most
  # operators already hold an OpenAI key). Nothing is written until the operator
  # saves the Transcription tab. The on-device `local` backend is not offered
  # here (it ships in a later phase).
  defp normalize_transcription_backend(nil), do: :openai
  defp normalize_transcription_backend(:openai), do: :openai
  defp normalize_transcription_backend(:xai), do: :xai
  defp normalize_transcription_backend(:deepgram), do: :deepgram
  defp normalize_transcription_backend(:local), do: :local
  defp normalize_transcription_backend("openai"), do: :openai
  defp normalize_transcription_backend("xai"), do: :xai
  defp normalize_transcription_backend("deepgram"), do: :deepgram
  defp normalize_transcription_backend("local"), do: :local
  defp normalize_transcription_backend(_value), do: :openai

  defp parse_env_allow(value) when is_binary(value) do
    value
    |> String.split([",", "\n"], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp parse_int(value, default) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} -> int
      _other -> default
    end
  end

  defp parse_int(_value, default), do: default

  defp present_or(nil, default), do: default
  defp present_or("", default), do: default
  defp present_or(value, _default) when is_binary(value), do: value

  defp provider_block(snapshot, provider) do
    snapshot
    |> get_fermix_core(:providers)
    |> Keyword.get(provider, [])
  end

  defp secret_set?(config, key), do: config |> Keyword.get(key) |> present?()
  defp channel_enabled?(config, default), do: Keyword.get(config, :enabled, default) == true

  defp present?(nil), do: false
  defp present?(""), do: false
  defp present?("@keyring"), do: false
  defp present?("@file"), do: false
  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(value) when is_list(value), do: value != []
  defp present?(_), do: true

  # A toggle posts a hidden "false" ahead of its checked "true"; the last value
  # wins, so anything other than the literal "true" is off.
  defp checked?("true"), do: true
  defp checked?(_value), do: false

  defp maybe_put_string(answers, _key, nil), do: answers
  defp maybe_put_string(answers, _key, ""), do: answers

  defp maybe_put_string(answers, key, value) when is_binary(value) do
    if String.trim(value) == "" do
      answers
    else
      [{key, value} | answers]
    end
  end

  # The harness default-vendor <select> is rendered only when BOTH vendor CLIs
  # are detected, so its param is present exactly when the operator could choose.
  # Pass it through even when blank ("" = no preference) so the wizard clears an
  # existing pin; absence (selector not rendered) preserves it (design §7.4).
  defp maybe_put_harness_vendor(answers, params) do
    case Map.fetch(params, "harness_default_vendor") do
      {:ok, value} when is_binary(value) -> [{:harness_default_vendor, value} | answers]
      _absent -> answers
    end
  end

  # The harness consent toggle (design §22). A hidden "false" input pairs with the
  # checkbox so the param is present both ways — checked posts "true", unchecked
  # posts "false" — letting the operator both grant and revoke consent from the
  # card. Absent (card not rendered) preserves the existing value.
  # The skill-curation personalization toggle (MILESTONE_26_SKILL_CURATION
  # §6.1). Same hidden-false pairing as the harness consent checkbox; the
  # wizard reducer writes `enabled = false` on decline and deletes the key on
  # accept (default already true).
  defp maybe_put_skill_curation_enabled(answers, params) do
    case Map.fetch(params, "skill_curation_enabled") do
      {:ok, "true"} -> [{:skill_curation_enabled, true} | answers]
      {:ok, "false"} -> [{:skill_curation_enabled, false} | answers]
      _absent -> answers
    end
  end

  defp maybe_put_harness_approved(answers, params) do
    case Map.fetch(params, "harness_approved") do
      {:ok, "true"} -> [{:harness_approved, true} | answers]
      {:ok, "false"} -> [{:harness_approved, false} | answers]
      _absent -> answers
    end
  end

  # The sub-agent model <select> always submits ("" = same as main). Pass it
  # through even when blank so the wizard clears an existing pin
  # (docs/design/SUBAGENT_MODEL_SELECTION.md §7a/§7c).
  defp put_subagent_model_answer(answers, params) do
    case Map.fetch(params, "subagent_model") do
      {:ok, value} -> [{:subagent_model, value} | answers]
      :error -> answers
    end
  end

  defp tab_known?(tab_id, tabs), do: Enum.any?(tabs, &(&1.id == tab_id))

  # Honor an explicit `?tab=` only when it names a tab the page lists;
  # otherwise fall through to next_action_tab. Lets apply_restart return the
  # operator to the tab they restarted from rather than the first incomplete
  # tab.
  defp requested_tab(%{"tab" => tab}, tabs) when is_binary(tab) do
    if tab_known?(tab, tabs), do: tab, else: nil
  end

  defp requested_tab(_params, _tabs), do: nil

  defp next_action_tab(report) do
    Enum.find_value(@tabs, "provider", fn tab ->
      if tab_status(tab, report) == :partial, do: tab.id
    end)
  end

  defp adjacent_tab(tabs, tab_id, delta) do
    index = Enum.find_index(tabs, &(&1.id == tab_id)) || 0
    next_index = index + delta
    next_index = max(0, min(next_index, length(tabs) - 1))
    Enum.at(tabs, next_index).id
  end

  defp tab_status(%{component: nil}, _report), do: :ready
  defp tab_status(%{component: "provider:*"}, report), do: status_by_prefix(report, "provider:")
  defp tab_status(%{component: "channel:*"}, report), do: status_by_prefix(report, "channel:")
  defp tab_status(%{component: "realtime:*"}, report), do: status_by_prefix(report, "realtime:")

  defp tab_status(%{component: component}, report) do
    if Enum.any?(report.wizard.validation_errors, &(&1.component == component)) do
      :partial
    else
      :ready
    end
  end

  defp status_by_prefix(report, prefix) do
    if Enum.any?(report.wizard.validation_errors, &String.starts_with?(&1.component, prefix)) do
      :partial
    else
      :ready
    end
  end

  defp safe_string(nil), do: ""
  defp safe_string(value) when is_binary(value), do: value
  defp safe_string(value) when is_atom(value), do: Atom.to_string(value)
  defp safe_string(value), do: to_string(value)
end
