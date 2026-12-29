defmodule FermixWebWeb.SetupLive.Components do
  use FermixWebWeb, :html

  alias FermixCore.Auth.Redaction
  alias FermixCore.Harness.SignIn, as: HarnessSignIn
  alias FermixCore.Providers.Descriptor
  alias FermixCore.Providers.ModelCatalog
  alias FermixWebWeb.SetupLive.Accessories
  alias FermixWebWeb.SetupLive.AlwaysOnPane
  alias FermixWebWeb.SetupLive.CuesPane
  alias FermixWebWeb.SetupLive.Phone
  alias FermixWebWeb.SetupLive.PhoneCalls
  alias FermixWebWeb.SetupLive.TerminalRequests

  @local_process_consent "Runs a local process with direct access to the folders you configure."

  @channels [
    {:telegram, "Telegram"},
    {:whatsapp, "WhatsApp"},
    {:discord, "Discord"},
    {:slack, "Slack"},
    {:signal, "Signal"},
    {:imessage, "iMessage"},
    {:mobile, "Phone"},
    {:acp, "ACP (editors & agent clients)"}
  ]

  attr :active_tab, :string, required: true
  # The macOS app's in-app presentation (`?embed=1`): same components, native
  # dress — transparent ground, label-only rail, unboxed pane, -sm controls.
  attr :embed?, :boolean, default: false
  attr :channels_form, :map, required: true
  attr :phone, :map, required: true
  attr :accessories, :map, default: nil
  attr :phone_calls, :map, default: nil
  attr :terminal_requests, :map, default: nil
  attr :xai_auth, :map, required: true
  attr :xai_auth_running?, :boolean, required: true
  attr :xai_auth_url, :string, default: nil
  attr :chatgpt_auth, :map, required: true
  attr :anthropic_auth, :map, required: true
  attr :anthropic_import_available?, :boolean, default: false
  attr :doctor_result, :any, required: true
  attr :doctor_probe_running?, :boolean, default: false
  attr :memory_form, :map, required: true
  attr :personalization_form, :map, required: true
  attr :harness_setup, :map, required: true
  attr :provider_form, :map, required: true
  attr :provider_models, :list, required: true
  attr :live_models, :any, default: nil
  attr :model_refresh?, :boolean, default: false
  attr :plugin_auth_url, :map, default: nil
  attr :plugin_summary, :map, required: true
  attr :oauth_modal, :map, default: nil
  attr :resource_picker, :map, default: nil
  attr :computer_history_picker, :map, default: nil
  attr :installing_plugins, :list, default: []
  attr :realtime_form, :map, required: true
  attr :report, :map, required: true
  attr :restart_pending?, :boolean, default: false
  attr :sandbox_form, :map, required: true
  attr :search_form, :map, required: true
  attr :image_form, :map, required: true
  attr :transcription_form, :map, required: true
  attr :local_install, :map, default: nil
  attr :meetings_form, :map, required: true
  attr :meetbot_install, :map, default: nil
  attr :meetbot_signin, :map, default: nil
  attr :meetings_config_open?, :boolean, default: false
  attr :restarting, :boolean, default: false
  attr :saved_flash, :map, default: nil
  attr :skill_summary, :map, required: true
  attr :tabs, :list, required: true
  attr :tool_summary, :map, required: true
  attr :provider_statuses, :list, required: true
  # The Cues tab's state (M60 §15).
  attr :cues, :map, required: true
  # The Always On tab's state, and the device role's word on the page (M75
  # B14): the notice the page leads with, the tabs the primary serves, and the
  # sentence those tabs show instead of their forms.
  attr :always_on, :map, required: true
  attr :device_notice, :string, default: nil
  attr :unavailable_tabs, :list, default: []
  attr :unavailable_sentence, :string, default: nil

  def page(assigns) do
    ~H"""
    <main
      class={[
        "min-h-screen text-base-content",
        if(@embed?, do: "bg-transparent", else: "bg-base-200/40")
      ]}
      data-embed={@embed?}
    >
      <div
        :if={@restarting}
        id="restart-reconnect"
        phx-hook="RestartReconnect"
        class="fixed inset-0 z-50 grid place-items-center bg-base-300/80 backdrop-blur-sm"
      >
        <div class="flex items-center gap-4 rounded-box border border-base-300 bg-base-100 px-6 py-5 shadow-lg">
          <span class="loading loading-spinner loading-md text-primary" />
          <div>
            <p class="font-medium">Restarting Fermix…</p>
            <p class="text-sm text-base-content/60">This page reconnects automatically.</p>
          </div>
        </div>
      </div>

      <div class={
        if @embed?,
          do: "grid max-w-none grid-cols-[11rem_minmax(0,1fr)] items-start gap-5 px-5 py-4",
          else:
            "mx-auto max-w-6xl gap-6 px-4 py-6 sm:px-6 lg:grid lg:grid-cols-[16rem_minmax(0,1fr)] lg:items-start lg:px-8"
      }>
        <.setup_sidebar
          active_tab={@active_tab}
          embed?={@embed?}
          provider_form={@provider_form}
          report={@report}
          tabs={@tabs}
        />

        <%!-- The content column is a size container: pane grids split into
              columns by the width they actually get, not the viewport's, so the
              narrow in-app pane and the browser page share one rule. --%>
        <section class={if @embed?, do: "@container min-w-0", else: "@container mt-6 min-w-0 lg:mt-0"}>
          <div
            :if={@device_notice}
            id="device-role-notice"
            class="mb-4 flex items-start gap-2 rounded-box border border-info/30 bg-info/5 px-4 py-3 text-sm"
            role="note"
          >
            <.icon name="hero-computer-desktop" class="mt-0.5 size-4 shrink-0 text-info" />
            <span>{@device_notice}</span>
          </div>
          <div :if={@saved_flash} class="mb-4">
            <.flash_banner flash={@saved_flash} />
          </div>

          <div
            id={"setup-pane-#{@active_tab}"}
            phx-hook="UnsavedHint"
            class={
              if @embed?,
                do: "relative border-0 bg-transparent p-0 text-[13px] shadow-none",
                else: "relative rounded-box border border-base-300 bg-base-100 p-6 shadow-sm sm:p-8"
            }
          >
            <%!-- Client-only dirty hint: the hook reveals this badge on the first
                  input edit and clears it on submit. The ignore island keeps
                  morphdom from resetting it on phx-change re-renders; the active_tab
                  in the id remounts (and clears) it when you switch panes. --%>
            <div :if={form_pane?(@active_tab)} id={"unsaved-#{@active_tab}"} phx-update="ignore">
              <span
                data-unsaved-badge
                class="absolute right-4 top-4 z-10 hidden items-center gap-1.5 rounded-full border border-warning/40 bg-warning/10 px-2.5 py-1 text-xs font-medium text-warning"
              >
                <span class="size-1.5 rounded-full bg-current"></span> Unsaved changes
              </span>
            </div>
            <.active_pane
              active_tab={@active_tab}
              embed?={@embed?}
              channels_form={@channels_form}
              phone={@phone}
              accessories={@accessories}
              phone_calls={@phone_calls}
              terminal_requests={@terminal_requests}
              xai_auth={@xai_auth}
              xai_auth_running?={@xai_auth_running?}
              xai_auth_url={@xai_auth_url}
              chatgpt_auth={@chatgpt_auth}
              anthropic_auth={@anthropic_auth}
              anthropic_import_available?={@anthropic_import_available?}
              doctor_result={@doctor_result}
              doctor_probe_running?={@doctor_probe_running?}
              memory_form={@memory_form}
              personalization_form={@personalization_form}
              harness_setup={@harness_setup}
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
              installing_plugins={@installing_plugins}
              realtime_form={@realtime_form}
              report={@report}
              restart_pending?={@restart_pending?}
              sandbox_form={@sandbox_form}
              search_form={@search_form}
              image_form={@image_form}
              transcription_form={@transcription_form}
              local_install={@local_install}
              meetings_form={@meetings_form}
              meetbot_install={@meetbot_install}
              meetbot_signin={@meetbot_signin}
              meetings_config_open?={@meetings_config_open?}
              skill_summary={@skill_summary}
              tabs={@tabs}
              tool_summary={@tool_summary}
              cues={@cues}
              always_on={@always_on}
              unavailable_tabs={@unavailable_tabs}
              unavailable_sentence={@unavailable_sentence}
            />
          </div>
        </section>
      </div>
    </main>
    """
  end

  attr :active_tab, :string, required: true
  attr :embed?, :boolean, default: false
  attr :provider_form, :map, required: true
  attr :report, :map, required: true
  attr :tabs, :list, required: true

  # One nav, two dresses. The browser card keeps its identity block, step
  # counter, progress bar, theme toggle, and per-tab subtext. The embed rail is
  # label-only: the app's own chrome carries identity and theme, and this rail
  # navigates setup sections the way the app sidebar navigates surfaces —
  # different jobs, so it must not look like a second website sidebar.
  defp setup_sidebar(assigns) do
    ~H"""
    <aside class={if @embed?, do: "sticky top-4", else: "lg:sticky lg:top-6"}>
      <div class={
        if @embed?, do: nil, else: "rounded-box border border-base-300 bg-base-100 p-4 shadow-sm"
      }>
        <div :if={!@embed?} class="flex items-center gap-2.5 px-1">
          <.fermix_wordmark class="h-6 w-auto text-base-content" />
        </div>

        <div :if={!@embed?} class="mt-4 px-1">
          <div class="flex items-center justify-between text-xs">
            <span class="text-base-content/55">
              Step {current_step_number(@active_tab, @tabs)} of {length(@tabs)}
            </span>
            <span class={status_badge_class(@report.status)}>{format_status(@report.status)}</span>
          </div>
          <div class="mt-2 h-1.5 overflow-hidden rounded-full bg-base-200">
            <div
              class="h-full rounded-full bg-primary transition-all duration-300"
              style={"width: #{setup_progress(@active_tab, @tabs)}%"}
            />
          </div>
        </div>

        <nav class={if @embed?, do: nil, else: "mt-4"} aria-label="Setup steps">
          <ol class="space-y-0.5">
            <li :for={{tab, index} <- Enum.with_index(@tabs)}>
              <button
                :if={@embed?}
                type="button"
                phx-click="select_tab"
                phx-value-tab={tab.id}
                class={embed_nav_class(tab.id, @active_tab)}
                aria-current={if tab.id == @active_tab, do: "step", else: "false"}
              >
                <.icon
                  :if={step_done?(tab, @active_tab, @report)}
                  name="hero-check"
                  class="size-3.5 shrink-0"
                />
                <span class="truncate">{tab.label}</span>
              </button>
              <button
                :if={!@embed?}
                type="button"
                phx-click="select_tab"
                phx-value-tab={tab.id}
                class={sidebar_step_class(tab.id, @active_tab)}
                aria-current={if tab.id == @active_tab, do: "step", else: "false"}
              >
                <.step_marker tab={tab} index={index} active_tab={@active_tab} report={@report} />
                <span class="min-w-0 flex-1">
                  <span class="block truncate text-sm font-medium">{tab.label}</span>
                  <span class="block truncate text-xs text-base-content/50">{tab.description}</span>
                </span>
              </button>
            </li>
          </ol>
        </nav>

        <div
          :if={!@embed?}
          class="mt-4 flex items-center justify-between gap-3 border-t border-base-300 px-1 pt-3"
        >
          <span class="text-xs font-medium text-base-content/55">Theme</span>
          <Layouts.theme_toggle />
        </div>

        <div :if={!@embed?} class="mt-3 px-1 text-xs text-base-content/55">
          <p class="truncate">
            {provider_label(@provider_form.provider)} · {@provider_form.default_model}
          </p>
          <code class="mt-1 block truncate font-mono text-[11px] text-base-content/45">
            {@report.config_path}
          </code>
        </div>
      </div>
    </aside>
    """
  end

  attr :tab, :map, required: true
  attr :index, :integer, required: true
  attr :active_tab, :string, required: true
  attr :report, :map, required: true

  defp step_marker(assigns) do
    ~H"""
    <span class={step_marker_class(@tab, @active_tab, @report)}>
      <.icon :if={step_done?(@tab, @active_tab, @report)} name="hero-check" class="size-3.5" />
      <span :if={!step_done?(@tab, @active_tab, @report)}>{@index + 1}</span>
    </span>
    """
  end

  attr :active_tab, :string, required: true
  attr :embed?, :boolean, default: false
  attr :channels_form, :map, required: true
  attr :phone, :map, required: true
  attr :accessories, :map, default: nil
  attr :phone_calls, :map, default: nil
  attr :terminal_requests, :map, default: nil
  attr :xai_auth, :map, required: true
  attr :xai_auth_running?, :boolean, required: true
  attr :xai_auth_url, :string, default: nil
  attr :chatgpt_auth, :map, required: true
  attr :anthropic_auth, :map, required: true
  attr :anthropic_import_available?, :boolean, default: false
  attr :doctor_result, :any, required: true
  attr :doctor_probe_running?, :boolean, default: false
  attr :memory_form, :map, required: true
  attr :personalization_form, :map, required: true
  attr :harness_setup, :map, required: true
  attr :provider_form, :map, required: true
  attr :provider_models, :list, required: true
  attr :live_models, :any, default: nil
  attr :model_refresh?, :boolean, default: false
  attr :plugin_auth_url, :map, default: nil
  attr :plugin_summary, :map, required: true
  attr :oauth_modal, :map, default: nil
  attr :resource_picker, :map, default: nil
  attr :computer_history_picker, :map, default: nil
  attr :installing_plugins, :list, default: []
  attr :realtime_form, :map, required: true
  attr :report, :map, required: true
  attr :restart_pending?, :boolean, default: false
  attr :sandbox_form, :map, required: true
  attr :search_form, :map, required: true
  attr :image_form, :map, required: true
  attr :transcription_form, :map, required: true
  attr :local_install, :map, default: nil
  attr :meetings_form, :map, required: true
  attr :meetbot_install, :map, default: nil
  attr :meetbot_signin, :map, default: nil
  attr :meetings_config_open?, :boolean, default: false
  attr :skill_summary, :map, required: true
  attr :tabs, :list, required: true
  attr :tool_summary, :map, required: true
  attr :provider_statuses, :list, required: true
  attr :cues, :map, default: nil
  attr :always_on, :map, default: nil
  attr :unavailable_tabs, :list, default: []
  attr :unavailable_sentence, :string, default: nil

  # A tab the primary serves is drawn as unavailable on a device-role page
  # (M75 B14), before the owner tries one of its controls.
  defp active_pane(assigns) do
    if assigns.active_tab in assigns.unavailable_tabs,
      do: primary_only_pane(assigns),
      else: render_active_pane(assigns.active_tab, assigns)
  end

  defp primary_only_pane(assigns) do
    assigns =
      assign(
        assigns,
        :label,
        Enum.find_value(assigns.tabs, &(&1.id == assigns.active_tab && &1.label))
      )

    ~H"""
    <div id="primary-only-pane" class="space-y-4">
      <h2 class="text-2xl font-semibold tracking-normal">{@label}</h2>
      <p class="rounded-box border border-base-300 bg-base-200/60 p-4 text-sm leading-6">
        {@unavailable_sentence}
      </p>
    </div>
    """
  end

  defp render_active_pane("provider", assigns), do: provider_pane(assigns)
  defp render_active_pane("realtime", assigns), do: realtime_pane(assigns)
  defp render_active_pane("phone_calls", assigns), do: phone_calls_pane(assigns)
  defp render_active_pane("channels", assigns), do: channels_pane(assigns)
  defp render_active_pane("plugins", assigns), do: plugins_pane(assigns)
  defp render_active_pane("search", assigns), do: search_pane(assigns)
  defp render_active_pane("media", assigns), do: media_pane(assigns)
  defp render_active_pane("transcription", assigns), do: transcription_pane(assigns)
  defp render_active_pane("sandbox", assigns), do: sandbox_pane(assigns)
  defp render_active_pane("coding", assigns), do: coding_pane(assigns)
  defp render_active_pane("memory", assigns), do: memory_pane(assigns)
  defp render_active_pane("personalization", assigns), do: personalization_pane(assigns)
  defp render_active_pane("doctor", assigns), do: doctor_pane(assigns)
  defp render_active_pane("cues", assigns), do: CuesPane.pane(assigns)
  defp render_active_pane("always_on", assigns), do: AlwaysOnPane.pane(assigns)

  defp provider_pane(assigns) do
    ~H"""
    <div>
      <.pane_header
        title="Provider &amp; Model"
        subtitle="Choose the reasoning backend and default model. Secrets stay out of the browser after save."
      />

      <form phx-submit="save_provider" phx-change="provider_changed" class="mt-6">
        <section class="space-y-3">
          <p class="text-xs text-base-content/60">
            Select a provider to set it up below. The one you save becomes primary (it serves
            every turn); other configured providers are fallbacks. Changing primary needs a
            daemon restart.
          </p>
          <.provider_cards provider_statuses={@provider_statuses} editing={@provider_form.provider} />
        </section>

        <h3 class="mb-4 mt-6 text-sm font-semibold">
          Configuring {provider_label(@provider_form.provider)}
        </h3>
        <div class={provider_grid_class(@provider_form.provider)}>
          <section class="min-w-0 space-y-5">
            <div class="grid gap-4 lg:grid-cols-2">
              <div class="min-w-0 space-y-1">
                <label class="form-control w-full">
                  <span class="label pb-1 text-sm font-medium">
                    Default model <.model_info provider={@provider_form.provider} />
                  </span>
                  <.default_model_input
                    :if={model_picker_open?(@provider_form.provider, @chatgpt_auth)}
                    provider_form={@provider_form}
                    provider_models={@provider_models}
                    live_models={@live_models}
                  />
                  <p
                    :if={!model_picker_open?(@provider_form.provider, @chatgpt_auth)}
                    class="text-xs text-base-content/60"
                  >
                    Connect ChatGPT with plan usage on to choose a model from your plan.
                  </p>
                </label>
                <.refresh_models
                  :if={model_picker_open?(@provider_form.provider, @chatgpt_auth)}
                  live_models={@live_models}
                  refresh?={@model_refresh?}
                />
              </div>
              <%!-- Sub-agent model is a single GLOBAL setting (sub-agents run on the
                    primary provider), so it is shown only on the primary's pane to avoid
                    looking per-provider. Cross-provider sub-agents are a runtime/on-the-fly
                    choice, not a setup one. --%>
              <label
                :if={editing_primary?(@provider_statuses, @provider_form.provider)}
                class="form-control w-full"
              >
                <span class="label pb-1 text-sm font-medium">Sub-agent model</span>
                <select
                  name="provider_form[subagent_model]"
                  class="select select-bordered w-full bg-base-100"
                >
                  <option value="" selected={@provider_form.subagent_model in [nil, ""]}>
                    Same as main model (default)
                  </option>
                  <option
                    :for={entry <- @provider_models}
                    value={entry.id}
                    selected={entry.id == @provider_form.subagent_model}
                  >
                    {entry.label} ({entry.id} - {format_context(entry.context_window)})
                  </option>
                  <%!-- Sub-agents run on the primary, so the picker lists only the
                        primary's models. A stored value that isn't one (e.g. left over
                        from when another provider was primary) is not surfaced here — the
                        select shows "Same as main" and the stale pin self-heals on save. --%>
                </select>
              </label>
            </div>

            <div :if={provider_connection?(@provider_form.provider)} class="space-y-3">
              <h3 class="text-sm font-semibold">Connection</h3>
              <.auth_mode_field
                :if={multi_auth_mode?(@provider_form.provider)}
                provider_form={@provider_form}
              />
              <.provider_secret_field
                :if={api_key_mode?(@provider_form)}
                provider_form={@provider_form}
                report={@report}
              />
              <.ollama_status_banner
                :if={@provider_form.provider == :ollama}
                live_models={@live_models}
              />
              <.provider_plain_fields provider_form={@provider_form} />
              <.chatgpt_auth_field
                provider_form={@provider_form}
                chatgpt_auth={@chatgpt_auth}
                embed?={@embed?}
              />
              <.xai_auth_field
                :if={@provider_form.provider == :xai and @provider_form.auth_mode == :oauth}
                xai_auth={@xai_auth}
                xai_auth_running?={@xai_auth_running?}
                xai_auth_url={@xai_auth_url}
                embed?={@embed?}
              />
              <.anthropic_auth_field
                :if={@provider_form.provider == :anthropic and @provider_form.auth_mode == :oauth}
                anthropic_auth={@anthropic_auth}
                anthropic_import_available?={@anthropic_import_available?}
                embed?={@embed?}
              />
              <p
                :if={
                  @provider_form.provider in [:anthropic, :xai] and @provider_form.auth_mode == :oauth
                }
                class="text-xs text-base-content/60"
              >
                A saved API key is kept while OAuth is selected; the route switches back if you
                pick API key again. Changing this needs a daemon restart.
              </p>
            </div>
          </section>

          <.provider_behavior_panel provider_form={@provider_form} />
        </div>

        <.form_actions active_tab={@active_tab} tabs={@tabs} save_label="Save provider" />
      </form>
      <%!-- The ChatGPT paste field sits inside the provider form, so it joins this
            form through its `form` attribute: forms cannot nest. --%>
      <form
        :if={@provider_form.provider == :openai_codex and @chatgpt_auth.running?}
        id="chatgpt-paste-form"
        phx-submit="chatgpt_paste"
      >
      </form>
    </div>
    """
  end

  attr :provider_statuses, :list, required: true
  attr :editing, :atom, required: true

  defp provider_cards(assigns) do
    ~H"""
    <div class="grid gap-2 @xl:grid-cols-2">
      <div :for={status <- @provider_statuses} class={provider_card_class(status, @editing)}>
        <label class="flex min-w-0 flex-1 cursor-pointer items-start gap-3">
          <input
            type="radio"
            name="provider_form[provider]"
            class="radio radio-sm radio-primary mt-0.5"
            value={Atom.to_string(status.provider)}
            checked={status.provider == @editing}
          />
          <div class="min-w-0">
            <div class="flex items-center gap-2">
              <span class="font-medium">{provider_label(status.provider)}</span>
              <span class={provider_badge_class(status)}>{provider_badge_label(status)}</span>
            </div>
            <p :if={status.configured?} class="truncate text-xs text-base-content/60">
              {status.model}
            </p>
            <p :if={not status.configured?} class="text-xs text-base-content/50">
              Select to set up credentials.
            </p>
          </div>
        </label>
        <button
          :if={status.configured? and not status.primary?}
          type="button"
          class="btn btn-ghost btn-xs self-center"
          phx-click="set_primary"
          phx-value-provider={Atom.to_string(status.provider)}
        >
          Set primary
        </button>
      </div>
    </div>
    """
  end

  defp provider_card_class(status, editing) do
    base =
      "flex items-start justify-between gap-2 rounded-field border p-3 text-sm transition-colors"

    if status.provider == editing do
      base <> " border-primary bg-primary/5"
    else
      base <> " border-base-300 bg-base-100"
    end
  end

  defp provider_badge_class(%{primary?: true}), do: "badge badge-sm badge-primary"
  defp provider_badge_class(%{configured?: true}), do: "badge badge-sm badge-ghost"
  defp provider_badge_class(_status), do: "badge badge-sm badge-ghost opacity-60"

  defp provider_badge_label(%{primary?: true}), do: "Primary"
  defp provider_badge_label(%{configured?: true}), do: "Fallback"
  defp provider_badge_label(_status), do: "Not configured"

  # Single-mode providers show the secret field iff their mode is api_key;
  # multi-mode providers follow the radio selection (M12 §6.2).
  defp api_key_mode?(%{provider: provider, auth_mode: mode}) do
    descriptor = Descriptor.fetch!(provider)

    if Descriptor.multi_auth_mode?(descriptor) do
      mode == :api_key
    else
      Descriptor.default_auth_mode(descriptor) == :api_key
    end
  end

  defp api_key_mode?(_form), do: false

  defp provider_label(provider), do: Descriptor.fetch!(provider).label

  defp multi_auth_mode?(provider),
    do: Descriptor.multi_auth_mode?(Descriptor.fetch!(provider))

  defp provider_grid_class(provider) do
    [
      "grid gap-5",
      provider_behavior?(provider) && "xl:grid-cols-[minmax(0,1fr)_22rem] xl:items-start"
    ]
  end

  defp provider_connection?(provider), do: provider in Descriptor.ids()

  # Hide the "Model behavior" panel when the provider has no behavior
  # knobs (no reasoning effort).
  defp provider_behavior?(provider), do: Descriptor.fetch!(provider).effort?

  attr :provider, :atom, required: true

  # Info "i" beside "Default model": the longer explanation a provider declares
  # about its own model list, kept behind the control rather than shown inline.
  # The string is the descriptor's — the same one the management wire publishes
  # as the model row's `info` — so a provider that declares none draws nothing.
  defp model_info(assigns) do
    assigns = assign(assigns, info: Descriptor.fetch!(assigns.provider).model_info)

    ~H"""
    <span :if={@info} class="tooltip tooltip-right z-10 text-base-content/45" data-tip={@info}>
      <.icon name="hero-information-circle" class="size-4" />
      <span class="sr-only">{@info}</span>
    </span>
    """
  end

  attr :provider_form, :map, required: true
  attr :provider_models, :list, required: true
  attr :live_models, :any, default: nil

  # Which options the default-model picker shows: the static catalog for
  # most providers; the LIVE source for providers that have one (installed
  # Ollama models, the upstream OpenRouter catalog), read by
  # `SetupLive.ModelSource` off the page's process. A failed live fetch
  # renders a free-form input plus a loud warning — never a silent
  # fall-back to catalog guesses the server may not serve.
  defp default_model_input(%{live_models: nil} = assigns) do
    ~H"""
    <select name="provider_form[default_model]" class="select select-bordered w-full bg-base-100">
      <option
        :for={entry <- @provider_models}
        value={entry.id}
        selected={entry.id == @provider_form.default_model}
      >
        {entry.label} ({entry.id} - {format_context(entry.context_window)})
      </option>
    </select>
    """
  end

  # Live list (e.g. the upstream OpenRouter catalog) can run to hundreds of
  # entries, so a plain <select> is unnavigable. A free-text <input> backed by
  # a <datalist> lets the user type to filter (matching id or label) and still
  # enter any custom slug. phx-debounce="blur" keeps keystrokes client-side —
  # the form's phx-change only fires once the field loses focus, not per letter.
  defp default_model_input(%{live_models: {:ok, [_ | _] = models}} = assigns) do
    assigns =
      assigns
      |> assign(:models, models)
      |> assign(:list_id, "model-options-#{assigns.provider_form.provider}")

    ~H"""
    <div class="space-y-1">
      <input
        type="text"
        name="provider_form[default_model]"
        value={@provider_form.default_model}
        list={@list_id}
        phx-debounce="blur"
        placeholder="Search or type a model id…"
        class="input input-bordered w-full bg-base-100 font-mono"
      />
      <datalist id={@list_id}>
        <option :for={model <- @models} value={model.id} label={live_model_option(model)} />
      </datalist>
      <p class="text-xs text-base-content/55">
        Type to filter {length(@models)} models, or enter any model id.
      </p>
    </div>
    """
  end

  # The list is asked and not yet answered. The field is the same element the
  # answer's picker patches, holding the form's model, so a model typed while
  # it loads stays as typed.
  defp default_model_input(%{live_models: :loading} = assigns) do
    ~H"""
    <div class="space-y-1">
      <input
        type="text"
        name="provider_form[default_model]"
        value={@provider_form.default_model}
        phx-debounce="blur"
        placeholder="Search or type a model id…"
        class="input input-bordered w-full bg-base-100 font-mono"
      />
      <p id="live-models-loading" class="flex items-center gap-1.5 text-xs text-base-content/55">
        <span class="loading loading-spinner loading-xs" />
        Asking {provider_label(@provider_form.provider)} for its models…
      </p>
    </div>
    """
  end

  # An empty list from Ollama means nothing is pulled on that server, and that
  # has a fix to name. From any other provider with a live listing it means
  # the provider listed none Fermix can use; the typed field takes any model id
  # either way.
  # The typed field reports on blur too (here, while loading and when the
  # listing failed), as the picker's does: a model id typed letter by letter is
  # one change, not one per letter, and no list is asked again for it.
  defp default_model_input(%{live_models: {:ok, []}} = assigns) do
    ~H"""
    <div class="space-y-1">
      <input
        type="text"
        name="provider_form[default_model]"
        value={@provider_form.default_model}
        phx-debounce="blur"
        class="input input-bordered w-full bg-base-100 font-mono"
      />
      <p :if={@provider_form.provider == :ollama} class="text-xs text-warning">
        No models installed on this server; run <code>ollama pull &lt;model&gt;</code>.
      </p>
      <p :if={@provider_form.provider != :ollama} class="text-xs text-warning">
        {provider_label(@provider_form.provider)} listed no models Fermix can use; enter a model id manually.
      </p>
    </div>
    """
  end

  defp default_model_input(%{live_models: {:error, reason}} = assigns) do
    assigns = assign(assigns, :reason, reason)

    ~H"""
    <div class="space-y-1">
      <input
        type="text"
        name="provider_form[default_model]"
        value={@provider_form.default_model}
        phx-debounce="blur"
        class="input input-bordered w-full bg-base-100 font-mono"
      />
      <p class="text-xs text-warning">
        Couldn't fetch the live model list ({@reason}); enter a model id manually.
      </p>
    </div>
    """
  end

  attr :live_models, :any, default: nil
  attr :refresh?, :boolean, default: false

  # The page asks for a provider's list only when what the list is read from
  # changes, so a model pulled into Ollama since, or one the provider added,
  # appears once this asks again. Drawn beside an answered list the page can
  # ask again by itself: not while it loads, nor while it is the answer for a
  # key typed in the pane, which the page does not keep.
  defp refresh_models(%{live_models: {answered, _list}, refresh?: true} = assigns)
       when answered in [:ok, :error] do
    ~H"""
    <button
      type="button"
      phx-click="refresh_models"
      class="btn btn-ghost btn-xs gap-1"
      aria-label="Refresh the model list"
    >
      <.icon name="hero-arrow-path" class="size-3.5" /> Refresh
    </button>
    """
  end

  defp refresh_models(assigns), do: ~H""

  defp live_model_option(%{label: label, id: id, context_window: nil}) when label == id, do: id

  defp live_model_option(%{label: label, id: id, context_window: nil}), do: "#{label} (#{id})"

  defp live_model_option(%{label: label, id: id, context_window: ctx}) when label == id do
    "#{id} - #{format_context(ctx)}"
  end

  defp live_model_option(%{label: label, id: id, context_window: ctx}) do
    "#{label} (#{id} - #{format_context(ctx)})"
  end

  attr :live_models, :any, default: nil

  # Server detection for the Ollama pane — one signal: the configured URL
  # either serves a model list or it doesn't. No host binary sniffing.
  defp ollama_status_banner(%{live_models: {:ok, models}} = assigns) do
    assigns = assign(assigns, :count, length(models))

    ~H"""
    <p class="rounded-field border border-success/40 bg-success/10 p-3 text-xs">
      Ollama server detected; {@count} installed model(s) listed below.
    </p>
    """
  end

  defp ollama_status_banner(%{live_models: {:error, reason}} = assigns) do
    assigns = assign(assigns, :reason, reason)

    ~H"""
    <p class="rounded-field border border-warning/40 bg-warning/10 p-3 text-xs">
      No Ollama server responded ({@reason}). Start one with <code>ollama serve</code>
      (install from <a href="https://ollama.com" target="_blank" class="link">ollama.com</a>
      if needed), or point the base URL at a remote server.
    </p>
    """
  end

  # Nothing while the list is loading: the picker says it is being asked.
  defp ollama_status_banner(assigns), do: ~H""

  attr :provider_form, :map, required: true

  # Non-secret descriptor setup fields (e.g. Ollama's base_url) render as
  # plain text inputs prefilled with the saved value or descriptor default.
  # They report on blur, as the key field does: the model list is read from
  # Ollama's base URL, so it is asked once the URL is entered, not per letter.
  defp provider_plain_fields(assigns) do
    assigns = assign(assigns, :plain_fields, plain_field_specs(assigns.provider_form.provider))

    ~H"""
    <label :for={field <- @plain_fields} class="form-control w-full">
      <span class="label pb-1 text-sm font-medium">{field.label}</span>
      <input
        type="text"
        name={"provider_form[#{field.key}]"}
        value={Map.get(@provider_form.field_values || %{}, field.key)}
        phx-debounce="blur"
        class="input input-bordered w-full bg-base-100 font-mono"
      />
    </label>
    """
  end

  defp plain_field_specs(provider) do
    Enum.reject(Descriptor.fetch!(provider).setup_fields, & &1.secret?)
  end

  # The key field reports on blur: a provider whose listing depends on the key
  # (Vercel AI Gateway) is asked once the key is entered, not per keystroke.
  # The field is the browser's (`phx-update="ignore"`): the reply to the event
  # its blur sends would otherwise reset it to the blank it is rendered with,
  # and a save would keep the old key. Its id changes with the provider and
  # each time the form is built again from the saved settings (a save, another
  # provider's pane), so the page then gets a new, empty field.
  attr :provider_form, :map, required: true
  attr :report, :map, required: true

  defp provider_secret_field(assigns) do
    assigns =
      assigns
      |> assign(:secret_label, provider_secret_label(assigns.provider_form.provider))
      |> assign(:secret_name, provider_secret_name(assigns.provider_form.provider))

    ~H"""
    <label
      :if={@secret_name}
      class="form-control w-full"
    >
      <span class="label pb-1 text-sm font-medium">{@secret_label}</span>
      <input
        id={"provider-secret-#{@provider_form.provider}-#{@provider_form.generation}"}
        type="password"
        name={@secret_name}
        phx-debounce="blur"
        phx-update="ignore"
        placeholder={secret_placeholder(api_key_set?(@report, @provider_form.provider))}
        class="input input-bordered w-full bg-base-100 font-mono"
        value=""
      />
      <span class="label pt-1 text-xs text-base-content/60">
        Leave blank to keep the existing key.
      </span>
    </label>
    """
  end

  # The web label stays short ("<Provider> API key") — the descriptor's
  # field label carries CLI-only hints (e.g. the xAI OAuth pointer) that
  # the web pane expresses through the auth-mode picker instead.
  defp provider_secret_field_spec(provider) do
    Descriptor.fetch!(provider).setup_fields |> Enum.find(& &1.secret?)
  end

  defp provider_secret_label(provider) do
    case provider_secret_field_spec(provider) do
      nil -> nil
      _field -> "#{provider_label(provider)} API key"
    end
  end

  defp provider_secret_name(provider) do
    case provider_secret_field_spec(provider) do
      nil -> nil
      field -> "provider_form[#{field.key}]"
    end
  end

  # OAuth explained at the moment of sign-in, never as chrome: in the embedded
  # presentation the pane reads native, so each external-auth action carries one
  # line saying where the sign-in happens. Browser mode says nothing — the tab
  # that opens is the world the user is already in.
  attr :embed?, :boolean, required: true
  attr :class, :any, default: nil

  defp browser_signin_caption(assigns) do
    ~H"""
    <p :if={@embed?} class={["mt-1.5 text-xs text-base-content/55", @class]}>
      Sign-in opens in your browser and returns here.
    </p>
    """
  end

  defp oauth_badge_class(_auth, true), do: "badge badge-warning badge-sm"

  defp oauth_badge_class(%{connected?: true, stale?: true}, false),
    do: "badge badge-warning badge-sm"

  defp oauth_badge_class(%{connected?: true}, false), do: "badge badge-success badge-sm"
  defp oauth_badge_class(_auth, false), do: "badge badge-warning badge-sm"

  defp oauth_badge_label(_auth, true), do: "Waiting"
  defp oauth_badge_label(%{connected?: true, stale?: true}, false), do: "Reconnect needed"
  defp oauth_badge_label(%{connected?: true}, false), do: "Connected"
  defp oauth_badge_label(_auth, false), do: "Needs auth"

  # OpenAI Codex's models come only from the signed-in account's live list, so
  # the picker opens once that list can be read; every other provider always has one.
  defp model_picker_open?(:openai_codex, %{state: state}), do: state == :connected
  defp model_picker_open?(_provider, _chatgpt_auth), do: true

  @chatgpt_usage_url "https://chatgpt.com/settings/usage"

  attr :provider_form, :map, required: true
  attr :chatgpt_auth, :map, required: true
  attr :embed?, :boolean, default: false

  # OpenAI Codex signs in with ChatGPT (M57 §7.1): one card, five states.
  # `chatgpt_auth` is `Auth.ChatGPT.summary/1` plus the sign-in in flight
  # (`running?`, `url`), the one-time plan notice (`notice?`) and a sign-out in
  # flight (`signing_out?`).
  defp chatgpt_auth_field(assigns) do
    ~H"""
    <section
      :if={@provider_form.provider == :openai_codex}
      data-chatgpt-auth-panel="true"
      class="rounded-field border border-base-300 bg-base-200/40 p-3"
    >
      <div class="flex flex-wrap items-start justify-between gap-3">
        <p class="text-sm font-medium">ChatGPT</p>
        <span class={chatgpt_badge_class(@chatgpt_auth)}>{chatgpt_badge_label(@chatgpt_auth)}</span>
      </div>
      <.chatgpt_auth_body chatgpt_auth={@chatgpt_auth} embed?={@embed?} />
    </section>
    """
  end

  attr :chatgpt_auth, :map, required: true
  attr :embed?, :boolean, default: false

  defp chatgpt_auth_body(%{chatgpt_auth: %{running?: true}} = assigns) do
    ~H"""
    <p class="mt-1 text-xs leading-5 text-base-content/60">Waiting for your browser</p>
    <div
      :if={@chatgpt_auth.url}
      class="mt-3 flex flex-wrap items-center justify-between gap-2 rounded-field border border-base-300 bg-base-100/70 px-3 py-2 text-xs text-base-content/65"
    >
      <span>If the ChatGPT tab did not open, use the fallback link.</span>
      <a
        class="link link-primary font-medium"
        href={@chatgpt_auth.url}
        target="_blank"
        rel="noopener noreferrer"
      >
        Open sign-in
      </a>
    </div>
    <div class="mt-3">
      <p id="chatgpt-paste-caption" class="pb-1 text-xs leading-5 text-base-content/60">
        If your browser shows that it can't reach 127.0.0.1, copy the address from its address bar and paste it here.
      </p>
      <div class="flex flex-wrap gap-2">
        <input
          type="text"
          name="callback_url"
          form="chatgpt-paste-form"
          aria-describedby="chatgpt-paste-caption"
          autocomplete="off"
          placeholder="http://127.0.0.1:…/auth/callback?code=…"
          class="input input-bordered input-sm min-w-0 flex-1 bg-base-100 font-mono"
        />
        <button type="submit" form="chatgpt-paste-form" class="btn btn-outline btn-sm">
          Use this address
        </button>
      </div>
    </div>
    <div class="mt-3">
      <button type="button" class="btn btn-ghost btn-sm" phx-click="chatgpt_cancel">
        Cancel
      </button>
    </div>
    """
  end

  defp chatgpt_auth_body(%{chatgpt_auth: %{state: :connected}} = assigns) do
    assigns = assign(assigns, :usage_url, @chatgpt_usage_url)

    ~H"""
    <p class="mt-1 truncate text-xs text-base-content/70">{chatgpt_connected_line(@chatgpt_auth)}</p>
    <p
      :if={@chatgpt_auth.notice?}
      role="status"
      class="mt-3 rounded-field border border-success/40 bg-success/10 p-3 text-xs"
    >
      You're using your ChatGPT plan. Eligible usage in Fermix uses your ChatGPT plan. Manage usage in your ChatGPT settings.
    </p>
    <div class="mt-3 flex flex-wrap items-center gap-2">
      <a
        class="btn btn-outline btn-sm"
        href={@usage_url}
        target="_blank"
        rel="noopener noreferrer"
      >
        Manage usage
      </a>
      <.chatgpt_sign_out_button chatgpt_auth={@chatgpt_auth} />
    </div>
    """
  end

  defp chatgpt_auth_body(%{chatgpt_auth: %{state: :plan_off}} = assigns) do
    ~H"""
    <p class="mt-1 text-xs leading-5 text-base-content/60">
      You're signed in. ChatGPT plan usage is off.
    </p>
    <div class="mt-3 flex flex-wrap items-center gap-2">
      <.chatgpt_sign_in_button label="Turn on ChatGPT plan usage" />
      <.chatgpt_sign_out_button chatgpt_auth={@chatgpt_auth} />
    </div>
    <.browser_signin_caption embed?={@embed?} />
    """
  end

  defp chatgpt_auth_body(%{chatgpt_auth: %{state: :reconnect}} = assigns) do
    ~H"""
    <p class="mt-1 text-xs leading-5 text-base-content/60">
      Your ChatGPT connection needs to be renewed.
    </p>
    <div class="mt-3">
      <.chatgpt_sign_in_button label="Reconnect to ChatGPT" />
    </div>
    <.browser_signin_caption embed?={@embed?} />
    """
  end

  defp chatgpt_auth_body(assigns) do
    ~H"""
    <p class="mt-1 text-xs leading-5 text-base-content/60">Use your ChatGPT plan in Fermix.</p>
    <div class="mt-3">
      <.chatgpt_sign_in_button label="Continue with ChatGPT" />
    </div>
    <.browser_signin_caption embed?={@embed?} />
    """
  end

  attr :label, :string, required: true

  defp chatgpt_sign_in_button(assigns) do
    ~H"""
    <button
      type="button"
      class="btn btn-outline btn-sm"
      phx-click="chatgpt_login"
      data-auth-trigger="true"
    >
      {@label}
    </button>
    """
  end

  attr :chatgpt_auth, :map, required: true

  defp chatgpt_sign_out_button(assigns) do
    ~H"""
    <button
      type="button"
      class="btn btn-ghost btn-sm"
      phx-click="chatgpt_logout"
      disabled={@chatgpt_auth.signing_out?}
    >
      {if @chatgpt_auth.signing_out?, do: "Signing out…", else: "Sign out"}
    </button>
    """
  end

  defp chatgpt_connected_line(%{account: account}) do
    [account, "Connected", "Using ChatGPT plan"]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp chatgpt_badge_class(%{running?: true}), do: "badge badge-warning badge-sm"
  defp chatgpt_badge_class(%{state: :connected}), do: "badge badge-success badge-sm"
  defp chatgpt_badge_class(%{state: :not_connected}), do: "badge badge-ghost badge-sm"
  defp chatgpt_badge_class(_auth), do: "badge badge-warning badge-sm"

  defp chatgpt_badge_label(%{running?: true}), do: "Waiting"
  defp chatgpt_badge_label(%{state: :connected}), do: "Connected"
  defp chatgpt_badge_label(%{state: :plan_off}), do: "Plan usage off"
  defp chatgpt_badge_label(%{state: :reconnect}), do: "Reconnect needed"
  defp chatgpt_badge_label(%{state: :not_connected}), do: "Not connected"

  attr :provider_form, :map, required: true

  defp auth_mode_field(assigns) do
    ~H"""
    <fieldset class="form-control">
      <legend class="label pb-1 text-sm font-medium">Authentication</legend>
      <div class="flex flex-wrap gap-4">
        <label class="flex items-center gap-2 text-sm">
          <input
            type="radio"
            name="provider_form[auth_mode]"
            value="api_key"
            checked={@provider_form.auth_mode == :api_key}
            class="radio radio-sm"
          />
          <span>API key</span>
        </label>
        <label class="flex items-center gap-2 text-sm">
          <input
            type="radio"
            name="provider_form[auth_mode]"
            value="oauth"
            checked={@provider_form.auth_mode == :oauth}
            class="radio radio-sm"
          />
          <span>Subscription (OAuth)</span>
        </label>
      </div>
    </fieldset>
    """
  end

  attr :xai_auth, :map, required: true
  attr :xai_auth_running?, :boolean, required: true
  attr :xai_auth_url, :string, default: nil
  attr :embed?, :boolean, default: false

  defp xai_auth_field(assigns) do
    ~H"""
    <section
      data-xai-auth-panel="true"
      class="rounded-field border border-base-300 bg-base-200/40 p-3"
    >
      <div class="flex flex-wrap items-start justify-between gap-3">
        <div>
          <p class="text-sm font-medium">Grok OAuth</p>
          <p class="mt-1 text-xs leading-5 text-base-content/60">
            Grok uses browser login and stores credentials in the Fermix auth store.
          </p>
        </div>
        <span class={oauth_badge_class(@xai_auth, @xai_auth_running?)}>
          {oauth_badge_label(@xai_auth, @xai_auth_running?)}
        </span>
      </div>

      <p :if={@xai_auth.error} class="mt-2 text-xs text-error">
        Auth store error: {@xai_auth.error}
      </p>

      <div class="mt-3 flex flex-wrap items-center gap-2">
        <button
          type="button"
          class="btn btn-outline btn-sm"
          phx-click="xai_login"
          data-auth-trigger="true"
          disabled={@xai_auth_running?}
        >
          <.icon name="hero-key" class="size-4" />
          {xai_auth_button_label(@xai_auth, @xai_auth_running?)}
        </button>
      </div>

      <.browser_signin_caption embed?={@embed?} />

      <div
        :if={@xai_auth_url}
        class="mt-3 flex flex-wrap items-center justify-between gap-2 rounded-field border border-base-300 bg-base-100/70 px-3 py-2 text-xs text-base-content/65"
      >
        <span>If the Grok tab did not open, use the fallback link.</span>
        <a class="link link-primary font-medium" href={@xai_auth_url} target="_blank" rel="noreferrer">
          Open sign-in
        </a>
      </div>
    </section>
    """
  end

  defp xai_auth_button_label(_auth, true), do: "Waiting for login"
  defp xai_auth_button_label(%{connected?: true}, false), do: "Reconnect Grok"
  defp xai_auth_button_label(_auth, false), do: "Sign in with Grok"

  attr :anthropic_auth, :map, required: true
  attr :anthropic_import_available?, :boolean, default: false
  attr :embed?, :boolean, default: false

  defp anthropic_auth_field(assigns) do
    ~H"""
    <section
      data-anthropic-auth-panel="true"
      class="rounded-field border border-base-300 bg-base-200/40 p-3"
    >
      <div class="flex flex-wrap items-start justify-between gap-3">
        <div>
          <p class="text-sm font-medium">Anthropic subscription (OAuth)</p>
          <p class="mt-1 text-xs leading-5 text-base-content/60">
            No in-app browser login: paste a <code class="font-mono">claude setup-token</code>
            (run it in Claude Code) and click <em>Save provider</em>, or import an existing
            Claude Code login.
          </p>
        </div>
        <span class={oauth_badge_class(@anthropic_auth, false)}>
          {oauth_badge_label(@anthropic_auth, false)}
        </span>
      </div>

      <p :if={@anthropic_auth.error} class="mt-2 text-xs text-error">
        Auth store error: {@anthropic_auth.error}
      </p>

      <label class="form-control mt-3 w-full">
        <span class="label pb-1 text-xs font-medium">Setup token</span>
        <input
          type="password"
          name="provider_form[anthropic_setup_token]"
          placeholder="claude setup-token output (leave blank to keep)"
          class="input input-bordered input-sm w-full bg-base-100 font-mono"
        />
      </label>

      <div :if={@anthropic_import_available?} class="mt-2">
        <button
          type="button"
          class="btn btn-ghost btn-sm"
          phx-click="anthropic_import"
          disabled={@anthropic_auth[:importing?]}
        >
          {if @anthropic_auth[:importing?],
            do: "Importing Claude Code login…",
            else: "Import Claude Code login"}
        </button>
      </div>

      <.browser_signin_caption embed?={@embed?} />
    </section>
    """
  end

  attr :provider_form, :map, required: true

  defp provider_behavior_panel(assigns) do
    ~H"""
    <section
      :if={provider_behavior?(@provider_form.provider)}
      class="rounded-field border border-base-300 bg-base-200/40 p-4"
    >
      <div class="flex items-center justify-between gap-3">
        <h3 class="text-sm font-semibold">Model behavior</h3>
        <span class="badge badge-ghost badge-sm">{provider_label(@provider_form.provider)}</span>
      </div>

      <div class="mt-4 space-y-4">
        <.reasoning_effort_field
          :if={effort_provider?(@provider_form.provider)}
          provider_form={@provider_form}
        />
        <.fast_field :if={fast_provider?(@provider_form.provider)} provider_form={@provider_form} />
      </div>
    </section>
    """
  end

  attr :provider_form, :map, required: true

  defp reasoning_effort_field(assigns) do
    ~H"""
    <fieldset
      :if={@provider_form.provider in [:openai, :openai_codex, :anthropic, :xai]}
      class="form-control"
    >
      <legend class="label pb-1 text-sm font-medium">Reasoning effort</legend>
      <div class="mt-1 grid grid-cols-2 gap-2 sm:grid-cols-3 xl:grid-cols-2">
        <label
          :for={effort <- effort_levels(@provider_form.provider, @provider_form.default_model)}
          class="flex cursor-pointer items-center gap-2 rounded-field border border-base-300 bg-base-100 px-2.5 py-2 hover:border-primary/50"
        >
          <input
            type="radio"
            name="provider_form[reasoning_effort]"
            value={effort}
            checked={Atom.to_string(@provider_form.reasoning_effort) == effort}
            class="radio radio-sm radio-primary"
          />
          <span class="text-sm">{effort}</span>
        </label>
      </div>
    </fieldset>
    """
  end

  defp effort_provider?(provider), do: Descriptor.fetch!(provider).effort?

  attr :provider_form, :map, required: true

  # The provider's Fast mode, published where its requests can carry it; the
  # Settings row's note says which models it speeds up.
  defp fast_field(assigns) do
    ~H"""
    <div class="form-control">
      <input type="hidden" name="provider_form[fast]" value="false" />
      <label class="label cursor-pointer justify-start gap-3">
        <input
          type="checkbox"
          name="provider_form[fast]"
          value="true"
          checked={@provider_form.fast == true}
          class="toggle toggle-sm toggle-primary"
        />
        <span class="text-sm font-medium">Fast mode</span>
      </label>
      <p class="text-xs text-base-content/60">
        Answers sooner on the models that offer it, at about twice the price per token.
      </p>
    </div>
    """
  end

  defp fast_provider?(provider), do: :fast in Descriptor.fetch!(provider).config_keys

  defp effort_levels(provider, model) do
    provider |> ModelCatalog.effort_levels_for(model) |> Enum.map(&Atom.to_string/1)
  end

  # The Voice tab: Talk to Fermix's form, then StackChan. The step's footer
  # closes the page, below every section, and submits the form by its id.
  defp realtime_pane(assigns) do
    ~H"""
    <div>
      <.pane_header title="Voice" subtitle="Talk to Fermix out loud and hear it answer." />

      <form
        id="realtime-form"
        phx-change="change_realtime"
        phx-submit="save_realtime"
        class="mt-6 space-y-5"
      >
        <.realtime_primary_fields form={@realtime_form} />
        <.realtime_secret_field form={@realtime_form} />
        <.realtime_limit_fields form={@realtime_form} />
      </form>

      <Accessories.panel :if={@accessories} accessories={@accessories} />

      <.form_actions
        active_tab={@active_tab}
        tabs={@tabs}
        save_label="Save voice"
        form="realtime-form"
      />
    </div>
    """
  end

  # The Phone calls tab (M94 §12): its page, then the step's footer, whose
  # Save and Save & next submit the page's settings form.
  defp phone_calls_pane(assigns) do
    ~H"""
    <div>
      <PhoneCalls.pane :if={@phone_calls} phone_calls={@phone_calls} />

      <.form_actions
        active_tab={@active_tab}
        tabs={@tabs}
        save_label="Save phone calls"
        form={PhoneCalls.form_id()}
      />
    </div>
    """
  end

  attr :form, :map, required: true

  defp realtime_primary_fields(assigns) do
    ~H"""
    <div class="grid items-start gap-4 @xl:grid-cols-2">
      <label class="form-control w-full">
        <span class="label pb-1 text-sm font-medium">Talk to Fermix</span>
        <select name="realtime_form[enabled]" class="select select-bordered w-full bg-base-100">
          <option value="false" selected={!@form.enabled}>Disabled</option>
          <option value="true" selected={@form.enabled}>Enabled</option>
        </select>
      </label>

      <label class="form-control w-full">
        <span class="label pb-1 text-sm font-medium">
          Model
          <.field_info text="Live and Grok hand tools, memory and reasoning to your Fermix agent and bill by the minute." />
        </span>
        <select name="realtime_form[model]" class="select select-bordered w-full bg-base-100">
          <option :for={model <- @form.models} value={model.id} selected={model.id == @form.model}>
            {model.label}
          </option>
        </select>
      </label>

      <label class="form-control w-full">
        <span class="label pb-1 text-sm font-medium">Voice</span>
        <select name="realtime_form[voice]" class="select select-bordered w-full bg-base-100">
          <option :for={voice <- @form.voices} value={voice} selected={voice == @form.voice}>
            {voice}
          </option>
        </select>
      </label>

      <label :if={!@form.hands_off_tasks?} class="form-control w-full">
        <span class="label pb-1 text-sm font-medium">Reasoning effort</span>
        <select
          name="realtime_form[reasoning_effort]"
          class="select select-bordered w-full bg-base-100"
        >
          <option
            :for={effort <- @form.reasoning_efforts}
            value={effort}
            selected={effort == @form.reasoning_effort}
          >
            {effort}
          </option>
        </select>
      </label>
    </div>
    """
  end

  attr :form, :map, required: true

  # The key field follows the provider the chosen model dials: the OpenAI
  # provider key for both OpenAI engines, the SpaceXAI provider key for Grok.
  defp realtime_secret_field(assigns) do
    assigns =
      assign(assigns, :api_key_set, Map.fetch!(assigns.form.api_keys_set, assigns.form.provider))

    ~H"""
    <label class="form-control w-full max-w-xl">
      <span class="label pb-1 text-sm font-medium">
        {realtime_key_label(@form.provider)}
        <.field_info text={realtime_key_info(@form.provider)} />
      </span>
      <input
        type="password"
        name="realtime_form[api_key]"
        placeholder={secret_placeholder(@api_key_set)}
        class="input input-bordered w-full bg-base-100 font-mono"
        value=""
      />
      <span class="label pt-1 text-xs text-base-content/60">
        Leave blank to keep the current key.
      </span>
    </label>
    """
  end

  defp realtime_key_label("openai"), do: "OpenAI API key for voice"
  defp realtime_key_label("xai"), do: "SpaceXAI API key for Grok voice"

  defp realtime_key_info("openai"),
    do:
      "Realtime and Live use the OpenAI provider's API key; a ChatGPT sign-in does not authorize voice."

  defp realtime_key_info("xai"),
    do:
      "Grok voice uses the SpaceXAI provider's API key; a SpaceXAI sign-in does not authorize it."

  attr :text, :string, required: true

  # Info "i" beside a field's label: an explanation longer than the one short
  # line under a field, kept behind the control so it never runs out of the pane.
  defp field_info(assigns) do
    ~H"""
    <span class="tooltip tooltip-right z-10 text-base-content/45" data-tip={@text}>
      <.icon name="hero-information-circle" class="size-4" />
      <span class="sr-only">{@text}</span>
    </span>
    """
  end

  attr :form, :map, required: true

  defp realtime_limit_fields(assigns) do
    ~H"""
    <div class="grid items-start gap-4 lg:grid-cols-2">
      <.number_field
        label="Max session minutes"
        name="realtime_form[max_session_minutes]"
        value={@form.max_session_minutes}
      />
      <label class="form-control w-full">
        <span class="label pb-1 text-sm font-medium">Save transcripts</span>
        <select
          name="realtime_form[persist_transcripts]"
          class="select select-bordered w-full bg-base-100"
        >
          <option value="false" selected={!@form.persist_transcripts}>No</option>
          <option value="true" selected={@form.persist_transcripts}>Yes</option>
        </select>
      </label>
    </div>
    """
  end

  defp channels_pane(assigns) do
    sections = channel_sections(assigns.channels_form, assigns.report)
    editing = assigns.channels_form.editing
    editing_section = Enum.find(sections, &(&1.channel == editing)) || hd(sections)

    assigns =
      assign(assigns,
        channel_sections: sections,
        editing_section: editing_section,
        editing: editing
      )

    ~H"""
    <div>
      <.pane_header
        title="Channel coverage"
        subtitle="Add the tokens and owner IDs for the message surfaces this host should accept."
      />

      <section class="mt-6 space-y-3">
        <p class="text-xs text-base-content/60">
          Pick a channel to add its tokens and owner ID. Each channel is independent; there is
          no primary. Configure as many as you need.
        </p>
        <div class="grid gap-2 @xl:grid-cols-2 @3xl:grid-cols-3">
          <button
            :for={section <- @channel_sections}
            type="button"
            phx-click="select_channel"
            phx-value-channel={Atom.to_string(section.channel)}
            class={channel_card_class(section.channel, @editing)}
          >
            <span class="font-medium">{section.title}</span>
            <.status_pill status={section.status} />
          </button>
        </div>
      </section>

      <div :if={@editing == :mobile} class="mt-6">
        <Phone.panel phone={@phone} />
      </div>

      <form :if={@editing != :mobile} phx-submit="save_channels" class="mt-6 space-y-5">
        <.integration_panel title={@editing_section.title} status={@editing_section.status}>
          <.channel_field :for={field <- @editing_section.fields} field={field} />
        </.integration_panel>

        <.form_actions active_tab={@active_tab} tabs={@tabs} save_label="Save channel" />
      </form>
    </div>
    """
  end

  defp plugins_pane(assigns) do
    ~H"""
    <div>
      <.pane_header
        title="Integrations"
        subtitle="Connect an integration to sign in and enable its tools. Provider setup (like a Google OAuth client) sits with each group below."
      />

      <div :if={@plugin_summary[:core_features] not in [nil, []]} class="mt-5">
        <div class="space-y-2">
          <.core_feature_card :for={card <- @plugin_summary.core_features} card={card} />
        </div>
        <%!-- Only the cards on this page install from here. On-device speech
             installs from the Voice notes tab and reports there. --%>
        <div :if={transient_status?(@meetbot_install)} class="mt-2 space-y-1">
          <.install_banner state={@meetbot_install} />
        </div>
        <hr class="my-6 border-base-300" />
      </div>

      <.google_plugin_group
        :if={@plugin_summary.available}
        plugin_summary={@plugin_summary}
        plugin_auth_url={@plugin_auth_url}
        embed?={@embed?}
      />

      <.provider_plugin_group
        :for={group <- oauth_provider_groups(@plugin_summary)}
        oauth={group.oauth}
        plugins={group.plugins}
        catalog={group.catalog}
        installing_plugins={@installing_plugins}
        plugin_auth_url={@plugin_auth_url}
        embed?={@embed?}
      />

      <div
        :if={@plugin_summary.available && ungrouped_plugins(@plugin_summary) != []}
        class="mt-5 flex flex-col gap-2"
      >
        <.plugin_card
          :for={plugin <- ungrouped_plugins(@plugin_summary)}
          plugin={plugin}
          embed?={@embed?}
        />
      </div>

      <section :if={@plugin_summary.available} class="mt-5">
        <p :if={@plugin_summary.index_error} class="text-xs text-warning">
          Catalog index unavailable: {@plugin_summary.index_error}. Installed plugins still work.
        </p>
        <div :if={ungrouped_catalog(@plugin_summary) != []} class="flex flex-col gap-2">
          <.catalog_card
            :for={entry <- ungrouped_catalog(@plugin_summary)}
            entry={entry}
            installing?={entry.name in @installing_plugins}
          />
        </div>
      </section>

      <.info_panel :if={!@plugin_summary.available} class="mt-5">
        <p>Plugin catalog unavailable: {@plugin_summary.error}</p>
      </.info_panel>

      <.oauth_client_modal oauth_modal={@oauth_modal} plugin_summary={@plugin_summary} />
      <.resource_picker_modal picker={@resource_picker} />
      <.computer_history_apps_modal picker={@computer_history_picker} />
      <.meetings_config_modal
        open?={@meetings_config_open?}
        meetings_form={@meetings_form}
        meetbot_install={@meetbot_install}
        meetbot_signin={@meetbot_signin}
      />

      <.step_actions active_tab={@active_tab} tabs={@tabs} />
    </div>
    """
  end

  # A native-driver feature card (computer-use / computer-history), §22.6/§22.7. One
  # compact row like the plugin cards — logo, name, status, actions on the right — with
  # no inline description (details ride the info-icon tooltip + docs link). Computer-
  # history's app allowlist is chosen in a modal on Enable, never a visible text field.
  attr :card, :map, required: true

  defp core_feature_card(assigns) do
    ~H"""
    <section
      data-feature-name={@card.name}
      class="flex w-full items-center gap-3 rounded-box border border-base-300 bg-base-100/80 p-3 shadow-sm"
    >
      <img
        :if={@card.logo}
        src={@card.logo}
        alt=""
        class="size-8 shrink-0 object-contain"
        loading="lazy"
      />
      <div
        :if={!@card.logo}
        class="grid size-8 shrink-0 place-items-center rounded-field border border-base-300 bg-base-100 text-sm font-semibold"
      >
        {String.first(@card.display_name)}
      </div>

      <div class="min-w-0 flex-1">
        <div class="flex items-center gap-2">
          <h4 class="truncate text-sm font-semibold">{@card.display_name}</h4>
          <span :if={@card.version} class="shrink-0 text-xs text-base-content/45">
            v{@card.version}
          </span>
          <.status_pill :if={@card.status != :not_configured} status={@card.status} />
        </div>
        <p
          :if={@card.kind == :computer_history and @card.enabled?}
          class="mt-0.5 truncate text-xs text-base-content/50"
        >
          {ch_recording_summary(@card.app_count)}
        </p>
        <p
          :if={Map.get(@card, :description) && !(@card.kind == :computer_history and @card.enabled?)}
          class="mt-0.5 truncate text-xs text-base-content/50"
        >
          {@card.description}
        </p>
      </div>

      <div class="flex shrink-0 items-center gap-1">
        <button
          :if={!@card.enabled? and @card.kind == :computer_history}
          type="button"
          class="btn btn-primary btn-xs"
          phx-click="open_computer_history_apps"
        >
          Enable
        </button>
        <button
          :if={!@card.enabled? and @card.kind == :computer_use}
          type="button"
          class="btn btn-primary btn-xs"
          phx-click="plugin_enable"
          phx-value-name={@card.name}
        >
          Enable
        </button>
        <button
          :if={@card.enabled? and @card.kind == :computer_history}
          type="button"
          class="btn btn-ghost btn-xs"
          phx-click="open_computer_history_apps"
        >
          Edit apps
        </button>
        <button
          :if={@card.enabled? and @card.kind in [:computer_use, :computer_history]}
          type="button"
          class="btn btn-ghost btn-xs"
          phx-click="plugin_disable"
          phx-value-name={@card.name}
        >
          Disable
        </button>
        <button
          :if={!@card.enabled? and @card.kind == :meetings}
          type="button"
          class="btn btn-primary btn-xs"
          phx-click="enable_meetings"
        >
          Enable
        </button>
        <button
          :if={@card.kind == :meetings}
          type="button"
          class="btn btn-ghost btn-xs"
          phx-click="open_meetings_config"
        >
          Configure
        </button>
        <button
          :if={@card.enabled? and @card.kind == :meetings}
          type="button"
          class="btn btn-ghost btn-xs"
          phx-click="disable_meetings"
        >
          Disable
        </button>
        <button
          :if={@card.kind == :computer_history}
          type="button"
          class="btn btn-ghost btn-xs"
          phx-click="computer_history_grant"
        >
          Grant
        </button>
        <button
          :if={@card.kind == :computer_use}
          type="button"
          class="btn btn-ghost btn-xs"
          phx-click="computer_use_grant"
        >
          Grant
        </button>
        <span class="tooltip tooltip-left z-10" data-tip={@card.tooltip}>
          <a
            href={@card.docs_url}
            target="_blank"
            rel="noopener noreferrer"
            class="btn btn-ghost btn-xs btn-circle text-base-content/60 hover:text-base-content"
            aria-describedby={"#{@card.name}-details"}
            aria-label={"About #{@card.display_name}: open docs"}
          >
            <.icon name="hero-information-circle" class="size-4" />
          </a>
        </span>
      </div>
      <p id={"#{@card.name}-details"} class="sr-only">{@card.tooltip}</p>
    </section>
    """
  end

  defp ch_recording_summary(0), do: "No apps selected yet; Edit apps to choose."
  defp ch_recording_summary(1), do: "Recording 1 app."
  defp ch_recording_summary(n) when is_integer(n), do: "Recording #{n} apps."

  defp search_pane(assigns) do
    ~H"""
    <div>
      <.pane_header
        title="Search backend"
        subtitle="Choose the public web search provider and save optional provider keys in the OS keyring."
      />

      <form phx-change="search_changed" phx-submit="save_search" class="mt-6 space-y-6">
        <fieldset>
          <legend class="text-sm font-medium text-base-content/80">Provider</legend>
          <div class="mt-2 grid gap-3 @xl:grid-cols-2 @5xl:grid-cols-4">
            <.search_backend_option
              value="duckduckgo"
              label="DuckDuckGo"
              description="Keyless HTML results"
              checked={@search_form.backend == :duckduckgo}
            />
            <.search_backend_option
              value="tavily"
              label="Tavily"
              description="API-backed search"
              checked={@search_form.backend == :tavily}
            />
            <.search_backend_option
              value="exa"
              label="Exa"
              description="Neural web search"
              checked={@search_form.backend == :exa}
            />
            <.search_backend_option
              value="parallel"
              label="Parallel"
              description="Research search API"
              checked={@search_form.backend == :parallel}
            />
            <.search_backend_option
              value="brave"
              label="Brave"
              description="Independent search API"
              checked={@search_form.backend == :brave}
            />
            <.search_backend_option
              value="perplexity"
              label="Perplexity"
              description="Structured search API"
              checked={@search_form.backend == :perplexity}
            />
            <.search_backend_option
              value="firecrawl"
              label="Firecrawl"
              description="Web search API"
              checked={@search_form.backend == :firecrawl}
            />
          </div>
        </fieldset>

        <div class="max-w-xl">
          <.secret_input
            :if={@search_form.backend == :tavily}
            label="Tavily API key"
            name="search_form[tavily_api_key]"
            set={@search_form.tavily_api_key_set}
          />
          <.secret_input
            :if={@search_form.backend == :exa}
            label="Exa API key"
            name="search_form[exa_api_key]"
            set={@search_form.exa_api_key_set}
          />
          <.secret_input
            :if={@search_form.backend == :parallel}
            label="Parallel API key"
            name="search_form[parallel_api_key]"
            set={@search_form.parallel_api_key_set}
          />
          <.secret_input
            :if={@search_form.backend == :perplexity}
            label="Perplexity API key"
            name="search_form[perplexity_api_key]"
            set={@search_form.perplexity_api_key_set}
          />
          <.secret_input
            :if={@search_form.backend == :firecrawl}
            label="Firecrawl API key"
            name="search_form[firecrawl_api_key]"
            set={@search_form.firecrawl_api_key_set}
          />
          <p :if={@search_form.backend == :duckduckgo} class="text-sm text-base-content/60">
            DuckDuckGo needs no API key.
          </p>
        </div>

        <div class="max-w-xl">
          <.secret_input
            label="Brave Search API key (web and place search)"
            name="search_form[brave_api_key]"
            set={@search_form.brave_api_key_set}
          />
        </div>

        <.place_search_note search_form={@search_form} />

        <.form_actions active_tab={@active_tab} tabs={@tabs} save_label="Save search" />
      </form>
    </div>
    """
  end

  attr :search_form, :map, required: true

  # `place_search` shares the ONE Brave credential (MILESTONE_31 §14.1), so its
  # readiness belongs on this pane whatever the selected web backend — Brave does
  # not have to be the active web search backend for the tool to work. In the
  # Fermix Mac app it searches Apple Maps by default and needs no key (M72
  # §14.1), so the note follows the place backend in force. The retention posture (§13.4) is stated
  # here because this is where the operator decides to save the key.
  defp place_search_note(assigns) do
    ~H"""
    <div
      class="rounded-box border border-base-300 bg-base-200/60 p-4 text-sm leading-6 text-base-content/70"
      data-place-search={place_search_state(@search_form.place_ready)}
    >
      <p>{place_search_status(@search_form.place_backend, @search_form.place_ready)}</p>
      <p :if={@search_form.place_backend == :brave} class="pt-1 text-xs">
        Each web and place call is metered separately. Place results are transient; only the
        final answer persists, as ordinary chat history.
        <a
          class="link"
          href="https://api-dashboard.search.brave.com/documentation/services/place-search"
          target="_blank"
          rel="noreferrer"
        >
          Brave API docs
        </a>
      </p>
      <p :if={@search_form.place_backend in [:apple_maps, :computer]} class="pt-1 text-xs">
        Apple Maps searches are not metered. Place results are transient; only the final answer
        persists, as ordinary chat history.
      </p>
    </div>
    """
  end

  defp place_search_state(true), do: "ready"
  defp place_search_state(false), do: "unconfigured"

  defp place_search_status(:brave, true),
    do: "place_search is ready; it uses the saved Brave Search API key."

  defp place_search_status(:brave, false),
    do:
      "place_search (businesses, hours, ratings, contact details) needs a Brave Search API key. " <>
        "Brave does not have to be your web backend."

  defp place_search_status(:apple_maps, true),
    do: "place_search is ready; it searches Apple Maps and needs no key."

  defp place_search_status(:apple_maps, false),
    do:
      "place_search is set to Apple Maps, which this build cannot run (Doctor says why). Set " <>
        "[fermix_core.tools.place_search] backend = \"brave\" and save a Brave key to search Brave."

  defp place_search_status(:computer, true),
    do:
      "place_search is ready; it searches Apple Maps on a Mac of yours while one is online, " <>
        "and needs no key."

  defp place_search_status(:computer, false),
    do:
      "place_search is set to Apple Maps on a Mac, and no Mac linked to this home offers it " <>
        "yet (Doctor says why). Set [fermix_core.tools.place_search] backend = \"brave\" and " <>
        "save a Brave key to search Brave."

  defp media_pane(assigns) do
    ~H"""
    <div>
      <.pane_header
        title="Image generation"
        subtitle="Pick the backend for the generate_image tool and set its API key here. The OpenAI and SpaceXAI keys are the same keys those providers use for chat; Google uses its own Gemini key."
      />

      <form phx-change="image_changed" phx-submit="save_image" class="mt-6 space-y-6">
        <fieldset>
          <legend class="text-sm font-medium text-base-content/80">Backend</legend>
          <div class="mt-2 grid gap-3 @xl:grid-cols-2 @4xl:grid-cols-3">
            <.image_backend_option
              value="openai"
              label="OpenAI"
              description="gpt-image · reuses your OpenAI key"
              checked={@image_form.backend == :openai}
            />
            <.image_backend_option
              value="xai"
              label="SpaceXAI"
              description="grok image · reuses your SpaceXAI key"
              checked={@image_form.backend == :xai}
            />
            <.image_backend_option
              value="google"
              label="Google"
              description="Gemini image · needs a Gemini key"
              checked={@image_form.backend == :google}
            />
          </div>
        </fieldset>

        <div class="max-w-xl space-y-4">
          <div :if={@image_form.backend == :openai} class="space-y-2">
            <.secret_input
              label="OpenAI API key"
              name="image_form[openai_api_key]"
              set={@image_form.openai_api_key_set}
            />
            <p :if={@image_form.openai_api_key_set} class="text-sm text-success">
              Already configured. Leave blank to keep it, or paste a new key to replace it.
            </p>
          </div>
          <div :if={@image_form.backend == :xai} class="space-y-2">
            <.secret_input
              label="SpaceXAI API key"
              name="image_form[xai_api_key]"
              set={@image_form.xai_api_key_set}
            />
            <p :if={@image_form.xai_api_key_set} class="text-sm text-success">
              Already configured. Leave blank to keep it, or paste a new key to replace it.
            </p>
          </div>
          <div :if={@image_form.backend == :google} class="space-y-2">
            <.secret_input
              label="Gemini API key"
              name="image_form[google_api_key]"
              set={@image_form.google_api_key_set}
            />
            <p :if={@image_form.google_api_key_set} class="text-sm text-success">
              Already configured. Leave blank to keep it, or paste a new key to replace it.
            </p>
          </div>

          <.select_field
            label="Model"
            name="image_form[model]"
            options={@image_form.model_options}
            value={@image_form.model}
          />
          <p class="text-sm text-base-content/60">
            Choose the image model for this backend.
          </p>
        </div>

        <.form_actions active_tab={@active_tab} tabs={@tabs} save_label="Save media" />
      </form>
    </div>
    """
  end

  defp transcription_pane(assigns) do
    ~H"""
    <div>
      <.pane_header
        title="Voice-note transcription"
        subtitle="Pick the speech-to-text backend for inbound voice notes and set its API key. OpenAI and SpaceXAI can reuse your chat-provider key; a key set here overrides it."
      />

      <form phx-change="transcription_changed" phx-submit="save_transcription" class="mt-6 space-y-6">
        <fieldset>
          <legend class="text-sm font-medium text-base-content/80">Backend</legend>
          <div class="mt-2 grid gap-3 @xl:grid-cols-2 @4xl:grid-cols-3">
            <.transcription_backend_option
              value="openai"
              label="OpenAI"
              description="gpt-4o-mini-transcribe · reuses your OpenAI key"
              checked={@transcription_form.backend == :openai}
            />
            <.transcription_backend_option
              value="xai"
              label="SpaceXAI"
              description="Grok STT · reuses your SpaceXAI key"
              checked={@transcription_form.backend == :xai}
            />
            <.transcription_backend_option
              value="deepgram"
              label="Deepgram"
              description="nova-3 · needs a Deepgram key"
              checked={@transcription_form.backend == :deepgram}
            />
            <.transcription_backend_option
              :if={local_listed?(@transcription_form.local_offer)}
              value="local"
              label="On-device"
              description={local_backend_description(@transcription_form.local_offer)}
              checked={@transcription_form.backend == :local}
              disabled={@transcription_form.local_offer != :offer}
            />
          </div>
        </fieldset>

        <div class="max-w-xl space-y-4">
          <div :if={@transcription_form.backend == :openai} class="space-y-2">
            <.secret_input
              label="OpenAI API key"
              name="transcription_form[api_key]"
              set={@transcription_form.openai_api_key_set}
            />
            <p class="text-sm text-base-content/70">
              Optional; leave blank to reuse your OpenAI chat key from the Provider tab.
            </p>
            <p :if={@transcription_form.openai_api_key_set} class="text-sm text-success">
              Already configured. Leave blank to keep it, or paste a new key to replace it.
            </p>
          </div>
          <div :if={@transcription_form.backend == :xai} class="space-y-2">
            <.secret_input
              label="SpaceXAI API key"
              name="transcription_form[api_key]"
              set={@transcription_form.xai_api_key_set}
            />
            <p class="text-sm text-base-content/70">
              Required; SpaceXAI STT needs an API key (the Grok subscription/OAuth won't work here).
              Leave blank only if your SpaceXAI provider is configured with an API key.
            </p>
            <p :if={@transcription_form.xai_api_key_set} class="text-sm text-success">
              Already configured. Leave blank to keep it, or paste a new key to replace it.
            </p>
          </div>
          <div :if={@transcription_form.backend == :deepgram} class="space-y-2">
            <.secret_input
              label="Deepgram API key"
              name="transcription_form[api_key]"
              set={@transcription_form.deepgram_api_key_set}
            />
            <p class="text-sm text-base-content/70">Required.</p>
            <p :if={@transcription_form.deepgram_api_key_set} class="text-sm text-success">
              Already configured. Leave blank to keep it, or paste a new key to replace it.
            </p>
          </div>

          <%!-- Where the choice cannot be made the option card above carries the
               reason, and nothing below would be true there. --%>
          <div
            :if={@transcription_form.backend == :local and @transcription_form.local_offer == :offer}
            class="space-y-2"
          >
            <p class="text-sm text-base-content/70">
              No key needed. Selecting this backend installs the speech engine and its
              model into your Fermix home; nothing is downloaded until you pick it.
            </p>
            <p class={local_state_class(@transcription_form.local_state)}>
              {local_state_message(@transcription_form.local_state)}
            </p>
            <.install_banner :if={transient_status?(@local_install)} state={@local_install} />
          </div>

          <div :if={@transcription_form.model_options != []} class="space-y-2">
            <.select_field
              label="Model"
              name="transcription_form[model]"
              options={@transcription_form.model_options}
              value={@transcription_form.model}
            />
            <p class="text-sm text-base-content/60">
              Choose the model for this backend.
            </p>
          </div>
        </div>

        <.dictation_fields form={@transcription_form} />

        <.form_actions active_tab={@active_tab} tabs={@tabs} save_label="Save transcription" />
      </form>
    </div>
    """
  end

  attr :form, :map, required: true

  # Dictation follows voice notes until a provider of its own is chosen. Its key
  # is asked for only then: voice notes' own is above.
  defp dictation_fields(assigns) do
    ~H"""
    <div class="max-w-xl space-y-4">
      <label class="form-control w-full">
        <span class="label pb-1 text-sm font-medium">Dictate with</span>
        <select
          name="transcription_form[dictation_backend]"
          class="select select-bordered w-full bg-base-100"
        >
          <option
            :for={{value, label} <- @form.dictation_options}
            value={value}
            selected={value == @form.dictation_backend}
          >
            {label}
          </option>
        </select>
        <span
          :if={@form.dictation_backend == "" and @form.backend == :local}
          class="label pt-1 text-xs text-base-content/60"
        >
          On-device transcription cannot dictate live. Choose another.
        </span>
      </label>
      <.secret_input
        :if={@form.dictation_backend not in ["", Atom.to_string(@form.backend)]}
        label={dictation_key_label(@form)}
        name="transcription_form[dictation_api_key]"
        set={dictation_key_set?(@form)}
      />
    </div>
    """
  end

  defp dictation_key_label(form) do
    {_value, provider} = List.keyfind(form.dictation_options, form.dictation_backend, 0)
    "#{provider} API key"
  end

  defp dictation_key_set?(%{dictation_backend: "openai"} = form), do: form.openai_api_key_set
  defp dictation_key_set?(%{dictation_backend: "xai"} = form), do: form.xai_api_key_set
  defp dictation_key_set?(%{dictation_backend: "deepgram"} = form), do: form.deepgram_api_key_set

  attr :open?, :boolean, required: true
  attr :meetings_form, :map, required: true
  attr :meetbot_install, :map, default: nil
  attr :meetbot_signin, :map, default: nil

  defp meetings_config_modal(%{open?: false} = assigns), do: ~H""

  defp meetings_config_modal(assigns) do
    ~H"""
    <div
      id="meetings-config"
      class="fixed inset-0 z-50 grid place-items-center bg-base-300/70 p-4 backdrop-blur-sm"
      phx-window-keydown="close_meetings_config"
      phx-key="Escape"
    >
      <form
        phx-submit="save_meetings"
        class="flex max-h-[86vh] w-full max-w-lg flex-col rounded-box border border-base-300 bg-base-100 shadow-lg"
        role="dialog"
        aria-modal="true"
        aria-label="Configure the meeting notetaker"
        phx-click-away="close_meetings_config"
        phx-mounted={JS.focus_first()}
      >
        <div class="flex items-center gap-3 border-b border-base-300 px-5 py-4">
          <.meetings_logo />
          <div class="min-w-0 flex-1">
            <h3 class="text-base font-semibold">Meeting Notetaker</h3>
            <p class="truncate text-xs text-base-content/55">
              Attends only when you ask, one meeting at a time.
            </p>
          </div>
          <button
            type="button"
            class="btn btn-ghost btn-xs btn-circle"
            phx-click="close_meetings_config"
            aria-label="Close"
          >
            <.icon name="hero-x-mark" class="size-4" />
          </button>
        </div>

        <div class="flex-1 space-y-5 overflow-y-auto px-5 py-4">
          <div class="space-y-3">
            <.toggle_input
              label="Enabled"
              name="meetings_form[enabled]"
              checked={@meetings_form.enabled}
              hint="Installs the notetaker on first enable · restart to apply."
            />
            <.install_banner :if={transient_status?(@meetbot_install)} state={@meetbot_install} />

            <.text_input
              label="Display name"
              name="meetings_form[bot_name]"
              value={@meetings_form.bot_name}
            />
            <.toggle_input
              label="Announce itself in the chat"
              name="meetings_form[announce]"
              checked={@meetings_form.announce}
              hint="Posts one consent line on admit, then stays silent."
            />
            <.text_input
              label="Announcement message"
              name="meetings_form[announce_message]"
              value={@meetings_form.announce_message}
            />
            <p class="text-xs text-base-content/55">
              Blank uses the built-in consent line, which names the notetaker and you.
            </p>
          </div>

          <div class="space-y-2">
            <p class="text-xs font-semibold uppercase tracking-wide text-base-content/45">
              Providers
            </p>

            <details class="group rounded-field border border-base-300">
              <summary class="flex cursor-pointer list-none items-center gap-3 px-3 py-2.5">
                <.meet_logo />
                <span class="min-w-0 flex-1">
                  <span class="block text-sm font-medium">Google Meet</span>
                  <span class="block text-xs text-base-content/55">
                    Joins as a signed-in bot account
                  </span>
                </span>
                <.status_pill status={meet_readiness_status(@meetings_form)} />
                <.icon
                  name="hero-chevron-right"
                  class="size-4 text-base-content/40 transition group-open:rotate-90"
                />
              </summary>
              <div class="space-y-3 border-t border-base-300 px-3 pb-3 pt-3">
                <p class="text-xs text-base-content/70">
                  The bot signs in once with its own Google account, then joins by knocking like
                  any guest; only the meeting URL crosses the wire. Add its email to a meeting's
                  invite and it skips the waiting room. Google Meet won't work until the bot is
                  signed in.
                </p>
                <button
                  type="button"
                  class="btn btn-outline btn-xs"
                  phx-click="meetbot_signin"
                  disabled={not meetbot_ready?(@meetings_form) or signin_running?(@meetbot_signin)}
                >
                  {if @meetings_form.signed_in?, do: "Sign in again", else: "Sign the bot in"}
                </button>
                <p :if={not meetbot_ready?(@meetings_form)} class="text-xs text-base-content/55">
                  {meetbot_signin_hint(@meetings_form)}
                </p>
                <.install_banner :if={transient_status?(@meetbot_signin)} state={@meetbot_signin} />
              </div>
            </details>

            <details
              class="group rounded-field border border-base-300"
              open={meetings_zoom_present?(@meetings_form)}
            >
              <summary class="flex cursor-pointer list-none items-center gap-3 px-3 py-2.5">
                <.zoom_logo />
                <span class="min-w-0 flex-1">
                  <span class="block text-sm font-medium">Zoom</span>
                  <span class="block text-xs text-base-content/55">
                    Via Zoom RTMS: your own or a consenting host's meetings
                  </span>
                </span>
                <.icon
                  name="hero-chevron-right"
                  class="size-4 text-base-content/40 transition group-open:rotate-90"
                />
              </summary>
              <div class="space-y-3 border-t border-base-300 px-3 pb-3 pt-3">
                <.text_input
                  label="Account ID"
                  name="meetings_form[zoom_account_id]"
                  value={@meetings_form.zoom_account_id}
                />
                <.text_input
                  label="Client ID"
                  name="meetings_form[zoom_client_id]"
                  value={@meetings_form.zoom_client_id}
                />
                <.secret_input
                  label="Client secret"
                  name="meetings_form[zoom_client_secret]"
                  set={@meetings_form.zoom_client_secret_set}
                />
                <p :if={@meetings_form.zoom_client_secret_set} class="text-xs text-success">
                  Already set. Leave blank to keep it, or paste a new secret to replace it.
                </p>
                <.text_input
                  label="Webhook subscription ID"
                  name="meetings_form[zoom_ws_subscription_id]"
                  value={@meetings_form.zoom_ws_subscription_id}
                />
                <p class="text-xs text-base-content/55">
                  RTMS reaches only meetings hosted by your Zoom account, or a host who enabled
                  your app. That is a Zoom limit, not a missing key.
                </p>
              </div>
            </details>
          </div>

          <label class="form-control w-full">
            <span class="label pb-1 text-sm font-medium">Transcription</span>
            <select
              name="meetings_form[transcription_backend]"
              class="select select-bordered w-full bg-base-100"
            >
              <option
                :for={option <- @meetings_form.backend_options}
                value={option}
                selected={option == @meetings_form.transcription_backend}
                disabled={option == "local" and @meetings_form.local_offer != :offer}
              >
                {meetings_backend_label(option, @meetings_form.local_offer)}
              </option>
            </select>
            <span class="label pt-1 text-xs text-base-content/60">
              Blank uses whatever the Voice notes tab is set to.
            </span>
          </label>
        </div>

        <div class="flex items-center justify-end gap-2 border-t border-base-300 px-5 py-3">
          <button type="button" class="btn btn-ghost btn-sm" phx-click="close_meetings_config">
            Close
          </button>
          <button type="submit" class="btn btn-primary btn-sm">Save</button>
        </div>
      </form>
    </div>
    """
  end

  # Zoom pre-expands when it already carries config, so a configured operator sees
  # their credentials without a click; Meet stays collapsed behind its sign-in step.
  defp meetings_zoom_present?(form) do
    form.zoom_account_id != "" or form.zoom_client_id != "" or form.zoom_client_secret_set or
      form.zoom_ws_subscription_id != ""
  end

  defp signin_running?(%{running?: true}), do: true
  defp signin_running?(_state), do: false

  # The Meet lane's real readiness, in one place: installed alone is NOT ready —
  # a signed-in bot account is what lets it join, so the honest in-between state
  # is amber, never a green "installed".
  defp meet_readiness_status(%{sidecar_installed?: false}), do: :not_installed
  defp meet_readiness_status(%{browser_installed?: false}), do: :preparing_browser
  defp meet_readiness_status(%{signed_in?: true}), do: :ready
  defp meet_readiness_status(_form), do: :needs_signin

  # An install/sign-in banner is transient: the spinner while it runs and the
  # error if it fails, never a permanent success line — the readiness pill owns
  # the at-rest state.
  defp transient_status?(%{running?: true}), do: true
  defp transient_status?(%{kind: :error}), do: true
  defp transient_status?(_state), do: false

  # The Meeting Notetaker mark in the Fermix logo language (blue screen + two
  # participants) — mirrors setup_live/meetings_logo.svg for the modal header.
  defp meetings_logo(assigns) do
    ~H"""
    <svg class="size-8 shrink-0" viewBox="0 0 24 24" fill="none" aria-hidden="true">
      <rect x="2" y="3" width="20" height="12.5" rx="2.4" fill="#2b5cff" />
      <rect x="10.25" y="15.5" width="3.5" height="2.6" fill="#2b5cff" />
      <rect x="6.5" y="18" width="11" height="2.2" rx="1.1" fill="#2b5cff" />
      <circle cx="9.4" cy="8.2" r="1.75" fill="#fff" />
      <circle cx="14.6" cy="8.6" r="1.4" fill="#fff" fill-opacity="0.82" />
      <path d="M6.1 12.9 Q6.1 10.3 9.4 10.3 Q12.05 10.3 12.5 12.2 L6.1 12.9 Z" fill="#fff" />
      <path
        d="M11.7 12.4 Q11.7 9.7 14.6 9.7 Q17.2 9.7 17.2 12.1 L11.7 12.4 Z"
        fill="#fff"
        fill-opacity="0.82"
      />
    </svg>
    """
  end

  # Google Meet's camera mark, in its own colors — a provider identifier, not a
  # Fermix-owned logo.
  defp meet_logo(assigns) do
    ~H"""
    <svg class="size-7 shrink-0" viewBox="0 0 24 24" fill="none" aria-hidden="true">
      <rect x="2.5" y="6" width="14" height="12" rx="2.4" fill="#00ac47" />
      <path d="M16.5 10 L21 7.2 V16.8 L16.5 14 Z" fill="#00832d" />
      <path d="M2.5 8.4 A2.4 2.4 0 0 1 4.9 6 H10.5 V12 H2.5 Z" fill="#0066da" />
      <path d="M10.5 6 H14.1 A2.4 2.4 0 0 1 16.5 8.4 V10 L10.5 10 Z" fill="#e94235" />
      <path d="M2.5 12 H10.5 V18 H4.9 A2.4 2.4 0 0 1 2.5 15.6 Z" fill="#ffba00" />
    </svg>
    """
  end

  # Zoom's video-camera mark on its blue tile.
  defp zoom_logo(assigns) do
    ~H"""
    <svg class="size-7 shrink-0" viewBox="0 0 24 24" fill="none" aria-hidden="true">
      <rect x="2" y="3" width="20" height="18" rx="4.4" fill="#2D8CFF" />
      <path
        d="M7 9.6 A1.3 1.3 0 0 1 8.3 8.3 H12.4 A1.3 1.3 0 0 1 13.7 9.6 V14.4 A1.3 1.3 0 0 1 12.4 15.7 H8.3 A1.3 1.3 0 0 1 7 14.4 Z"
        fill="#fff"
      />
      <path d="M14.3 10.7 L17 9 V15 L14.3 13.3 Z" fill="#fff" />
    </svg>
    """
  end

  attr :state, :map, default: nil

  defp install_banner(assigns) do
    ~H"""
    <p :if={@state} class={["flex items-center gap-2 text-sm", install_banner_class(@state.kind)]}>
      <span :if={@state.running?} class="loading loading-spinner loading-xs" />
      <span>{@state.message}</span>
    </p>
    """
  end

  defp sandbox_pane(assigns) do
    ~H"""
    <div>
      <.pane_header
        title="Sandbox policy"
        subtitle="Set the local execution posture and the environment names commands may receive."
      />

      <form phx-submit="save_sandbox" class="mt-6 space-y-5">
        <div class="grid gap-4 lg:grid-cols-2">
          <.select_field
            label="Mode"
            name="sandbox_form[mode]"
            options={~w(strict standard open)}
            value={@sandbox_form.mode}
          />
          <.select_field
            label="Command profile"
            name="sandbox_form[profile]"
            options={~w(bare assistant extended)}
            value={@sandbox_form.profile}
          />
        </div>

        <label class="form-control w-full">
          <span class="label pb-1 text-sm font-medium">Allowed env names</span>
          <textarea
            name="sandbox_form[env_allow]"
            class="textarea textarea-bordered min-h-28 w-full bg-base-100 font-mono"
            placeholder="OPENAI_API_KEY, TELEGRAM_BOT_TOKEN"
          >{@sandbox_form.env_allow}</textarea>
          <span class="label pt-1 text-xs text-base-content/60">
            Comma or newline separated. Values are never exposed here.
          </span>
        </label>

        <.form_actions active_tab={@active_tab} tabs={@tabs} save_label="Save sandbox" />
      </form>
    </div>
    """
  end

  defp memory_pane(assigns) do
    ~H"""
    <div>
      <.pane_header
        title="Memory tuning"
        subtitle="Tune compaction and background review limits for durable memory."
      />
      <form phx-submit="save_memory" class="mt-6 space-y-5">
        <div class="grid gap-4 lg:grid-cols-2">
          <.number_field
            label="Compaction threshold"
            name="memory_form[compaction_threshold]"
            value={@memory_form.compaction_threshold}
            min="0.1"
            max="1.0"
            step="0.01"
          />
          <.number_field
            label="Review interval (hours)"
            name="memory_form[review_interval_hours]"
            value={@memory_form.review_interval_hours}
            min="0"
            step="1"
          />
        </div>
        <.form_actions active_tab={@active_tab} tabs={@tabs} save_label="Save memory" />
      </form>
    </div>
    """
  end

  defp personalization_pane(assigns) do
    ~H"""
    <div>
      <.pane_header
        title="Personalization"
        subtitle="Seed the profile that guides how the agent addresses you and frames replies."
      />
      <form phx-submit="save_personalization" class="mt-6 space-y-5">
        <.text_input
          label="Assistant name (what it calls itself; blank keeps the current name)"
          name="personalization_form[bot_name]"
          value={@personalization_form.bot_name}
        />
        <div class="grid gap-4 lg:grid-cols-3">
          <.text_input
            label="Your name"
            name="personalization_form[user_name]"
            value={@personalization_form.user_name}
          />
          <.text_input
            label="Timezone"
            name="personalization_form[timezone]"
            value={@personalization_form.timezone}
          />
          <.text_input
            label="Communication style"
            name="personalization_form[communication_style]"
            value={@personalization_form.communication_style}
          />
        </div>
        <div
          class="form-control"
          data-skill-curation={to_string(@personalization_form.skill_curation_enabled)}
        >
          <label class="label cursor-pointer justify-start gap-3">
            <input type="hidden" name="personalization_form[skill_curation_enabled]" value="false" />
            <input
              type="checkbox"
              name="personalization_form[skill_curation_enabled]"
              value="true"
              checked={@personalization_form.skill_curation_enabled}
              class="toggle toggle-sm toggle-primary"
            />
            <span class="label-text text-sm font-medium">
              Suggest new skills from tasks you repeat
            </span>
          </label>
          <p class="max-w-prose pt-1 text-xs leading-relaxed text-base-content/60">
            Repeated tasks become skill proposals every couple of weeks; each needs your
            approval. {@personalization_form.skill_curation_destination} Applies after restart.
          </p>
        </div>
        <.form_actions active_tab={@active_tab} tabs={@tabs} save_label="Save personalization" />
      </form>
    </div>
    """
  end

  defp coding_pane(assigns) do
    ~H"""
    <div>
      <.pane_header
        title="Coding harnesses"
        subtitle="Hand off repository work (reviewing PRs, fixing bugs, building features) to the Codex or Claude Code CLI on this machine."
      />
      <form id="coding-form" phx-submit="save_coding" class="mt-6 space-y-5">
        <.harness_card harness_setup={@harness_setup} />
      </form>

      <TerminalRequests.card :if={@terminal_requests} terminal_requests={@terminal_requests} />

      <.form_actions
        active_tab={@active_tab}
        tabs={@tabs}
        save_label="Save coding harnesses"
        form="coding-form"
      />
    </div>
    """
  end

  attr :harness_setup, :map, required: true

  # Coding-harness card (design §7.4). When at least one CLI is detected: the
  # first-use consent toggle (blue when on) plus a "Coding CLI" dropdown that
  # doubles as the vendor/auth status display — every vendor is listed with its
  # network-free auth state, uninstalled ones disabled, and the selection routes
  # which run tool is advertised when more than one is installed. When no CLI is
  # detected the toggle is disabled with an install prompt. Inputs post inside
  # the Coding Agents tab form.
  defp harness_card(assigns) do
    assigns =
      assign(assigns, :any_detected?, Enum.any?(assigns.harness_setup.vendors, & &1.available?))

    ~H"""
    <section class="space-y-5" data-harness-card>
      <div :if={@any_detected?} class="space-y-5">
        <div class="form-control" data-harness-consent={to_string(@harness_setup.approved)}>
          <label class="label cursor-pointer justify-start gap-3">
            <input type="hidden" name="coding_form[harness_approved]" value="false" />
            <input
              type="checkbox"
              name="coding_form[harness_approved]"
              value="true"
              checked={@harness_setup.approved}
              class="toggle toggle-sm toggle-primary"
            />
            <span class="label-text text-sm font-medium">
              Allow coding harnesses to run on this machine
            </span>
          </label>
          <span class="label pt-0 text-xs text-base-content/60">
            {harness_consent_status(@harness_setup.approved)}
          </span>
        </div>

        <label class="form-control w-full max-w-sm">
          <span class="label pb-1 text-sm font-medium">Coding CLI</span>
          <select
            name="coding_form[harness_default_vendor]"
            class="select select-bordered w-full bg-base-100"
          >
            <option value="" selected={@harness_setup.default_vendor in [nil, ""]}>
              No preference
            </option>
            <option
              :for={vendor <- @harness_setup.vendors}
              value={vendor.vendor}
              selected={@harness_setup.default_vendor == vendor.vendor}
              disabled={not vendor.available?}
            >
              {harness_vendor_label(vendor.vendor)} · {harness_vendor_status(vendor)}
            </option>
          </select>
          <span class="label pt-1 text-xs text-base-content/60">
            Which CLI to prefer when a request doesn't name one.
          </span>
        </label>
      </div>

      <div :if={not @any_detected?} class="form-control opacity-60" data-harness-none>
        <label class="label justify-start gap-3">
          <input
            type="checkbox"
            disabled
            checked={@harness_setup.approved}
            class="toggle toggle-sm"
          />
          <span class="label-text text-sm font-medium">
            Allow coding harnesses to run on this machine
          </span>
        </label>
        <span class="label pt-0 text-xs text-base-content/60">
          No coding CLI detected. Install the Codex or Claude Code CLI, then restart Fermix to
          enable coding harnesses.
        </span>
      </div>

      <div class="space-y-1 border-t border-base-300 pt-3">
        <p class="text-xs text-base-content/50" data-harness-cloud-note>
          Cloud runs (Codex cloud) are off in this release; only local repository runs are available.
        </p>
        <p class="text-xs text-base-content/50">
          Each CLI keeps its own login; Fermix reads it, never changes it.
        </p>
      </div>
    </section>
    """
  end

  defp harness_consent_status(true), do: "On. Coding runs use your Codex / Claude Code logins."

  defp harness_consent_status(_false),
    do: "Off. Fermix starts no coding run from your chats or jobs."

  defp harness_vendor_label("codex"), do: "Codex"
  defp harness_vendor_label("claude"), do: "Claude Code"
  defp harness_vendor_label(vendor), do: vendor

  defp harness_vendor_status(%{available?: false}), do: "not installed"

  # The sign-in in doctor's words (`Harness.SignIn.word/1`, M98): a file that is
  # there reads "sign-in found", never "signed in", since the vendor is not asked.
  defp harness_vendor_status(%{version: version, sign_in: sign_in}) do
    "#{version || "installed"} · #{HarnessSignIn.word(sign_in)}"
  end

  defp doctor_pane(assigns) do
    ~H"""
    <div>
      <.pane_header
        title="Readiness doctor"
        subtitle="Review remaining setup gaps and run live provider and channel probes when you are ready."
      />
      <div class="mt-6 space-y-4">
        <.validation_list report={@report} />
        <.skill_summary_panel skill_summary={@skill_summary} />
        <.tool_summary_panel tool_summary={@tool_summary} />
        <.doctor_result result={@doctor_result} />
      </div>
      <div class="mt-6 flex flex-wrap items-center justify-between gap-3 border-t border-base-300 pt-5">
        <button type="button" class="btn btn-ghost btn-sm" phx-click="previous_step">
          <.icon name="hero-arrow-left" class="size-4" /> Back
        </button>
        <div class="flex flex-wrap items-center gap-2">
          <button
            type="button"
            class="btn btn-ghost btn-sm"
            phx-click="run_doctor"
            disabled={@doctor_probe_running?}
          >
            <span
              :if={@doctor_probe_running?}
              class="loading loading-spinner loading-xs"
              aria-hidden="true"
            />
            <.icon :if={!@doctor_probe_running?} name="hero-play" class="size-4" />
            {if @doctor_probe_running?, do: "Running...", else: "Run probe"}
          </button>
          <button
            :if={@report.restart_required? || @restart_pending?}
            type="button"
            class="btn btn-primary btn-sm"
            phx-click="apply_restart"
          >
            <.icon name="hero-arrow-path" class="size-4" /> Apply &amp; restart
          </button>
        </div>
      </div>
    </div>
    """
  end

  attr :title, :string, required: true
  attr :subtitle, :string, required: true

  defp pane_header(assigns) do
    ~H"""
    <div class="max-w-3xl">
      <h2 class="text-2xl font-semibold tracking-normal">{raw(@title)}</h2>
      <p class="mt-2 text-sm leading-6 text-base-content/70">{@subtitle}</p>
    </div>
    """
  end

  attr :active_tab, :string, required: true
  attr :tabs, :list, required: true
  attr :save_label, :string, required: true
  # The form its buttons submit, when they sit outside it: a tab with more
  # than one section keeps its footer below them all (Voice, Phone calls, Cues).
  attr :form, :string, default: nil

  @doc "A step's footer: Back, then its Save and Save & next."
  def form_actions(assigns) do
    ~H"""
    <div class="mt-8 flex flex-wrap items-center justify-between gap-3 border-t border-base-300 pt-5">
      <button
        :if={!first_step?(@active_tab, @tabs)}
        type="button"
        class="btn btn-ghost btn-sm"
        phx-click="previous_step"
      >
        <.icon name="hero-arrow-left" class="size-4" /> Back
      </button>
      <span :if={first_step?(@active_tab, @tabs)} />

      <div class="flex flex-wrap items-center gap-2">
        <button
          :if={!last_step?(@active_tab, @tabs)}
          type="submit"
          form={@form}
          name="__nav"
          value="stay"
          class="btn btn-ghost btn-sm"
        >
          {@save_label}
        </button>
        <button
          :if={!last_step?(@active_tab, @tabs)}
          type="submit"
          form={@form}
          name="__nav"
          value="next"
          class="btn btn-primary btn-sm"
        >
          Save &amp; next <.icon name="hero-arrow-right" class="size-4" />
        </button>
        <button
          :if={last_step?(@active_tab, @tabs)}
          type="submit"
          form={@form}
          name="__nav"
          value="stay"
          class="btn btn-primary btn-sm"
        >
          <.icon name="hero-check" class="size-4" /> {@save_label}
        </button>
      </div>
    </div>
    """
  end

  attr :active_tab, :string, required: true
  attr :tabs, :list, required: true

  defp step_actions(assigns) do
    ~H"""
    <div class="mt-6 flex flex-wrap items-center justify-between gap-3 border-t border-base-300 pt-5">
      <button
        :if={!first_step?(@active_tab, @tabs)}
        type="button"
        class="btn btn-outline"
        phx-click="previous_step"
      >
        <.icon name="hero-arrow-left" class="size-4" /> Back
      </button>
      <span :if={first_step?(@active_tab, @tabs)} />
      <button
        :if={!last_step?(@active_tab, @tabs)}
        type="button"
        class="btn btn-primary"
        phx-click="next_step"
      >
        Next step <.icon name="hero-arrow-right" class="size-4" />
      </button>
    </div>
    """
  end

  attr :plugin_summary, :map, required: true
  attr :plugin_auth_url, :map, default: nil
  attr :embed?, :boolean, default: false

  defp google_plugin_group(assigns) do
    assigns =
      assigns
      |> assign(:oauth, Map.fetch!(assigns.plugin_summary.oauth_clients, "google"))
      |> assign(:plugins, google_plugins(assigns.plugin_summary.plugins))

    ~H"""
    <section
      data-plugin-group="google"
      class="mt-5 rounded-box border border-base-300 bg-base-100/80 p-3 shadow-sm"
    >
      <div class="flex flex-wrap items-center justify-between gap-2">
        <div>
          <div class="flex items-center gap-1.5">
            <h3 class="text-sm font-semibold">Google</h3>
            <.oauth_help provider="google" />
          </div>
          <p class="text-xs text-base-content/55">Calendar, Gmail, and Drive</p>
        </div>
        <span class="badge badge-ghost badge-sm">OAuth desktop client</span>
      </div>

      <.oauth_client_row oauth={@oauth} />

      <.auth_fallback_link plugin_auth_url={@plugin_auth_url} plugins={@plugins} />

      <div class="mt-3 flex flex-col gap-2">
        <.plugin_card
          :for={plugin <- @plugins}
          plugin={plugin}
          label={strip_google_prefix(plugin.display_name)}
          auth_preopen?={oauth_client_configured?(@oauth) && plugin.auth_type == :oauth2}
          embed?={@embed?}
        />
      </div>
    </section>
    """
  end

  # A non-Google oauth2 provider group. A single-plugin provider (GitHub, Notion,
  # X) renders as one bare card — like an ungrouped plugin — with the OAuth
  # client Connect/Edit folded into that card, so there is no redundant client
  # row. Only a multi-plugin provider (or one with a client but no card yet) gets
  # the shared client row in a titled section, the way Google does.
  attr :oauth, :map, required: true
  attr :plugins, :list, required: true
  attr :catalog, :list, default: []
  attr :installing_plugins, :list, default: []
  attr :plugin_auth_url, :map, default: nil
  attr :embed?, :boolean, default: false

  defp provider_plugin_group(assigns) do
    assigns = assign(assigns, :card_count, length(assigns.plugins) + length(assigns.catalog))

    ~H"""
    <div
      :if={@card_count == 1}
      data-plugin-group={@oauth.provider}
      class="mt-5 flex flex-col gap-2"
    >
      <.plugin_card
        :for={plugin <- @plugins}
        plugin={plugin}
        oauth={@oauth}
        auth_preopen?={oauth_client_configured?(@oauth) && plugin.auth_type == :oauth2}
        embed?={@embed?}
      />
      <.catalog_card
        :for={entry <- @catalog}
        entry={entry}
        oauth={@oauth}
        installing?={entry.name in @installing_plugins}
      />
      <.auth_fallback_link plugin_auth_url={@plugin_auth_url} plugins={@plugins} />
    </div>

    <section
      :if={@card_count != 1}
      data-plugin-group={@oauth.provider}
      class="mt-5 rounded-box border border-base-300 bg-base-100/80 p-3 shadow-sm"
    >
      <div class="flex flex-wrap items-center justify-between gap-2">
        <div class="flex items-center gap-1.5">
          <h3 class="text-sm font-semibold">{@oauth.display_name}</h3>
          <.oauth_help provider={@oauth.provider} />
        </div>
        <span class="badge badge-ghost badge-sm">OAuth client</span>
      </div>

      <.oauth_client_row oauth={@oauth} />

      <p :if={@plugins == [] and @catalog == []} class="mt-2 text-xs text-base-content/55">
        Used when connecting {@oauth.display_name} from the catalog.
      </p>

      <.auth_fallback_link plugin_auth_url={@plugin_auth_url} plugins={@plugins} />

      <div :if={@plugins != [] or @catalog != []} class="mt-3 flex flex-col gap-2">
        <.plugin_card
          :for={plugin <- @plugins}
          plugin={plugin}
          auth_preopen?={oauth_client_configured?(@oauth) && plugin.auth_type == :oauth2}
          embed?={@embed?}
        />
        <.catalog_card
          :for={entry <- @catalog}
          entry={entry}
          installing?={entry.name in @installing_plugins}
        />
      </div>
    </section>
    """
  end

  # Info "i" next to a provider heading: hover shows where to create the OAuth
  # client; clicking opens that provider's credentials page in a new tab.
  attr :provider, :string, required: true

  defp oauth_help(assigns) do
    {desc, url} = oauth_help_content(assigns.provider)
    assigns = assign(assigns, desc: desc, url: url)

    ~H"""
    <a
      href={@url}
      target="_blank"
      rel="noopener noreferrer"
      class="tooltip tooltip-bottom z-10 text-base-content/45 hover:text-base-content"
      data-tip={@desc}
      aria-label={"How to get #{@provider} OAuth credentials"}
    >
      <.icon name="hero-information-circle" class="size-4" />
    </a>
    """
  end

  defp oauth_help_content("google") do
    {"Google Cloud Console → APIs & Services → Credentials → Create credentials → OAuth client ID → Desktop app. Paste the Client ID and secret.",
     "https://console.cloud.google.com/apis/credentials"}
  end

  defp oauth_help_content("github") do
    {"GitHub → Settings → Developer settings → OAuth Apps → New. Set the callback to http://127.0.0.1/auth/callback, then paste the Client ID and secret.",
     "https://github.com/settings/developers"}
  end

  defp oauth_help_content("notion") do
    {"Notion → my integrations → New integration → Public. Set the redirect URI to http://localhost:1458/auth/callback (Notion forces https for 127.0.0.1, so use localhost), then paste the OAuth Client ID and secret.",
     "https://www.notion.so/my-integrations"}
  end

  defp oauth_help_content("x") do
    {"X Developer Portal → your app → User authentication settings: type \"Web App, Automated App or Bot\", callback URI http://127.0.0.1:1459/auth/callback exactly. Paste the OAuth 2.0 Client ID and secret. Note: X API usage is paid (pay-per-use credits).",
     "https://developer.x.com/en/portal/dashboard"}
  end

  defp oauth_help_content("slack") do
    {"Slack api.slack.com/apps → Create New App (from scratch) → OAuth & Permissions: add redirect URL http://127.0.0.1:1460/auth/callback and the bot scopes, then paste the Client ID and secret from Basic Information.",
     "https://api.slack.com/apps"}
  end

  defp oauth_help_content("tesla") do
    {"Tesla developer site → create an application: set the allowed origin to a domain you control and the allowed redirect URI to https://fermix.ai/api/integrations/tesla/callback exactly, since Tesla accepts public https redirects only. Paste the Client ID and secret; the secret is stored in your keychain. Region is the one your Tesla account belongs to, chosen here before you connect, because Tesla refuses a mismatch.",
     "https://developer.tesla.com/"}
  end

  defp oauth_help_content(provider) do
    {"Create an OAuth client with #{provider}, then paste its Client ID and secret.", nil}
  end

  # Compact one-line replacement for the always-visible client form: it states
  # whether the provider's OAuth client is set up and opens the modal to enter
  # (Connect) or change (Edit) the credentials. The actual sign-in stays on the
  # plugin cards below, so the popup-blocker click chain is untouched.
  attr :oauth, :map, required: true

  defp oauth_client_row(assigns) do
    assigns = assign(assigns, :configured?, oauth_client_configured?(assigns.oauth))

    ~H"""
    <div class="mt-3 flex items-center justify-between gap-3 rounded-field border border-base-300 bg-base-200/40 px-3 py-2">
      <div class="min-w-0">
        <p class="text-xs font-medium">OAuth client</p>
        <p class="truncate text-xs text-base-content/55">
          {if @configured?,
            do: "Configured · credentials stored",
            else: "Not set up · required to connect"}
        </p>
      </div>
      <button
        type="button"
        class={["btn btn-xs", (@configured? && "btn-ghost") || "btn-primary"]}
        phx-click="open_oauth_modal"
        phx-value-provider={@oauth.provider}
      >
        <.icon name={if @configured?, do: "hero-pencil-square", else: "hero-key"} class="size-3.5" />
        {if @configured?, do: "Edit", else: "Connect"}
      </button>
    </div>
    """
  end

  # The M27 §7.5 step between "credential stored" and "ready": choose the access
  # profile, then exactly one resource to scope every call to. Server-owned
  # open/close via the :resource_picker assign — the same shape and overlay as
  # the OAuth-client modal above, so there is one modal pattern in this pane.
  #
  # Nothing here names a plugin. The profiles, their display names, and which of
  # them widens the credential come from the manifest, so a second plugin
  # declaring a `resource_scope` renders this step unchanged.
  attr :picker, :map, default: nil

  defp resource_picker_modal(%{picker: nil} = assigns), do: ~H""

  defp resource_picker_modal(assigns) do
    ~H"""
    <div
      id="resource-picker"
      class="fixed inset-0 z-50 grid place-items-center bg-base-300/70 p-4 backdrop-blur-sm"
      phx-window-keydown="close_resource_picker"
      phx-key="Escape"
    >
      <div
        class="w-full max-w-md rounded-box border border-base-300 bg-base-100 p-5 shadow-lg"
        role="dialog"
        aria-modal="true"
        aria-label={"Choose a workspace for #{@picker.display_name}"}
        phx-click-away="close_resource_picker"
        phx-mounted={JS.focus_first()}
      >
        <div class="flex items-center justify-between gap-3">
          <h3 class="text-base font-semibold">Choose a {@picker.display_name} workspace</h3>
          <button
            type="button"
            class="btn btn-ghost btn-xs btn-circle"
            phx-click="close_resource_picker"
            aria-label="Close"
          >
            <.icon name="hero-x-mark" class="size-4" />
          </button>
        </div>
        <p class="mt-1 text-xs text-base-content/55">
          {@picker.display_name} is scoped to the one workspace you pick here. Its tools can never
          reach another one, and the assistant cannot list them.
        </p>

        <.access_profile_choice picker={@picker} />
        <.resource_list picker={@picker} />
      </div>
    </div>
    """
  end

  attr :picker, :map, default: nil

  # The computer-history app-allowlist picker (§22.7): a searchable checklist of the
  # host's installed apps, opened on Enable / Edit apps. Reuses the resource-picker
  # overlay shape; the search filter and per-app toggles are server-driven so the
  # checked set survives filtering.
  defp computer_history_apps_modal(%{picker: nil} = assigns), do: ~H""

  defp computer_history_apps_modal(assigns) do
    assigns = assign(assigns, :visible, ch_filtered_apps(assigns.picker))

    ~H"""
    <div
      id="computer-history-apps-picker"
      class="fixed inset-0 z-50 grid place-items-center bg-base-300/70 p-4 backdrop-blur-sm"
      phx-window-keydown="close_computer_history_picker"
      phx-key="Escape"
    >
      <div
        class="flex max-h-[80vh] w-full max-w-md flex-col rounded-box border border-base-300 bg-base-100 p-5 shadow-lg"
        role="dialog"
        aria-modal="true"
        aria-label="Choose the apps Computer History records"
        phx-click-away="close_computer_history_picker"
        phx-mounted={JS.focus_first()}
      >
        <div class="flex items-center justify-between gap-3">
          <h3 class="text-base font-semibold">Apps to record</h3>
          <button
            type="button"
            class="btn btn-ghost btn-xs btn-circle"
            phx-click="close_computer_history_picker"
            aria-label="Close"
          >
            <.icon name="hero-x-mark" class="size-4" />
          </button>
        </div>
        <p class="mt-1 text-xs text-base-content/55">
          Computer History records only the apps you check here, nothing else. Pick them by name;
          Fermix stores each app's identifier for you.
        </p>

        <form
          phx-change="computer_history_apps_filter"
          phx-submit="computer_history_apps_filter"
          class="mt-3"
        >
          <label class="input input-bordered input-sm flex items-center gap-2 bg-base-100">
            <.icon name="hero-magnifying-glass" class="size-4 text-base-content/40" />
            <input
              type="text"
              name="q"
              value={@picker.query}
              placeholder="Search apps…"
              class="grow"
              autocomplete="off"
              phx-debounce="120"
            />
          </label>
        </form>

        <p :if={@picker.apps == []} class="mt-3 text-xs text-base-content/55">
          No applications were found on this Mac.
        </p>
        <p :if={@picker.apps != [] and @visible == []} class="mt-3 text-xs text-base-content/55">
          No app matches your search.
        </p>

        <ul
          :if={@visible != []}
          class="mt-3 flex-1 divide-y divide-base-200 overflow-y-auto rounded-field border border-base-300"
        >
          <li :for={app <- @visible}>
            <button
              type="button"
              phx-click="toggle_computer_history_app"
              phx-value-bundle={app.bundle_id}
              aria-pressed={to_string(MapSet.member?(@picker.selected, app.bundle_id))}
              class={[
                "flex w-full items-center gap-3 px-3 py-2 text-left",
                MapSet.member?(@picker.selected, app.bundle_id) && "bg-primary/5",
                !MapSet.member?(@picker.selected, app.bundle_id) && "hover:bg-base-200/60"
              ]}
            >
              <.icon
                name={
                  if MapSet.member?(@picker.selected, app.bundle_id),
                    do: "hero-check-circle-solid",
                    else: "hero-plus-circle"
                }
                class={[
                  "size-5 shrink-0",
                  MapSet.member?(@picker.selected, app.bundle_id) && "text-primary",
                  !MapSet.member?(@picker.selected, app.bundle_id) && "text-base-content/30"
                ]}
              />
              <span class="min-w-0 flex-1">
                <span class="block truncate text-sm font-medium">{app.name}</span>
                <span class="block truncate font-mono text-xs text-base-content/45">
                  {app.bundle_id}
                </span>
              </span>
            </button>
          </li>
        </ul>

        <div class="mt-4 flex items-center justify-between gap-3">
          <span class="text-xs text-base-content/55">
            {MapSet.size(@picker.selected)} selected
          </span>
          <div class="flex items-center gap-2">
            <button
              type="button"
              class="btn btn-ghost btn-sm"
              phx-click="close_computer_history_picker"
            >
              Cancel
            </button>
            <button
              type="button"
              class="btn btn-primary btn-sm"
              phx-click="save_computer_history_apps"
              disabled={MapSet.size(@picker.selected) == 0}
            >
              {@picker.save_label}
            </button>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp ch_filtered_apps(%{apps: apps, query: query}) do
    q = query |> to_string() |> String.trim() |> String.downcase()

    if q == "" do
      apps
    else
      Enum.filter(apps, fn app ->
        String.contains?(String.downcase(app.name), q) or
          String.contains?(String.downcase(app.bundle_id), q)
      end)
    end
  end

  attr :picker, :map, required: true

  defp access_profile_choice(assigns) do
    assigns = assign(assigns, :selected, selected_profile(assigns.picker))

    ~H"""
    <div class="mt-4">
      <p class="text-xs font-medium">Access profile</p>
      <div class="mt-1.5 flex flex-col gap-1.5">
        <button
          :for={profile <- @picker.profiles}
          type="button"
          class={[
            "flex w-full items-center justify-between gap-3 rounded-field border px-3 py-2 text-left",
            profile.name == @picker.profile && "border-primary bg-primary/5",
            profile.name != @picker.profile && "border-base-300 hover:bg-base-200/60"
          ]}
          phx-click="pick_access_profile"
          phx-value-profile={profile.name}
          aria-pressed={to_string(profile.name == @picker.profile)}
        >
          <span class="min-w-0">
            <span class="block truncate text-sm font-medium">{profile.display_name}</span>
            <span :if={profile.default?} class="text-xs text-base-content/55">
              Recommended · read-only.
            </span>
            <span :if={profile.write?} class="text-xs text-base-content/55">
              Needs a read/write token and exposes write tools.
            </span>
          </span>
          <.icon
            :if={profile.name == @picker.profile}
            name="hero-check-circle"
            class="size-4 shrink-0 text-primary"
          />
        </button>
      </div>
      <p :if={@selected && @selected.write?} class="mt-1.5 text-xs text-warning">
        {@selected.display_name} lets the assistant write to this workspace. Your token must allow
        it; Fermix exposes less than the token authorizes upstream.
      </p>
    </div>
    """
  end

  attr :picker, :map, required: true

  defp resource_list(assigns) do
    ~H"""
    <div class="mt-4">
      <p class="text-xs font-medium">Workspace</p>

      <p :if={@picker.step == :pending} class="mt-1.5 text-xs text-base-content/55">
        <span class="loading loading-spinner loading-xs align-middle"></span>
        Asking {@picker.display_name} which workspaces this token can reach…
      </p>

      <p :if={@picker.step == :error} class="mt-1.5 text-xs text-error">
        Could not list workspaces: {@picker.error}
      </p>

      <p :if={@picker.step == :selecting} class="mt-1.5 text-xs text-base-content/55">
        <span class="loading loading-spinner loading-xs align-middle"></span>
        Connecting to {@picker.display_name} and checking the signed tool contract…
      </p>

      <p :if={@picker.step == :choose && @picker.error} class="mt-1.5 text-xs text-error">
        Could not select that workspace: {@picker.error}
      </p>

      <p
        :if={@picker.step == :choose && @picker.resources == []}
        class="mt-1.5 text-xs text-base-content/55"
      >
        This token can reach no workspaces. Create one in {@picker.display_name}, then reopen this.
      </p>

      <div :if={@picker.resources != []} class="mt-1.5 flex flex-col gap-1.5">
        <div
          :for={resource <- @picker.resources}
          class="flex items-center justify-between gap-3 rounded-field border border-base-300 px-3 py-2"
        >
          <span class="min-w-0 truncate text-sm">{resource_label(resource)}</span>
          <button
            type="button"
            class="btn btn-primary btn-xs shrink-0"
            phx-click="select_workspace"
            phx-value-id={resource.id}
            phx-value-label={resource.label}
            disabled={@picker.step == :selecting}
          >
            Select
          </button>
        </div>
      </div>

      <div class="mt-4 flex justify-end">
        <button type="button" class="btn btn-ghost btn-sm" phx-click="close_resource_picker">
          Cancel
        </button>
      </div>
    </div>
    """
  end

  defp selected_profile(picker),
    do: Enum.find(picker.profiles, &(&1.name == picker.profile))

  # The label is display-only and may legitimately be empty (§7.5); the opaque
  # ID is never shown in its place.
  defp resource_label(%{label: ""}), do: "Unnamed workspace"
  defp resource_label(%{label: label}), do: label

  # One shared modal (rendered once per pane, parameterized by the open
  # provider) holding the relocated client form. Server-owned open/close via the
  # :oauth_modal assign — same overlay pattern as the "Restarting…" scrim, so no
  # JS hook and no popup-chain involvement. Step :creds collects credentials;
  # save advances to :signin, a confirmation pointing at the cards below.
  attr :oauth_modal, :map, default: nil
  attr :plugin_summary, :map, required: true

  defp oauth_client_modal(%{oauth_modal: nil} = assigns), do: ~H""

  defp oauth_client_modal(assigns) do
    assigns =
      assign(
        assigns,
        :oauth,
        Map.fetch!(assigns.plugin_summary.oauth_clients, assigns.oauth_modal.provider)
      )

    ~H"""
    <div
      class="fixed inset-0 z-50 grid place-items-center bg-base-300/70 p-4 backdrop-blur-sm"
      phx-window-keydown="close_oauth_modal"
      phx-key="Escape"
    >
      <div
        class="w-full max-w-md rounded-box border border-base-300 bg-base-100 p-5 shadow-lg"
        role="dialog"
        aria-modal="true"
        aria-label={"#{@oauth.display_name} OAuth client"}
        phx-click-away="close_oauth_modal"
        phx-mounted={JS.focus_first()}
      >
        <div class="flex items-center justify-between gap-3">
          <div class="flex items-center gap-1.5">
            <h3 class="text-base font-semibold">Connect {@oauth.display_name}</h3>
            <.oauth_help provider={@oauth.provider} />
          </div>
          <button
            type="button"
            class="btn btn-ghost btn-xs btn-circle"
            phx-click="close_oauth_modal"
            aria-label="Close"
          >
            <.icon name="hero-x-mark" class="size-4" />
          </button>
        </div>

        <div :if={@oauth_modal.step == :creds}>
          <p class="mt-1 text-sm text-base-content/65">
            Paste the desktop OAuth client you created for {@oauth.display_name}. The secret is
            stored in your OS keychain, never shown here.
          </p>
          <.oauth_client_form oauth={@oauth} />
        </div>

        <div :if={@oauth_modal.step == :signin}>
          <div class="mt-3 flex items-start gap-2 rounded-field border border-success/30 bg-success/10 px-3 py-2 text-sm">
            <.icon name="hero-check-circle" class="size-5 shrink-0 text-success" />
            <span>
              {@oauth.display_name} OAuth client saved. Connect each {@oauth.display_name} integration
              from the list below; re-open this anytime with <span class="font-medium">Edit</span>.
            </span>
          </div>
          <div class="mt-4 flex justify-end gap-2">
            <button
              type="button"
              class="btn btn-ghost btn-sm"
              phx-click="open_oauth_modal"
              phx-value-provider={@oauth.provider}
            >
              <.icon name="hero-pencil-square" class="size-4" /> Edit
            </button>
            <button type="button" class="btn btn-primary btn-sm" phx-click="close_oauth_modal">
              <.icon name="hero-check" class="size-4" /> Done
            </button>
          </div>
        </div>
      </div>
    </div>
    """
  end

  # The relocated client form (now stacked for the modal): client id/secret +
  # redirect port, submitting to "save_oauth_client" with the provider hidden
  # field. The id and event name are unchanged so existing flows/tests hold.
  attr :oauth, :map, required: true

  defp oauth_client_form(assigns) do
    ~H"""
    <form id={"oauth-client-form-#{@oauth.provider}"} phx-submit="save_oauth_client" class="mt-4">
      <input type="hidden" name="provider" value={@oauth.provider} />
      <div class="space-y-3">
        <.text_input
          label="Client ID (required)"
          name="oauth_client_form[client_id]"
          value={@oauth.client_id}
        />
        <.secret_input
          label="Client secret (required)"
          name="oauth_client_form[client_secret]"
          set={@oauth.client_secret_set}
        />
        <label :if={@oauth.regions != []} class="form-control w-full">
          <span class="label pb-1 text-sm font-medium">Region</span>
          <select
            name="oauth_client_form[region]"
            class="select select-bordered w-full bg-base-100"
          >
            <option value="" selected={@oauth.region in [nil, ""]}>
              Choose the account's region
            </option>
            <option
              :for={region <- @oauth.regions}
              value={region.id}
              selected={@oauth.region == region.id}
            >
              {region.label}
            </option>
          </select>
        </label>
        <.number_field
          label="Redirect port"
          name="oauth_client_form[redirect_port]"
          value={@oauth.redirect_port}
        />
      </div>
      <button type="submit" class="btn btn-primary btn-sm mt-4 w-full">
        <.icon name="hero-key" class="size-4" /> Save client
      </button>
    </form>
    """
  end

  attr :plugin_auth_url, :map, default: nil
  attr :plugins, :list, required: true

  defp auth_fallback_link(assigns) do
    assigns =
      assign(
        assigns,
        :show?,
        assigns.plugin_auth_url != nil &&
          Enum.any?(assigns.plugins, &(&1.name == assigns.plugin_auth_url.name))
      )

    ~H"""
    <div
      :if={@show?}
      class="mt-3 flex flex-wrap items-center justify-between gap-2 rounded-field border border-base-300 bg-base-200/50 px-3 py-2 text-xs text-base-content/65"
    >
      <span>If the {@plugin_auth_url.display_name} tab did not open, use the fallback link.</span>
      <a
        class="link link-primary font-medium"
        href={@plugin_auth_url.url}
        target="_blank"
        rel="noreferrer"
      >
        Open sign-in
      </a>
    </div>
    """
  end

  attr :plugin, :map, required: true
  attr :label, :string, default: nil
  attr :auth_preopen?, :boolean, default: false
  # When set, this card is the sole card of an OAuth provider group: it folds the
  # client Connect/Edit in. Until the client is configured, configuring it is the
  # only action (the plugin can't sign in without it).
  attr :oauth, :map, default: nil
  attr :embed?, :boolean, default: false

  defp plugin_card(assigns) do
    assigns =
      assigns
      |> assign(
        :oauth_unset?,
        assigns.oauth != nil and not oauth_client_configured?(assigns.oauth)
      )
      |> then(&assign(&1, :signin_action?, plugin_signin_action?(&1)))

    ~H"""
    <section
      data-plugin-name={@plugin.name}
      class="flex w-full items-center gap-3 rounded-box border border-base-300 bg-base-100/80 p-3 shadow-sm"
    >
      <div class="grid size-9 shrink-0 place-items-center overflow-hidden rounded-field border border-base-300 bg-base-100">
        <img
          :if={@plugin.logo}
          src={@plugin.logo}
          alt=""
          class="size-7 object-contain"
          loading="lazy"
        />
        <span :if={!@plugin.logo} class="text-sm font-semibold">
          {String.first(@plugin.display_name)}
        </span>
      </div>

      <div class="min-w-0 flex-1">
        <div class="flex items-center gap-2">
          <h3 class="truncate text-sm font-semibold">{@label || @plugin.display_name}</h3>
          <.status_pill
            :if={@plugin.status != :not_configured}
            status={if @plugin.live, do: @plugin.live.status, else: @plugin.status}
          />
        </div>
        <p :if={@plugin.account} class="truncate text-xs text-base-content/55">{@plugin.account}</p>
        <p
          :if={@plugin.live && @plugin.live.status not in [:ready, :connecting]}
          class="text-xs text-error"
        >
          {@plugin.live.sentence}
        </p>
        <p :if={@plugin.client_rejection} class="text-xs text-error">{@plugin.client_rejection}</p>
        <p :if={@plugin.yanked_version} class="text-xs text-error">
          Version {@plugin.yanked_version} was yanked; run `fermix plugins upgrade {@plugin.name}`.
        </p>
        <form
          :if={@plugin.config_entries != []}
          id={"plugin-config-form-#{@plugin.name}"}
          phx-submit="save_plugin_config"
          class="mt-2 flex flex-wrap items-end gap-2"
        >
          <input type="hidden" name="name" value={@plugin.name} />
          <.text_input
            :for={entry <- @plugin.config_entries}
            label={entry.prompt}
            name={"plugin_config_form[#{entry.key}]"}
            value={entry.value}
          />
          <button type="submit" class="btn btn-outline btn-sm">Save</button>
        </form>
        <form
          :if={@plugin.auth_type == :api_key && @plugin.enabled? && @plugin.status == :needs_secret}
          id={"plugin-secret-form-#{@plugin.name}"}
          phx-submit="set_plugin_secret"
          class="mt-2 flex items-end gap-2"
        >
          <input type="hidden" name="name" value={@plugin.name} />
          <label class="form-control min-w-0 flex-1">
            <span class="label flex items-center justify-between gap-2 pb-1 text-xs font-medium">
              <span>{@plugin.secret_prompt || "API key"}</span>
            </span>
            <input
              type="password"
              name="plugin_secret_form[value]"
              autocomplete="off"
              placeholder="Paste the key"
              class="input input-bordered input-sm w-full bg-base-100"
            />
          </label>
          <button type="submit" class="btn btn-outline btn-sm shrink-0">Connect</button>
        </form>
      </div>

      <div class="flex shrink-0 flex-wrap items-center justify-end gap-1.5">
        <.plugin_config_switch
          :for={switch <- @plugin.config_switches}
          name={@plugin.name}
          switch={switch}
        />
        <button
          :if={@oauth_unset?}
          type="button"
          class="btn btn-primary btn-xs"
          phx-click="open_oauth_modal"
          phx-value-provider={@oauth.provider}
        >
          <.icon name="hero-key" class="size-3.5" /> Connect
        </button>
        <button
          :if={!@oauth_unset? && !@plugin.enabled?}
          type="button"
          class="btn btn-primary btn-xs"
          phx-click="plugin_enable"
          phx-value-name={@plugin.name}
          data-plugin-auth-trigger={if @auth_preopen?, do: "true", else: nil}
        >
          <.icon name="hero-plus" class="size-3.5" /> {plugin_primary_action(@plugin)}
        </button>
        <%!-- A refused sign-in client is fixed in the client form first, so the
        card points there; Reauthorize below stays for the sign-in that follows. --%>
        <button
          :if={!@oauth_unset? && @plugin.client_rejection}
          type="button"
          class="btn btn-primary btn-xs"
          phx-click="open_oauth_modal"
          phx-value-provider={@plugin.provider}
        >
          <.icon name="hero-key" class="size-3.5" /> Update client
        </button>
        <button
          :if={
            !@oauth_unset? && @plugin.enabled? && @plugin.auth_type == :oauth2 &&
              @plugin.status != :ready
          }
          type="button"
          class="btn btn-outline btn-xs"
          phx-click="plugin_connect"
          phx-value-name={@plugin.name}
          data-plugin-auth-trigger={if @auth_preopen?, do: "true", else: nil}
        >
          {plugin_action_label(@plugin.status)}
        </button>
        <button
          :if={workspace_step?(@plugin) && !@oauth_unset?}
          type="button"
          class={workspace_button_class(@plugin.status)}
          phx-click="open_resource_picker"
          phx-value-name={@plugin.name}
        >
          <.icon name="hero-rectangle-stack" class="size-3.5" /> {workspace_action_label(
            @plugin.status
          )}
        </button>
        <button
          :if={!@oauth_unset? && @plugin.enabled? && @plugin.status == :ready && @plugin.checkable?}
          type="button"
          class="btn btn-ghost btn-xs"
          phx-click="plugin_check"
          phx-value-name={@plugin.name}
        >
          <.icon name="hero-check-circle" class="size-3.5" /> Check
        </button>
        <button
          :if={
            !@oauth_unset? && @plugin.enabled? &&
              (@plugin.account || (@plugin.auth_type == :api_key && @plugin.status == :ready))
          }
          type="button"
          class="btn btn-ghost btn-xs"
          phx-click="plugin_disconnect"
          phx-value-name={@plugin.name}
        >
          Disconnect
        </button>
        <button
          :if={!@oauth_unset? && @plugin.enabled?}
          type="button"
          class="btn btn-ghost btn-xs"
          phx-click="plugin_disable"
          phx-value-name={@plugin.name}
        >
          Disable
        </button>
        <button
          :if={@oauth != nil && !@oauth_unset?}
          type="button"
          class="btn btn-ghost btn-xs"
          phx-click="open_oauth_modal"
          phx-value-provider={@oauth.provider}
          title="Edit OAuth client"
        >
          <.icon name="hero-pencil-square" class="size-3.5" /> Edit
        </button>
        <.browser_signin_caption :if={@signin_action?} embed?={@embed?} class="basis-full text-right" />
      </div>
    </section>
    """
  end

  # The card actions that hand sign-in to a browser: the oauth2 Sign in /
  # Reconnect button, or Enable when the configured OAuth client lets it
  # pre-open the flow. API-key connects and modal-only actions stay silent.
  defp plugin_signin_action?(%{oauth_unset?: true}), do: false

  defp plugin_signin_action?(%{plugin: plugin, auth_preopen?: auth_preopen?}) do
    plugin.auth_type == :oauth2 and
      ((plugin.enabled? and plugin.status != :ready) or
         (not plugin.enabled? and auth_preopen?))
  end

  # A not-yet-installed catalog entry (§6): index branding, Available/Installing/
  # Incompatible pill, and an Enable/Connect action that triggers install-first.
  attr :entry, :map, required: true
  attr :installing?, :boolean, default: false
  # As in plugin_card: when this is the sole card of an OAuth provider group,
  # the client Connect/Edit folds in and gates install until it is configured.
  attr :oauth, :map, default: nil

  defp catalog_card(assigns) do
    assigns =
      assigns
      |> assign(:blocked_reason, catalog_blocked_reason(assigns.entry))
      |> assign(:consent_line, runtime_consent_line(assigns.entry))
      |> assign(:remote?, assigns.entry.runtime_kind == "remote_mcp")
      |> assign(
        :oauth_unset?,
        assigns.oauth != nil and not oauth_client_configured?(assigns.oauth)
      )

    ~H"""
    <section
      data-catalog-name={@entry.name}
      class={[
        "flex w-full items-center gap-3 rounded-box border border-base-300 bg-base-100/80 p-3 shadow-sm",
        @blocked_reason && "opacity-60"
      ]}
    >
      <div class="grid size-9 shrink-0 place-items-center overflow-hidden rounded-field border border-base-300 bg-base-100">
        <img :if={@entry.logo} src={@entry.logo} alt="" class="size-7 object-contain" loading="lazy" />
        <span :if={!@entry.logo} class="text-sm font-semibold">
          {String.first(@entry.display_name)}
        </span>
      </div>

      <div class="min-w-0 flex-1">
        <div class="flex items-center gap-2">
          <h3 class="truncate text-sm font-semibold">{@entry.display_name}</h3>
          <.status_pill status={catalog_status(@entry, @installing?)} />
          <span :if={@entry.latest} class="text-xs text-base-content/45">v{@entry.latest}</span>
        </div>
        <p :if={@entry.description} class="truncate text-xs text-base-content/55">
          {@entry.description}
        </p>
        <p :if={@consent_line} class="text-xs text-base-content/55">{@consent_line}</p>
        <.remote_runtime_disclosure :if={@remote?} display_name={@entry.display_name} />
        <p :if={@blocked_reason} class="text-xs text-warning">{@blocked_reason}</p>
      </div>

      <div class="flex shrink-0 items-center gap-1.5">
        <span :if={@installing?} class="loading loading-spinner loading-xs text-primary" />
        <button
          :if={@oauth_unset? && !@blocked_reason && !@installing?}
          type="button"
          class="btn btn-primary btn-xs"
          phx-click="open_oauth_modal"
          phx-value-provider={@oauth.provider}
        >
          <.icon name="hero-key" class="size-3.5" /> Connect
        </button>
        <button
          :if={!@oauth_unset? && !@blocked_reason && !@installing? && !@entry.enabled?}
          type="button"
          class="btn btn-primary btn-xs"
          phx-click="plugin_enable"
          phx-value-name={@entry.name}
        >
          <.icon name="hero-arrow-down-tray" class="size-3.5" />
          {if @entry.auth_type == :oauth2, do: "Connect", else: "Enable"}
        </button>
        <button
          :if={@entry.enabled? && !@installing?}
          type="button"
          class="btn btn-ghost btn-xs"
          phx-click="plugin_disable"
          phx-value-name={@entry.name}
        >
          Disable
        </button>
        <button
          :if={@oauth != nil && !@oauth_unset? && !@installing?}
          type="button"
          class="btn btn-ghost btn-xs"
          phx-click="open_oauth_modal"
          phx-value-provider={@oauth.provider}
          title="Edit OAuth client"
        >
          <.icon name="hero-pencil-square" class="size-3.5" /> Edit
        </button>
      </div>
    </section>
    """
  end

  # M27 §10.3: everything a hosted-runtime entry must say BEFORE the operator
  # hands it a credential. Rendered from the index's `runtime_kind`, never from
  # a plugin name — any catalog entry that declares a remote runtime gets the
  # same disclosure. Collapsed by default because the card is a dense row; the
  # always-visible consent line above it already names the hosted execution.
  attr :display_name, :string, required: true

  defp remote_runtime_disclosure(assigns) do
    ~H"""
    <details class="mt-1">
      <summary class="cursor-pointer text-xs font-medium text-primary marker:text-base-content/40">
        Before you connect: what leaves this machine
      </summary>
      <ul class="mt-1.5 list-disc space-y-1 rounded-field border border-base-300 bg-base-100 py-2 pl-6 pr-2 text-xs text-base-content/55">
        <li>
          {@display_name} is a hosted service: the queries and content Fermix selects are sent to it.
        </li>
        <li>It may require a paid plan, and some operations spend the vendor's own credits.</li>
        <li>
          A read/write credential authorizes more upstream than Fermix exposes; prefer a read-only
          one if you only need retrieval.
        </li>
        <li>The vendor's AI features may route that content on to third-party model providers.</li>
        <li>
          Results enter your configured model provider and this machine's conversation history; with
          content capture on, they also enter local trace content and the configured Opik exporter.
        </li>
        <li>You are responsible for having the rights to the content you save there.</li>
      </ul>
    </details>
    """
  end

  attr :title, :string, required: true
  attr :status, :atom, required: true
  slot :inner_block, required: true

  defp integration_panel(assigns) do
    ~H"""
    <section class="rounded-box border border-base-300 bg-base-100/80 p-4 shadow-sm">
      <div class="mb-4 flex items-center justify-between gap-3">
        <h3 class="font-semibold">{@title}</h3>
        <.status_pill status={@status} />
      </div>
      <div class="grid items-start gap-3 @xl:grid-cols-2">{render_slot(@inner_block)}</div>
    </section>
    """
  end

  attr :value, :string, required: true
  attr :label, :string, required: true
  attr :description, :string, required: true
  attr :checked, :boolean, required: true

  defp search_backend_option(assigns) do
    ~H"""
    <label class={search_backend_option_class(@checked)}>
      <input
        type="radio"
        name="search_form[backend]"
        value={@value}
        checked={@checked}
        class="radio radio-primary radio-sm mt-0.5"
      />
      <span class="min-w-0">
        <span class="block font-medium">{@label}</span>
        <span class="block text-xs leading-5 text-base-content/60">{@description}</span>
      </span>
    </label>
    """
  end

  defp image_backend_option(assigns) do
    ~H"""
    <label class={search_backend_option_class(@checked)}>
      <input
        type="radio"
        name="image_form[backend]"
        value={@value}
        checked={@checked}
        class="radio radio-primary radio-sm mt-0.5"
      />
      <span class="min-w-0">
        <span class="block font-medium">{@label}</span>
        <span class="block text-xs leading-5 text-base-content/60">{@description}</span>
      </span>
    </label>
    """
  end

  attr :value, :string, required: true
  attr :label, :string, required: true
  attr :description, :string, required: true
  attr :checked, :boolean, required: true
  attr :disabled, :boolean, default: false

  defp transcription_backend_option(assigns) do
    ~H"""
    <label class={transcription_backend_option_class(@checked, @disabled)}>
      <input
        type="radio"
        name="transcription_form[backend]"
        value={@value}
        checked={@checked}
        disabled={@disabled}
        class="radio radio-primary radio-sm mt-0.5"
      />
      <span class="min-w-0">
        <span class="block font-medium">{@label}</span>
        <span class="block text-xs leading-5 text-base-content/60">{@description}</span>
      </span>
    </label>
    """
  end

  # OpenAI/xAI image generation reuses the chat-provider key from the Provider
  # tab, so there is nothing to paste here — this just reports whether that key
  # is already configured.

  attr :field, :map, required: true

  defp channel_field(assigns) do
    ~H"""
    <.secret_input
      :if={@field.kind == :secret}
      label={@field.label}
      name={@field.name}
      set={@field.set}
    />
    <.text_input
      :if={@field.kind == :text}
      label={@field.label}
      name={@field.name}
      value={@field.value}
    />
    <.toggle_input
      :if={@field.kind == :toggle}
      label={@field.label}
      name={@field.name}
      checked={@field.checked}
      hint={@field.hint}
    />
    <label :if={@field.kind == :choice} class="form-control w-full">
      <span class="label-text text-sm font-medium">{@field.label}</span>
      <select name={@field.name} class="select select-bordered w-full bg-base-100">
        <option
          :for={{value, text} <- @field.options}
          value={value}
          selected={value == @field.value}
        >
          {text}
        </option>
      </select>
    </label>
    <button
      :if={@field.kind == :action}
      type="button"
      phx-click={@field.event}
      phx-value-service={@field.value}
      class="btn btn-sm btn-outline mr-2"
    >
      {@field.label}
    </button>
    """
  end

  attr :label, :string, required: true
  attr :name, :string, required: true
  attr :checked, :boolean, required: true
  attr :hint, :string, required: true

  defp toggle_input(assigns) do
    ~H"""
    <div class="form-control">
      <label class="label cursor-pointer justify-start gap-3">
        <input type="hidden" name={@name} value="false" />
        <input
          type="checkbox"
          name={@name}
          value="true"
          checked={@checked}
          class="toggle toggle-sm toggle-primary"
        />
        <span class="label-text text-sm font-medium">{@label}</span>
      </label>
      <span class="label pt-0 text-xs text-base-content/60">{@hint}</span>
    </div>
    """
  end

  # A `kind: :boolean` manifest config entry on a plugin card: an instant switch
  # beside the card's other actions, labelled with the manifest prompt. The click
  # carries the word it stores ("true" or "false"), so there is nothing to save.
  attr :name, :string, required: true
  attr :switch, :map, required: true

  defp plugin_config_switch(assigns) do
    ~H"""
    <label class="flex cursor-pointer items-center gap-1.5">
      <input
        type="checkbox"
        checked={@switch.checked}
        class="toggle toggle-xs toggle-primary"
        phx-click="set_plugin_switch"
        phx-value-name={@name}
        phx-value-key={@switch.key}
        phx-value-value={@switch.next}
      />
      <span class="text-xs font-medium">{@switch.prompt}</span>
    </label>
    """
  end

  attr :class, :string, default: nil
  slot :inner_block, required: true

  defp info_panel(assigns) do
    ~H"""
    <div class={[
      "rounded-box border border-base-300 bg-base-200/60 p-4 text-sm leading-6 text-base-content/70",
      @class
    ]}>
      {render_slot(@inner_block)}
    </div>
    """
  end

  attr :label, :string, required: true
  attr :name, :string, required: true
  attr :set, :boolean, required: true

  defp secret_input(assigns) do
    ~H"""
    <label class="form-control w-full">
      <span class="label pb-1 text-sm font-medium">{@label}</span>
      <input
        type="password"
        name={@name}
        value=""
        placeholder={secret_placeholder(@set)}
        class="input input-bordered w-full bg-base-100 font-mono"
      />
    </label>
    """
  end

  attr :label, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, required: true

  defp text_input(assigns) do
    ~H"""
    <label class="form-control w-full">
      <span class="label pb-1 text-sm font-medium">{@label}</span>
      <input type="text" name={@name} value={@value} class="input input-bordered w-full bg-base-100" />
    </label>
    """
  end

  attr :label, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, required: true
  attr :min, :string, default: "1"
  attr :max, :string, default: nil
  attr :step, :string, default: nil

  defp number_field(assigns) do
    ~H"""
    <label class="form-control w-full">
      <span class="label pb-1 text-sm font-medium">{@label}</span>
      <input
        type="number"
        name={@name}
        value={@value}
        min={@min}
        max={@max}
        step={@step}
        class="input input-bordered w-full bg-base-100"
      />
    </label>
    """
  end

  attr :label, :string, required: true
  attr :name, :string, required: true
  attr :options, :list, required: true
  # Atom (sandbox mode/profile) or string (model ids) — compared via to_string/1.
  attr :value, :any, required: true

  defp select_field(assigns) do
    ~H"""
    <label class="form-control w-full">
      <span class="label pb-1 text-sm font-medium">{@label}</span>
      <select name={@name} class="select select-bordered w-full bg-base-100">
        <option :for={option <- @options} value={option} selected={option == to_string(@value)}>
          {option}
        </option>
      </select>
    </label>
    """
  end

  attr :status, :atom, required: true

  defp status_pill(assigns) do
    ~H"""
    <span class={["shrink-0 whitespace-nowrap", status_pill_class(@status)]}>
      {status_pill_label(@status)}
    </span>
    """
  end

  attr :flash, :map, required: true

  defp flash_banner(assigns) do
    ~H"""
    <div
      class={[
        "flex items-center gap-2 rounded-box border px-4 py-2 text-sm",
        flash_banner_class(@flash.kind)
      ]}
      role={flash_role(@flash.kind)}
    >
      <.icon name={flash_icon(@flash.kind)} class="size-4 shrink-0" />
      <span>{@flash.message}</span>
      <button
        :if={Map.get(@flash, :restart_required?, false)}
        type="button"
        class="btn btn-primary btn-xs ml-auto"
        phx-click="apply_restart"
      >
        <.icon name="hero-arrow-path" class="size-3.5" /> Apply &amp; restart
      </button>
    </div>
    """
  end

  # Text uses the semantic token (not `*-content`, which is the on-solid color):
  # the banner background is a faint `/10` tint, so the text must read against
  # the base surface in both light and dark, which `text-error`/`text-success`
  # do (the token itself flips per theme).
  defp flash_banner_class(:error), do: "border-error/40 bg-error/10 text-error"
  defp flash_banner_class(:info), do: "border-success/40 bg-success/10 text-success"

  defp flash_icon(:error), do: "hero-x-circle"
  defp flash_icon(:info), do: "hero-check-circle"

  defp flash_role(:error), do: "alert"
  defp flash_role(:info), do: "status"

  attr :tool_summary, :map, required: true

  defp tool_summary_panel(assigns) do
    ~H"""
    <section class="rounded-box border border-base-300 p-4">
      <div class="flex items-center justify-between gap-3">
        <h3 class="font-semibold">Built-in tools</h3>
        <div class="badge badge-ghost badge-sm">
          {if @tool_summary.web_search, do: "web search registered", else: "web search unavailable"}
        </div>
      </div>

      <dl class="mt-4 grid gap-3 sm:grid-cols-3">
        <div class="rounded-field bg-base-200/60 p-3">
          <dt class="text-xs font-medium uppercase text-base-content/50">Registered</dt>
          <dd class="mt-1 text-xl font-semibold">{@tool_summary.count}</dd>
        </div>
        <div class="rounded-field bg-base-200/60 p-3">
          <dt class="text-xs font-medium uppercase text-base-content/50">Hidden</dt>
          <dd class="mt-1 text-xl font-semibold">{@tool_summary.hidden_count}</dd>
        </div>
        <div class="rounded-field bg-base-200/60 p-3">
          <dt class="text-xs font-medium uppercase text-base-content/50">Policy groups</dt>
          <dd class="mt-1 text-xl font-semibold">{map_size(@tool_summary.policy_counts)}</dd>
        </div>
      </dl>

      <p :if={@tool_summary.available} class="mt-3 text-sm text-base-content/70">
        Registered policies: {format_policy_counts(@tool_summary.policy_counts)}.
      </p>
      <p :if={!@tool_summary.available} class="mt-3 text-sm text-base-content/70">
        The capability registry is not running in this process yet. Start the daemon to see live tools.
      </p>
    </section>
    """
  end

  attr :skill_summary, :map, required: true

  defp skill_summary_panel(assigns) do
    ~H"""
    <section class="rounded-box border border-base-300 p-4">
      <div class="flex items-center justify-between gap-3">
        <h3 class="font-semibold">Skill summary</h3>
        <div class="badge badge-ghost badge-sm">read only</div>
      </div>

      <dl class="mt-4 grid gap-3 sm:grid-cols-3">
        <div class="rounded-field bg-base-200/60 p-3">
          <dt class="text-xs font-medium uppercase text-base-content/50">Skills</dt>
          <dd class="mt-1 text-xl font-semibold">{@skill_summary.count}</dd>
        </div>
        <div class="rounded-field bg-base-200/60 p-3">
          <dt class="text-xs font-medium uppercase text-base-content/50">Operator trusted</dt>
          <dd class="mt-1 text-xl font-semibold">{@skill_summary.operator_count}</dd>
        </div>
        <div class="rounded-field bg-base-200/60 p-3">
          <dt class="text-xs font-medium uppercase text-base-content/50">Guest scoped</dt>
          <dd class="mt-1 text-xl font-semibold">{@skill_summary.guest_count}</dd>
        </div>
      </dl>
    </section>
    """
  end

  attr :report, :map, required: true

  defp validation_list(assigns) do
    ~H"""
    <section class="rounded-box border border-base-300 p-4">
      <div class="flex items-center justify-between gap-3">
        <h3 class="font-semibold">Current readiness</h3>
        <div class={status_badge_class(@report.status)}>{format_status(@report.status)}</div>
      </div>

      <ul :if={@report.failures != []} class="mt-4 space-y-3">
        <li :for={failure <- @report.failures} class="rounded-field bg-warning/10 p-3 text-sm">
          <p class="font-medium">{failure.component}</p>
          <p class="mt-1 text-base-content/70">{failure.action}</p>
        </li>
      </ul>

      <p :if={@report.failures == []} class="mt-4 text-sm text-base-content/70">
        Required setup is complete.
      </p>
    </section>
    """
  end

  attr :result, :any, required: true

  defp doctor_result(assigns) do
    assigns =
      assigns
      |> assign(:provider_result, provider_probe_result(assigns.result))
      |> assign(:channel_results, channel_probe_results(assigns.result))
      |> assign(:auth_tokens, auth_tokens_probe_result(assigns.result))
      |> assign(:computer_use, computer_use_probe_result(assigns.result))
      |> assign(:computer_use_rows, computer_use_rows(assigns.result))

    ~H"""
    <section class="rounded-box border border-base-300 p-4">
      <h3 class="font-semibold">Provider probe</h3>
      <p :if={is_nil(@provider_result)} class="mt-2 text-sm text-base-content/70">
        The probe has not run in this session.
      </p>
      <p
        :if={@provider_result == :running}
        class="mt-2 flex items-center gap-2 text-sm text-base-content/70"
      >
        <span class="loading loading-spinner loading-xs" aria-hidden="true" />
        Provider probe is running.
      </p>
      <p :if={match?({:ok, _}, @provider_result)} class="mt-2 text-sm text-success">
        {doctor_success(@provider_result)}
      </p>
      <p :if={match?({:error, _}, @provider_result)} class="mt-2 text-sm text-error">
        {doctor_error(@provider_result)}
      </p>

      <div class="mt-4 border-t border-base-300 pt-4">
        <h3 class="font-semibold">Channel probes</h3>
        <p :if={is_nil(@channel_results)} class="mt-2 text-sm text-base-content/70">
          Channel probes run with the provider probe.
        </p>
        <p :if={@channel_results == []} class="mt-2 text-sm text-base-content/70">
          No enabled channels are configured.
        </p>
        <ul :if={is_list(@channel_results) && @channel_results != []} class="mt-3 space-y-2">
          <li
            :for={probe <- @channel_results}
            class="flex items-start justify-between gap-3 text-sm"
          >
            <div class="min-w-0">
              <p class="font-medium">{probe.name}</p>
              <p class={["mt-0.5", channel_probe_text_class(probe.status)]}>{probe.detail}</p>
            </div>
            <span class={channel_probe_badge_class(probe.status)}>
              {channel_probe_label(probe.status)}
            </span>
          </li>
        </ul>
      </div>

      <div class="mt-4 border-t border-base-300 pt-4">
        <h3 class="font-semibold">Auth tokens</h3>
        <p :if={is_nil(@auth_tokens)} class="mt-2 text-sm text-base-content/70">
          Stored OAuth token freshness is checked with the probe.
        </p>
        <div :if={@auth_tokens} class="mt-2 flex items-start justify-between gap-3 text-sm">
          <p class={["min-w-0", channel_probe_text_class(@auth_tokens.status)]}>
            {@auth_tokens.detail}
          </p>
          <span class={channel_probe_badge_class(@auth_tokens.status)}>
            {channel_probe_label(@auth_tokens.status)}
          </span>
        </div>
      </div>

      <div class="mt-4 border-t border-base-300 pt-4">
        <h3 class="font-semibold">Computer use</h3>
        <p :if={is_nil(@computer_use)} class="mt-2 text-sm text-base-content/70">
          Computer-use OS permissions are checked with the probe.
        </p>
        <div :if={@computer_use} class="mt-2 flex items-start justify-between gap-3 text-sm">
          <p class={["min-w-0", channel_probe_text_class(@computer_use.status)]}>
            {@computer_use.detail}
          </p>
          <span class={channel_probe_badge_class(@computer_use.status)}>
            {channel_probe_label(@computer_use.status)}
          </span>
        </div>
        <ul :if={@computer_use_rows != []} class="mt-3 space-y-2">
          <li :for={row <- @computer_use_rows} class="flex items-start justify-between gap-3 text-sm">
            <div class="min-w-0">
              <p class="font-medium">{row.name}</p>
              <p class={["mt-0.5", channel_probe_text_class(row.status)]}>{row.detail}</p>
            </div>
            <span class={channel_probe_badge_class(row.status)}>
              {channel_probe_label(row.status)}
            </span>
          </li>
        </ul>
        <button
          :if={@computer_use && @computer_use.grant?}
          type="button"
          phx-click="computer_use_grant"
          class="btn btn-sm btn-primary mt-3"
        >
          Grant macOS permissions
        </button>
      </div>
    </section>
    """
  end

  # iMessage exists only on the Mac whose Messages it reads (M54 §10.3), so off a
  # Mac it has no card at all.
  defp channel_sections(channels_form, report) do
    @channels
    |> Enum.reject(fn {key, _title} ->
      key == :imessage and not channels_form.imessage_available?
    end)
    |> Enum.map(fn {key, title} ->
      form = Map.fetch!(channels_form, key)

      %{
        channel: key,
        title: title,
        status: channel_status(report, key, form.enabled),
        fields: channel_fields(key, form)
      }
    end)
  end

  defp channel_card_class(channel, editing) do
    base =
      "flex items-center justify-between gap-2 rounded-field border p-3 text-sm transition-colors"

    if channel == editing do
      base <> " border-primary bg-primary/5"
    else
      base <> " border-base-300 bg-base-100 hover:border-primary/40"
    end
  end

  defp channel_fields(:telegram, form) do
    [
      secret_field("Bot token", "telegram_bot_token", form.bot_token_set),
      text_field("Owner user ID", "telegram_owner_user_id", form.owner_user_id)
    ]
  end

  defp channel_fields(:whatsapp, form) do
    [
      secret_field("Access token", "whatsapp_access_token", form.access_token_set),
      text_field("Phone number ID", "whatsapp_phone_number_id", form.phone_number_id),
      secret_field("Verify token", "whatsapp_verify_token", form.verify_token_set),
      secret_field("App secret", "whatsapp_app_secret", form.app_secret_set),
      text_field("Owner user ID", "whatsapp_owner_user_id", form.owner_user_id)
    ]
  end

  defp channel_fields(:discord, form) do
    [
      secret_field("Bot token", "discord_bot_token", form.bot_token_set),
      text_field("Bot user ID", "discord_bot_user_id", form.bot_user_id),
      text_field("Owner user ID", "discord_owner_user_id", form.owner_user_id)
    ]
  end

  # The webhook needs the signing secret and a public address; Socket Mode
  # needs the app-level token and no address at all (M75).
  defp channel_fields(:slack, form) do
    [
      choice_field("Receive events through", "slack_mode", form.mode, [
        {"webhook", "A webhook at a public address"},
        {"socket", "Socket Mode, with no public address"}
      ]),
      secret_field("Bot token", "slack_bot_token", form.bot_token_set),
      secret_field("Signing secret (webhook)", "slack_signing_secret", form.signing_secret_set),
      secret_field("App-level token (Socket Mode)", "slack_app_token", form.app_token_set),
      text_field("Owner user ID", "slack_owner_user_id", form.owner_user_id)
    ]
  end

  defp channel_fields(:signal, form) do
    [
      text_field("Account", "signal_account", form.account),
      text_field("Owner user ID", "signal_owner_user_id", form.owner_user_id)
    ]
  end

  # The owner and the guests are saved with the form; the two grants and the
  # recipient confirmation act on the helper at once, so they are buttons rather
  # than fields. There is no account choice: the helper derives it when it
  # confirms the recipients. Saving never turns the channel on.
  defp channel_fields(:imessage, form) do
    [
      text_field("Your Apple ID or phone number", "imessage_owner_user_id", form.owner_user_id),
      text_field(
        "Guests (comma-separated)",
        "imessage_allowed_sender_ids",
        form.allowed_sender_ids
      ),
      action_field("Grant Full Disk Access", "imessage_grant", "full_disk_access"),
      action_field("Grant Messages automation", "imessage_grant", "automation"),
      action_field("Confirm who Fermix may message", "imessage_policy_confirm", nil)
    ]
  end

  # The Phone card has no token form: its panel acts at once (`Phone.panel/1`).
  defp channel_fields(:mobile, _form), do: []

  defp channel_fields(:acp, form) do
    [
      toggle_field(
        "Accept ACP clients",
        "acp_enabled",
        form.enabled,
        "Lets clients like Zed or a Buzz harness drive this daemon over a local socket."
      )
    ]
  end

  defp secret_field(label, key, set) do
    %{kind: :secret, label: label, name: "channels_form[#{key}]", set: set}
  end

  defp text_field(label, key, value) do
    %{kind: :text, label: label, name: "channels_form[#{key}]", value: value}
  end

  defp choice_field(label, key, value, options) do
    %{kind: :choice, label: label, name: "channels_form[#{key}]", value: value, options: options}
  end

  defp toggle_field(label, key, checked, hint) do
    %{kind: :toggle, label: label, name: "channels_form[#{key}]", checked: checked, hint: hint}
  end

  defp action_field(label, event, value) do
    %{kind: :action, label: label, event: event, value: value}
  end

  defp current_step_number(tab_id, tabs) do
    case Enum.find_index(tabs, &(&1.id == tab_id)) do
      nil -> 1
      index -> index + 1
    end
  end

  defp setup_progress(tab_id, tabs), do: current_step_number(tab_id, tabs) / length(tabs) * 100
  defp first_step?(tab_id, tabs), do: current_step_number(tab_id, tabs) == 1
  defp last_step?(tab_id, tabs), do: current_step_number(tab_id, tabs) == length(tabs)

  # Panes that persist via a single "Save" button — these get the unsaved-edits
  # hint. Plugins and Doctor act per item/probe, so a pane-level hint doesn't fit.
  defp form_pane?(tab_id),
    do: tab_id in ~w(provider realtime phone_calls channels meetings search sandbox coding memory
                   personalization)

  defp install_banner_class(:error), do: "text-error"
  defp install_banner_class(:info), do: "text-base-content/70"

  # Each half of the on-device backend reports its own absence, so the card can
  # print the one sentence that fixes what is actually missing.
  defp local_state_message(:ok), do: "Installed and ready. Audio stays on this machine."

  defp local_state_message({:error, :sidecar_not_installed}),
    do: "Not installed yet; the speech engine is missing."

  defp local_state_message({:error, :model_not_installed}),
    do: "Speech engine installed; the model is still missing."

  defp local_state_class(:ok), do: "text-sm text-success"
  defp local_state_class({:error, _reason}), do: "text-sm text-warning"

  defp meetings_backend_label("", _local_offer), do: "Global default"
  defp meetings_backend_label("local", :offer), do: "local"
  defp meetings_backend_label("local", _local_offer), do: "local (cannot be chosen)"
  defp meetings_backend_label(name, _local_offer), do: name

  # Shown under the disabled sign-in button when the sidecar is not installed.
  # If the notetaker is already enabled, opening this panel starts (or resumes)
  # the install, so the honest state is "installing", not "enable it first".
  # The bot can be signed in only once both halves are on the machine: the
  # sidecar binary and its matching browser.
  defp meetbot_ready?(form), do: form.sidecar_installed? and form.browser_installed?

  defp meetbot_signin_hint(%{enabled: false}),
    do: "Enable the notetaker above to install it, then sign the bot in here."

  defp meetbot_signin_hint(%{sidecar_installed?: false}),
    do: "Installing the notetaker. Sign-in unlocks once it's ready."

  defp meetbot_signin_hint(_form),
    do: "Setting up the browser. Sign-in unlocks once it's ready."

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

  defp channel_status(_report, _channel, false), do: :not_configured
  defp channel_status(report, channel, true), do: status_by_prefix(report, "channel:#{channel}")

  defp status_by_prefix(report, prefix) do
    if Enum.any?(report.wizard.validation_errors, &String.starts_with?(&1.component, prefix)) do
      :partial
    else
      :ready
    end
  end

  defp sidebar_step_class(tab_id, active_tab) do
    base = "flex w-full items-center gap-3 rounded-field px-2.5 py-2 text-left transition"

    if tab_id == active_tab do
      base <> " bg-primary/10 ring-1 ring-primary/30"
    else
      base <> " hover:bg-base-200"
    end
  end

  # The embed rail row: label-only, native list density, tinted only by state.
  defp embed_nav_class(tab_id, active_tab) do
    base = "flex h-[30px] w-full items-center gap-1.5 rounded-md px-2.5 text-left text-[13px]"

    if tab_id == active_tab do
      base <> " bg-primary/12 font-medium text-primary"
    else
      base <> " text-base-content/70 hover:bg-base-content/6"
    end
  end

  defp step_done?(tab, active_tab, report) do
    tab.id != active_tab and tab_status(tab, report) == :ready
  end

  defp search_backend_option_class(true) do
    "flex min-w-0 cursor-pointer gap-3 rounded-field border border-primary bg-primary/10 p-3 text-sm shadow-sm"
  end

  defp search_backend_option_class(false) do
    "flex min-w-0 cursor-pointer gap-3 rounded-field border border-base-300 bg-base-100 p-3 text-sm hover:border-base-content/30"
  end

  # A backend this machine cannot run stays in the list, dimmed and inert, so
  # the operator sees it and why rather than wondering where it went.
  defp transcription_backend_option_class(checked, false),
    do: search_backend_option_class(checked)

  defp transcription_backend_option_class(true, true) do
    "flex min-w-0 cursor-not-allowed gap-3 rounded-field border border-primary bg-primary/10 p-3 text-sm opacity-60"
  end

  defp transcription_backend_option_class(false, true) do
    "flex min-w-0 cursor-not-allowed gap-3 rounded-field border border-base-300 bg-base-100 p-3 text-sm opacity-60"
  end

  # A choice that cannot be made carries the reason where its description goes.
  defp local_listed?({:hidden, _sentence}), do: false
  defp local_listed?(_local_offer), do: true

  defp local_backend_description(:offer),
    do: "Parakeet on this machine · no key, no audio leaves the host"

  defp local_backend_description({_listing, sentence}), do: sentence

  defp step_marker_class(tab, active_tab, report) do
    base = "grid size-6 shrink-0 place-items-center rounded-full text-xs font-semibold"

    cond do
      tab.id == active_tab -> base <> " bg-primary text-primary-content"
      step_done?(tab, active_tab, report) -> base <> " bg-success/15 text-success"
      tab_status(tab, report) == :partial -> base <> " bg-warning/15 text-warning"
      true -> base <> " bg-base-200 text-base-content/50"
    end
  end

  @doc """
  Badge class for a plugin/integration status atom.

  Public with `status_pill_label/1` and `plugin_action_label/1` because these
  three are the *only* place a status atom becomes UI: the vocabulary is gated
  as one surface (`setup_live_test.exs`, "status vocabulary"), so a status added
  to `FermixCore.Plugins.Status` later either joins them or fails that test.
  """
  @spec status_pill_class(atom()) :: String.t()
  def status_pill_class(:ready), do: "badge badge-success badge-sm"
  def status_pill_class(:partial), do: "badge badge-warning badge-sm"
  def status_pill_class(:needs_auth), do: "badge badge-warning badge-sm"
  def status_pill_class(:needs_client_config), do: "badge badge-warning badge-sm"
  def status_pill_class(:needs_config), do: "badge badge-warning badge-sm"
  def status_pill_class(:needs_secret), do: "badge badge-warning badge-sm"
  def status_pill_class(:reauthorization_required), do: "badge badge-error badge-sm"
  def status_pill_class(:wrong_region), do: "badge badge-warning badge-sm"
  def status_pill_class(:error), do: "badge badge-error badge-sm"
  def status_pill_class(:not_configured), do: "badge badge-ghost badge-sm"
  def status_pill_class(:available), do: "badge badge-ghost badge-sm"
  def status_pill_class(:installing), do: "badge badge-info badge-sm"
  def status_pill_class(:incompatible), do: "badge badge-ghost badge-sm"
  # Install/runtime ladder: both are real `Plugins.Status` returns that were
  # rendering as a grey "Unknown". Warning, not error — each has a fix.
  def status_pill_class(:missing_host_runtime), do: "badge badge-warning badge-sm"
  def status_pill_class(:not_installed), do: "badge badge-warning badge-sm"
  # A move from another system could not install it again here.
  def status_pill_class(:reinstall_failed), do: "badge badge-warning badge-sm"
  def status_pill_class(:preparing_browser), do: "badge badge-warning badge-sm"
  def status_pill_class(:needs_signin), do: "badge badge-warning badge-sm"
  # Remote MCP runtimes (M27 §12 Stage 3). Warning where the operator can act,
  # error where the connection/contract is refused until something upstream or
  # in the artifact changes.
  def status_pill_class(:needs_workspace), do: "badge badge-warning badge-sm"
  def status_pill_class(:insufficient_credential_scope), do: "badge badge-warning badge-sm"
  def status_pill_class(:invalid_remote_config), do: "badge badge-error badge-sm"
  def status_pill_class(:connecting), do: "badge badge-info badge-sm"
  def status_pill_class(:remote_unreachable), do: "badge badge-error badge-sm"
  def status_pill_class(:upstream_contract_mismatch), do: "badge badge-error badge-sm"
  def status_pill_class(:capability_conflict), do: "badge badge-error badge-sm"
  def status_pill_class(:remote_security_blocked), do: "badge badge-error badge-sm"
  def status_pill_class(:remote_protocol_error), do: "badge badge-error badge-sm"
  def status_pill_class(_), do: "badge badge-ghost badge-sm"

  @doc "Sentence-cased pill text for a status atom. See `status_pill_class/1`."
  @spec status_pill_label(atom()) :: String.t()
  def status_pill_label(:ready), do: "Ready"
  def status_pill_label(:partial), do: "Needs setup"
  def status_pill_label(:needs_auth), do: "Needs auth"
  def status_pill_label(:needs_client_config), do: "Needs client config"
  def status_pill_label(:needs_config), do: "Needs config"
  def status_pill_label(:needs_secret), do: "Needs key"
  def status_pill_label(:reauthorization_required), do: "Reauthorize"
  def status_pill_label(:wrong_region), do: "Wrong region"
  def status_pill_label(:error), do: "Error"
  def status_pill_label(:not_configured), do: "Not configured"
  def status_pill_label(:available), do: "Available"
  def status_pill_label(:installing), do: "Installing"
  def status_pill_label(:incompatible), do: "Incompatible"
  def status_pill_label(:missing_host_runtime), do: "Needs runtime"
  def status_pill_label(:not_installed), do: "Not installed"
  def status_pill_label(:reinstall_failed), do: "Not reinstalled"
  def status_pill_label(:preparing_browser), do: "Preparing browser"
  def status_pill_label(:needs_signin), do: "Sign-in needed"
  def status_pill_label(:needs_workspace), do: "Needs workspace"
  def status_pill_label(:insufficient_credential_scope), do: "Insufficient scope"
  def status_pill_label(:invalid_remote_config), do: "Invalid config"
  def status_pill_label(:connecting), do: "Connecting"
  def status_pill_label(:remote_unreachable), do: "Unreachable"
  def status_pill_label(:upstream_contract_mismatch), do: "Contract mismatch"
  def status_pill_label(:capability_conflict), do: "Capability conflict"
  def status_pill_label(:remote_security_blocked), do: "Blocked"
  def status_pill_label(:remote_protocol_error), do: "Protocol error"
  def status_pill_label(_), do: "Unknown"

  defp plugin_primary_action(%{auth_type: :oauth2}), do: "Connect"
  defp plugin_primary_action(_plugin), do: "Enable"

  # The workspace step exists only once the credential is stored: `:needs_workspace`
  # sits *after* `:needs_secret` in the ladder, and `:ready` means one is already
  # chosen and can be changed (an explicit reconnect, §7.5). Every earlier status
  # is a different problem, and offering the picker there would misdirect.
  defp workspace_step?(%{resource_scope?: true, enabled?: true, status: status}),
    do: status in [:needs_workspace, :ready]

  defp workspace_step?(_plugin), do: false

  defp workspace_button_class(:needs_workspace), do: "btn btn-primary btn-xs"
  defp workspace_button_class(_status), do: "btn btn-outline btn-xs"

  defp workspace_action_label(:needs_workspace), do: "Choose workspace"
  defp workspace_action_label(_status), do: "Change workspace"

  @doc """
  Verb for the card's fix-it button. Only statuses the operator can act on get a
  clause; everything else keeps the "Enable" default. See `status_pill_class/1`.
  """
  @spec plugin_action_label(atom()) :: String.t()
  def plugin_action_label(:needs_client_config), do: "Configure"
  def plugin_action_label(:needs_auth), do: "Connect"
  def plugin_action_label(:reauthorization_required), do: "Reauthorize"
  def plugin_action_label(:wrong_region), do: "Sign in again"
  def plugin_action_label(:ready), do: "Check"
  def plugin_action_label(:not_installed), do: "Install"
  def plugin_action_label(:missing_host_runtime), do: "Install runtime"
  def plugin_action_label(:needs_workspace), do: "Choose workspace"
  def plugin_action_label(:insufficient_credential_scope), do: "Replace token"
  def plugin_action_label(:invalid_remote_config), do: "Configure"
  def plugin_action_label(:remote_unreachable), do: "Retry"
  def plugin_action_label(_status), do: "Enable"

  defp catalog_status(_entry, true), do: :installing
  # Computer use stays a catalog entry even when on; reflect its real state instead
  # of a perpetual "Available" (enabled + sidecar/permissions ready, vs enabled but
  # not yet runnable). Every other catalog entry carries `enabled?: false`.
  defp catalog_status(%{enabled?: true, ready?: true}, _installing?), do: :ready
  defp catalog_status(%{enabled?: true, ready?: false}, _installing?), do: :partial
  defp catalog_status(%{compat: {:error, _reason}}, _installing?), do: :incompatible
  defp catalog_status(_entry, _installing?), do: :available

  # Pre-install consent (M27 §12 Stage 2), one sentence per runtime kind. The
  # index's `runtime_kind` decides it; entries published before that field exists
  # carry `nil` and keep the mcp-rail local-process sentence they have always
  # shown. A non-mcp entry with no runtime kind says nothing, as before.
  defp runtime_consent_line(%{runtime_kind: "remote_mcp"}),
    do: "Connects to a hosted MCP service and sends selected requests and content to it."

  defp runtime_consent_line(%{runtime_kind: "local_stdio"}), do: @local_process_consent
  defp runtime_consent_line(%{runtime_kind: nil, mcp?: true}), do: @local_process_consent
  defp runtime_consent_line(_entry), do: nil

  # Pre-fetch blockers (§13): an incompatible/yanked/absent latest greys the
  # card before any artifact download.
  defp catalog_blocked_reason(%{compat: {:error, reason}}), do: compat_message(reason)
  defp catalog_blocked_reason(_entry), do: nil

  defp compat_message({:needs_newer_core, :min_core_version, floor}),
    do: "needs Fermix ≥ #{floor}; update Fermix."

  defp compat_message({:needs_newer_core, :plugin_api, api}),
    do: "needs a newer Fermix (plugin API #{api}); update Fermix."

  defp compat_message({:plugin_too_old, :plugin_api, _api}),
    do: "built for an older Fermix; awaiting a plugin update."

  defp compat_message({:yanked, _name, version}), do: "version #{version} was yanked."
  defp compat_message({:version_not_found, _name, _version}), do: "no installable version yet."
  defp compat_message(other), do: Redaction.format(other)

  defp strip_google_prefix("Google " <> rest), do: rest
  defp strip_google_prefix(name), do: name

  defp google_plugins(plugins), do: Enum.filter(plugins, &(&1.provider == "google"))

  # Every non-Google provider with a client form gets one group; the form set
  # (summary.oauth_clients) is the single source of which providers qualify.
  # The group carries both the installed cards and the not-yet-installed catalog
  # cards for that provider, so the client form and its Connect card stay
  # together instead of being split across the bottom catalog list.
  defp oauth_provider_groups(%{plugins: plugins, catalog: catalog, oauth_clients: oauth_clients}) do
    by_provider = Enum.group_by(plugins, & &1.provider)
    catalog_by_provider = Enum.group_by(catalog, & &1.provider)

    oauth_clients
    |> Map.delete("google")
    |> Enum.sort()
    |> Enum.map(fn {provider, oauth} ->
      %{
        oauth: oauth,
        plugins: Map.get(by_provider, provider, []),
        catalog: Map.get(catalog_by_provider, provider, [])
      }
    end)
  end

  # Installed plugins outside every provider group (no oauth2 client form).
  defp ungrouped_plugins(%{plugins: plugins, oauth_clients: oauth_clients}) do
    Enum.reject(plugins, &Map.has_key?(oauth_clients, &1.provider))
  end

  # Catalog entries outside every provider group — e.g. an MCP plugin like
  # Obsidian (no oauth2 client form). The grouped ones render inside their
  # provider group beside the client form, not here.
  defp ungrouped_catalog(%{catalog: catalog, oauth_clients: oauth_clients}) do
    Enum.reject(catalog, &Map.has_key?(oauth_clients, &1.provider))
  end

  defp oauth_client_configured?(%{client_id: client_id, client_secret_set: true}) do
    present?(client_id)
  end

  defp oauth_client_configured?(_oauth), do: false

  defp status_badge_class(:ready), do: "badge badge-success badge-sm font-medium"
  defp status_badge_class(:setup_required), do: "badge badge-warning badge-sm font-medium"
  defp status_badge_class(_), do: "badge badge-ghost badge-sm font-medium"

  defp format_status(:ready), do: "Ready"
  defp format_status(:setup_required), do: "Setup required"
  defp format_status(status), do: status |> Atom.to_string() |> String.replace("_", " ")

  defp format_context(ctx) when is_integer(ctx) and ctx >= 1000, do: "#{div(ctx, 1000)}k ctx"
  defp format_context(ctx) when is_integer(ctx), do: "#{ctx} ctx"
  defp format_context(_), do: ""

  # Is the pane currently being edited the primary provider? Used to scope the
  # global sub-agent-model selector to a single pane.
  defp editing_primary?(statuses, provider),
    do: Enum.any?(statuses, fn s -> s.provider == provider and s.primary? end)

  defp format_policy_counts(policy_counts) when map_size(policy_counts) == 0, do: "none"

  defp format_policy_counts(policy_counts) do
    policy_counts
    |> Enum.sort_by(fn {policy, _count} -> Atom.to_string(policy) end)
    |> Enum.map_join(", ", fn {policy, count} -> "#{format_policy(policy)} #{count}" end)
  end

  defp format_policy(policy), do: policy |> Atom.to_string() |> String.replace("_", " ")
  defp secret_placeholder(true), do: "stored - leave blank to keep or paste to replace"
  defp secret_placeholder(false), do: "paste secret"

  defp api_key_set?(report, provider) do
    report.wizard.config_snapshot
    |> Map.get(:fermix_core, [])
    |> Keyword.get(:providers, [])
    |> Keyword.get(provider, [])
    |> Keyword.get(:api_key)
    |> present?()
  end

  defp present?(nil), do: false
  defp present?(""), do: false
  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(value) when is_list(value), do: value != []
  defp present?(_), do: true

  defp provider_probe_result(nil), do: nil
  defp provider_probe_result(%{provider: result}), do: result
  defp provider_probe_result(result), do: result

  defp channel_probe_results(nil), do: nil
  defp channel_probe_results(%{channels: channels}) when is_list(channels), do: channels
  defp channel_probe_results(_result), do: nil

  defp auth_tokens_probe_result(%{auth_tokens: result}), do: result
  defp auth_tokens_probe_result(_result), do: nil

  defp computer_use_probe_result(%{computer_use: result}), do: result
  defp computer_use_probe_result(_result), do: nil

  # A Linux probe carries the doctor's Linux rows; every other state draws none.
  defp computer_use_rows(%{computer_use: %{rows: rows}}), do: rows
  defp computer_use_rows(_result), do: []

  defp channel_probe_text_class(:ok), do: "text-success"
  defp channel_probe_text_class(:warn), do: "text-warning"
  defp channel_probe_text_class(:error), do: "text-error"
  defp channel_probe_text_class(:running), do: "text-base-content/70"
  defp channel_probe_text_class(_status), do: "text-base-content/70"

  defp channel_probe_badge_class(:ok), do: "badge badge-success badge-sm"
  defp channel_probe_badge_class(:warn), do: "badge badge-warning badge-sm"
  defp channel_probe_badge_class(:error), do: "badge badge-error badge-sm"
  defp channel_probe_badge_class(:running), do: "badge badge-info badge-sm"
  defp channel_probe_badge_class(_status), do: "badge badge-ghost badge-sm"

  defp channel_probe_label(:ok), do: "OK"
  defp channel_probe_label(:warn), do: "Warn"
  defp channel_probe_label(:error), do: "Error"
  defp channel_probe_label(:running), do: "Running"
  defp channel_probe_label(status), do: status |> Atom.to_string() |> String.replace("_", " ")

  defp doctor_success({:ok, result}) do
    "#{result.provider} #{result.model} responded in #{result.latency_ms} ms."
  end

  defp doctor_error({:error, {:misconfigured, reason}}), do: reason
  defp doctor_error({:error, {:device_role, sentence}}), do: sentence

  defp doctor_error({:error, {:auth_scope_mismatch, surface, hint}}) do
    "#{surface} rejected the credentials. #{hint}"
  end

  defp doctor_error({:error, {:server_error, status, _body}}),
    do: "Provider returned HTTP #{status}."

  defp doctor_error({:error, {:network, reason}}),
    do: "Network error: #{Redaction.format(reason)}"

  defp doctor_error({:error, reason}), do: Redaction.format(reason)
end
