defmodule FermixWebWeb.SetupLiveTest do
  use FermixWebWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Fermix.CLI.Doctor.Checks
  alias Fermix.CLI.Upgrade.Manifest
  alias FermixCore.Auth.AnthropicLogin
  alias FermixCore.Auth.ClientRejection
  alias FermixCore.Auth.Store
  alias FermixCore.Capabilities.MCP.RuntimeStatus
  alias FermixCore.Management.Copy
  alias FermixCore.Management.Protocol, as: ManagementProtocol
  alias FermixCore.Management.Settings, as: ManagementSettings
  alias FermixCore.Meetings.SidecarInstaller, as: MeetbotInstaller
  alias FermixCore.Plugins.CanonicalJson
  alias FermixCore.Plugins.Config, as: PluginConfig
  alias FermixCore.Plugins.Dist.Installer, as: DistInstaller
  alias FermixCore.Plugins.Dist.Store, as: DistStore
  alias FermixCore.Plugins.Registry, as: PluginRegistry
  alias FermixCore.Plugins.Status, as: PluginStatus
  alias FermixCore.Providers.Descriptor
  alias FermixCore.Providers.PrimaryConfig
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.RestartState
  alias FermixCore.Transcription.Local, as: LocalTranscription
  alias FermixCore.Transcription.Local.ModelStore, as: LocalModelStore
  alias FermixCore.Transcription.Local.SidecarInstaller, as: LocalSttInstaller
  alias FermixCore.Transcription.Registry, as: TranscriptionRegistry
  alias FermixTestSupport.DistFetcherStub
  alias FermixTestSupport.DistFixtures
  alias FermixTestSupport.DistVerifierStub
  alias FermixWebWeb.SetupLive.Components
  alias Phoenix.LiveView.Channel, as: LiveViewChannel

  # Hermetic Anthropic backend stub — writes the auth store (tmp FERMIX_HOME) but
  # never touches the real keychain / ~/.claude. Injected via :anthropic_login_impl.
  defmodule AnthropicLoginStub do
    alias FermixCore.Auth.Store
    alias FermixCore.Capabilities.MCP.RuntimeStatus
    alias FermixCore.Plugins.CanonicalJson

    @entry %{
      auth_mode: "setup_token",
      provider: "anthropic",
      tokens: %{access_token: "ant-at", refresh_token: nil},
      expires_at: nil,
      last_refresh: nil,
      status: "ready"
    }

    def store_setup_token(_token, _opts \\ []) do
      :ok = Store.write("anthropic_oauth", @entry)
      {:ok, @entry}
    end

    def import_claude_code(_opts \\ []) do
      :ok = Store.write("anthropic_oauth", @entry)
      {:ok, @entry}
    end

    def claude_code_present?(_opts \\ []), do: true
  end

  # The Claude Code import as the page meets it. Every call is reported to the
  # test registered under this module's name; an import reports the process it
  # runs in and answers only when that test sends `{:import_answer, answer}`
  # (`:crash` raises), the way a read waiting on the keychain's prompt does. It
  # has no reader beyond these, so a page that read the login to decide whether
  # to offer it fails here.
  defmodule ObservedAnthropicLogin do
    def import_claude_code(_opts \\ []) do
      report({:import_claude_code, self()})

      receive do
        {:import_answer, :crash} -> raise "the import stopped"
        {:import_answer, answer} -> answer
      end
    end

    def claude_code_present?(_opts \\ []) do
      report(:claude_code_present?)
      true
    end

    defp report(call), do: send(Process.whereis(__MODULE__), {:anthropic_login, call})
  end

  # A sentence's arrival on a loaded runner. What a click starts runs off the
  # LiveView in a task (an install's fetch, checksum, extract and enable; a
  # sign-in's job) and renders only after that file and process work. The old
  # half-second default overran on a loaded macOS runner for "Plugin enabled."
  # and on the release pull request's stress step for "checksum mismatch"
  # (2026-10-21). The poll still returns as soon as the sentence renders.
  @arrival_ms 10_000

  # The transport module double `Remote.Session` exposes: canned responses in
  # order. No socket, no TLS chain, no DNS answer.
  defmodule FakeRemoteTransport do
    def open(endpoint, opts),
      do: {:ok, %{agent: Keyword.fetch!(opts, :agent), endpoint: endpoint}}

    def request(conn, _method, _headers, _body, _timeout_ms) do
      conn.agent
      |> Agent.get_and_update(fn state ->
        case state do
          [next | rest] -> {next, rest}
          [] -> {{:error, :no_canned_response}, []}
        end
      end)
      |> case do
        {:ok, response} -> {:ok, conn, response}
        {:error, reason} -> {:error, conn, reason}
      end
    end

    def close(_conn), do: :ok
  end

  # A computer that has the program the helper fixture needs. It runs nothing.
  defmodule HelperHost do
    def find_executable("helperdemo"), do: "/invented/bin/helperdemo"
    def find_executable(_other), do: nil
  end

  # Stands in for the source-qualified MCP supervisor: the reconnect is only
  # proven when the replacement generation reaches :ready.
  defmodule ReadySupervisor do
    alias FermixCore.Capabilities.MCP.RuntimeStatus

    def stop_server(_source_id), do: :ok

    def restart_server(source_id) do
      owner = spawn(fn -> Process.sleep(:infinity) end)
      {:ok, generation} = RuntimeStatus.register_owner(RuntimeStatus, source_id, owner)
      :ok = RuntimeStatus.put(RuntimeStatus, source_id, generation, :ready, nil)
      {:ok, owner}
    end
  end

  # The replacement client comes up but lands on a terminal status instead of
  # `:ready` — the shape of a real contract mismatch or a rejected credential.
  defmodule MismatchSupervisor do
    alias FermixCore.Capabilities.MCP.RuntimeStatus

    def stop_server(_source_id), do: :ok

    def restart_server(source_id) do
      owner = spawn(fn -> Process.sleep(:infinity) end)
      {:ok, generation} = RuntimeStatus.register_owner(RuntimeStatus, source_id, owner)

      :ok =
        RuntimeStatus.put(
          RuntimeStatus,
          source_id,
          generation,
          :upstream_contract_mismatch,
          :descriptor_changed,
          "acme_read_card"
        )

      {:ok, owner}
    end
  end

  # OpenAI Codex's live model list for the signed-in account, in the server's
  # order (M57 §6.2).
  defmodule CodexListing do
    def live?(:openai_codex), do: true
    def live?(_provider), do: false

    def live_models(:openai_codex, _opts) do
      {:ok,
       [
         %{id: "gpt-plan-alpha", label: "Plan Alpha", context_window: nil},
         %{id: "gpt-plan-beta", label: "Plan Beta", context_window: nil}
       ]}
    end
  end

  defmodule CodexListingDown do
    def live?(:openai_codex), do: true
    def live?(_provider), do: false

    def live_models(:openai_codex, _opts),
      do: {:error, "unexpected response from https://api.openai.test/v1/models"}
  end

  # Vercel AI Gateway's listing as the key asked with decides it (M105 §11.9):
  # the public list with none, else one model named for the key's byte size.
  defmodule VercelKeyedListing do
    def live?(:vercel), do: true
    def live?(_provider), do: false

    def live_models(:vercel, opts) do
      case Keyword.get(opts, :api_key) do
        nil ->
          {:ok, [%{id: "public/every-model", label: "Every Model", context_window: 200_000}]}

        key ->
          {:ok, [%{id: "team/key-#{byte_size(key)}", label: "Team", context_window: 200_000}]}
      end
    end
  end

  setup {FermixTestSupport.AppSettings, :restore_on_exit}

  setup %{conn: conn} do
    providers = Application.fetch_env(:fermix_core, :providers)
    personalization = Application.get_env(:fermix_core, :personalization, [])
    agent = Application.get_env(:fermix_core, :agent, [])
    secret_writer = Application.get_env(:fermix_core, :secret_writer)
    tools = Application.get_env(:fermix_core, :tools, [])
    transcription = Application.get_env(:fermix_core, :transcription, [])
    realtime = Application.get_env(:fermix_core, :realtime)
    meetings = Application.get_env(:fermix_core, :meetings, [])
    plugins = Application.get_env(:fermix_core, :plugins, [])
    computer_history = Application.get_env(:fermix_core, :computer_history)
    plugins_dist_opts = Application.get_env(:fermix_core, :plugins_dist_opts)
    oauth = Application.get_env(:fermix_core, :oauth, %{})
    plugin_auth_runner = Application.get_env(:fermix_web, :plugin_auth_runner)
    plugin_auth_url_timeout_ms = Application.get_env(:fermix_web, :plugin_auth_url_timeout_ms)
    xai_login_runner = Application.get_env(:fermix_web, :xai_login_runner)
    chatgpt_login_runner = Application.get_env(:fermix_web, :chatgpt_login_runner)
    chatgpt_logout_runner = Application.get_env(:fermix_web, :chatgpt_logout_runner)
    model_listing_impl = Application.get_env(:fermix_web, :model_listing_impl)
    anthropic_login_impl = Application.get_env(:fermix_web, :anthropic_login_impl)
    doctor_probe_opts = Application.get_env(:fermix_web, :doctor_probe_opts)
    computer_use_grant_impl = Application.get_env(:fermix_web, :computer_use_grant_impl)
    cu_permissions_impl = Application.get_env(:fermix_web, :computer_use_permissions_impl)
    local_installer = Application.get_env(:fermix_web, :local_installer)
    local_transcription_opts = Application.get_env(:fermix_web, :local_transcription_opts)
    meetbot_installer = Application.get_env(:fermix_web, :meetbot_installer)
    meetbot_signin_runner = Application.get_env(:fermix_web, :meetbot_signin_runner)
    harness_detector = Application.get_env(:fermix_web, :harness_detector)
    harness = Application.get_env(:fermix_core, :harness, [])
    open_loops = Application.fetch_env(:fermix_core, :open_loops)
    routing = Application.get_env(:fermix_core, :routing)
    mobile = Application.fetch_env(:fermix_channels, :mobile)
    imessage = Application.fetch_env(:fermix_channels, :imessage)
    imessage_macos? = Application.get_env(:fermix_web, :imessage_macos?)
    imessage_grant_impl = Application.get_env(:fermix_web, :imessage_grant_impl)
    imessage_confirm_impl = Application.get_env(:fermix_web, :imessage_confirm_impl)
    fermix_home = System.get_env("FERMIX_HOME")

    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-live")
    System.put_env("FERMIX_HOME", tmp_home)
    FermixTestSupport.SecretWriterStub.reset()

    # No provider: readiness starts at :setup_required, the state these
    # screens are looked at on. The suite's seeder stub keeps prompt-file
    # seeding out of these tests, which run no memory repo.
    Application.put_env(:fermix_core, :providers, [])
    Application.put_env(:fermix_core, :agent, name: "fermix", provider: :openai)
    Application.delete_env(:fermix_channels, :telegram)

    Application.put_env(:fermix_channels, :mobile,
      enabled: false,
      mode: :listener,
      port: 4031,
      bind: "0.0.0.0",
      advertise_mdns: true,
      streaming: "draft",
      max_media_bytes: 20_971_520,
      push: [enabled: false, environment: "production"]
    )

    Application.put_env(:fermix_core, :secret_writer, FermixTestSupport.SecretWriterStub)
    Application.put_env(:fermix_core, :tools, [])
    # Deterministic transcription baseline so the card's default backend/model
    # are stable regardless of any leaked env.
    Application.put_env(:fermix_core, :transcription,
      backend: "openai",
      model: "gpt-4o-mini-transcribe",
      max_file_mb: 20
    )

    # Clean voice baseline. The engine decides which controls the Realtime pane
    # draws at all, so a case that saved one engine would otherwise change what
    # the next case renders, and the pane's own cases establish what they assert.
    Application.put_env(:fermix_core, :realtime, [])

    # Meetings ships off; the card's own tests establish the posture they assert.
    Application.put_env(:fermix_core, :meetings, enabled: false)

    # Clean harness baseline (the card reads `approved`/`default_vendor` from the
    # app-env snapshot): a persisted "approved = true" applies to app env, so reset
    # it here regardless of any leaked env, mirroring the transcription baseline.
    Application.put_env(:fermix_core, :harness, [])
    # No routing overrides: the sub-agent select and the computer-history card
    # both read `:routing`, and a leaked provider pin from another app's suite
    # (one umbrella VM) makes the pane save a mis-paired override and raise.
    Application.put_env(:fermix_core, :routing, [])
    Application.put_env(:fermix_core, :plugins, [])
    Application.put_env(:fermix_core, :plugins_dist_opts, [])
    Application.put_env(:fermix_core, :oauth, %{})
    Application.delete_env(:fermix_web, :plugin_auth_runner)
    Application.delete_env(:fermix_web, :plugin_auth_url_timeout_ms)
    Application.delete_env(:fermix_web, :xai_login_runner)
    Application.delete_env(:fermix_web, :chatgpt_login_runner)
    Application.delete_env(:fermix_web, :chatgpt_logout_runner)
    # Every case gets the hermetic Claude Code stub, so none can read the real
    # login; config/test.exs's default raises for a module that chose none.
    Application.put_env(:fermix_web, :anthropic_login_impl, AnthropicLoginStub)
    Application.delete_env(:fermix_web, :doctor_probe_opts)
    Application.delete_env(:fermix_web, :computer_use_grant_impl)
    Application.delete_env(:fermix_web, :computer_use_permissions_impl)
    # iMessage ships off, and a card case names the platform it means; every
    # other case runs as a machine with no iMessage card at all.
    Application.put_env(:fermix_channels, :imessage, enabled: false)
    Application.put_env(:fermix_web, :imessage_macos?, false)
    Application.delete_env(:fermix_web, :imessage_grant_impl)
    Application.delete_env(:fermix_web, :imessage_confirm_impl)
    Application.delete_env(:fermix_web, :local_installer)
    # A machine this build pins an on-device speech sidecar for, whichever one
    # the suite runs on; the cases about a machine with none say so themselves.
    Application.put_env(:fermix_web, :local_transcription_opts,
      releases: FermixTestSupport.SttPins.for_this_host()
    )

    Application.delete_env(:fermix_web, :meetbot_installer)
    Application.delete_env(:fermix_web, :meetbot_signin_runner)
    # Hermetic harness detection: never spawn the real codex/claude `--version`
    # subprocesses at mount. Tests that exercise the card override this seam.
    Application.put_env(:fermix_web, :harness_detector, fn -> harness_detections(false, false) end)

    on_exit(fn ->
      restore_env(:fermix_core, :providers, providers)
      Application.put_env(:fermix_core, :personalization, personalization)
      Application.put_env(:fermix_core, :agent, agent)
      restore_env(:fermix_core, :secret_writer, secret_writer)
      Application.put_env(:fermix_core, :tools, tools)
      Application.put_env(:fermix_core, :transcription, transcription)
      restore_env(:fermix_core, :realtime, realtime)
      Application.put_env(:fermix_core, :meetings, meetings)
      Application.put_env(:fermix_core, :plugins, plugins)
      restore_env(:fermix_core, :computer_history, computer_history)
      restore_env(:fermix_core, :plugins_dist_opts, plugins_dist_opts)
      Application.put_env(:fermix_core, :oauth, oauth)
      restore_env(:fermix_web, :plugin_auth_runner, plugin_auth_runner)
      restore_env(:fermix_web, :plugin_auth_url_timeout_ms, plugin_auth_url_timeout_ms)
      restore_env(:fermix_web, :xai_login_runner, xai_login_runner)
      restore_env(:fermix_web, :chatgpt_login_runner, chatgpt_login_runner)
      restore_env(:fermix_web, :chatgpt_logout_runner, chatgpt_logout_runner)
      restore_env(:fermix_web, :model_listing_impl, model_listing_impl)
      restore_env(:fermix_web, :anthropic_login_impl, anthropic_login_impl)
      restore_env(:fermix_web, :doctor_probe_opts, doctor_probe_opts)
      restore_env(:fermix_web, :computer_use_grant_impl, computer_use_grant_impl)
      restore_env(:fermix_web, :computer_use_permissions_impl, cu_permissions_impl)
      restore_env(:fermix_web, :local_installer, local_installer)
      restore_env(:fermix_web, :local_transcription_opts, local_transcription_opts)
      restore_env(:fermix_web, :meetbot_installer, meetbot_installer)
      restore_env(:fermix_web, :meetbot_signin_runner, meetbot_signin_runner)
      restore_env(:fermix_web, :harness_detector, harness_detector)
      Application.put_env(:fermix_core, :harness, harness)
      restore_env(:fermix_core, :open_loops, open_loops)
      restore_env(:fermix_core, :routing, routing)
      restore_env(:fermix_channels, :mobile, mobile)
      restore_env(:fermix_channels, :imessage, imessage)
      restore_env(:fermix_web, :imessage_macos?, imessage_macos?)
      restore_env(:fermix_web, :imessage_grant_impl, imessage_grant_impl)
      restore_env(:fermix_web, :imessage_confirm_impl, imessage_confirm_impl)

      case fermix_home do
        nil -> System.delete_env("FERMIX_HOME")
        value -> System.put_env("FERMIX_HOME", value)
      end

      FermixTestSupport.SafeRm.rm_rf!(tmp_home)
    end)

    %{conn: authorize_setup(conn), tmp_home: tmp_home}
  end

  # M75 D5: on a device-role engine the token file is a retired copy of the
  # primary's, so every action on this page that reaches a provider, its session
  # or its token is refused with the device sentence, where that action's result
  # is shown, and writes nothing. The page no longer draws the primary's tabs
  # there (M75 B14), so these cases send the events themselves: the gate still
  # refuses an event no control on the page sent.
  describe "on a device-role engine" do
    @device_sentence "This engine runs in the device role; the primary is aws i-0f3b1c."

    # Any provider listing reached past the gate fails the case.
    defmodule UnreachableListing do
      def live?(_provider), do: true
      def live_models(_provider, _opts), do: raise("a device lists no provider's models")
    end

    setup do
      test_pid = self()
      engine_role = Application.fetch_env(:fermix_web, :engine_role)
      on_exit(fn -> restore_env(:fermix_web, :engine_role, engine_role) end)

      Application.put_env(:fermix_web, :engine_role, fn ->
        %{role: :device, primary: "aws i-0f3b1c"}
      end)

      reached = fn name ->
        fn _args -> send(test_pid, {:reached, name}) && {:error, :reached} end
      end

      Application.put_env(:fermix_web, :xai_login_runner, reached.(:xai_login))
      Application.put_env(:fermix_web, :chatgpt_login_runner, reached.(:chatgpt_login))
      Application.put_env(:fermix_web, :chatgpt_logout_runner, reached.(:chatgpt_logout))

      Application.put_env(:fermix_web, :plugin_auth_runner, fn name, _opts ->
        send(test_pid, {:reached, {:plugin_auth, name}})
        {:error, :reached}
      end)

      Application.put_env(:fermix_web, :meetbot_signin_runner, fn ->
        send(test_pid, {:reached, :meetbot_signin})
        {:error, :cancelled}
      end)

      :ok
    end

    defp auth_file, do: Path.join(System.get_env("FERMIX_HOME"), "auth.json")

    for event <- ~w(xai_login chatgpt_login chatgpt_logout) do
      @event event

      test "#{event} is refused with the device sentence and reaches nothing", %{conn: conn} do
        {:ok, view, _html} = live(conn, "/setup?tab=provider")

        assert render_click(view, @event, %{}) =~ escaped(@device_sentence)
        refute_received {:reached, _what}
        refute File.exists?(auth_file())
      end
    end

    # The Anthropic pane offers its sign-in once Anthropic is configured.
    defp configure_anthropic do
      Application.put_env(:fermix_core, :providers,
        anthropic: [api_key: "sk-ant", primary: true, default_model: "claude-opus-4-8"]
      )

      :ok = ConfigStore.save_snapshot(ConfigStore.current_snapshot())
    end

    test "a Claude Code import is refused and stores nothing", %{conn: conn} do
      configure_anthropic()
      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      assert render_click(view, "anthropic_import", %{}) =~ escaped(@device_sentence)
      refute File.exists?(auth_file())
    end

    test "a pasted Anthropic setup token is refused before it is stored", %{conn: conn} do
      configure_anthropic()
      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      html =
        render_submit(view, "save_provider", %{
          "provider_form" => %{
            "provider" => "anthropic",
            "auth_mode" => "oauth",
            "anthropic_setup_token" => "sk-ant-oat01-invented"
          }
        })

      assert html =~ escaped(@device_sentence)
      refute File.exists?(auth_file())
    end

    test "a plugin's sign-in is refused and its runner never starts", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup?tab=plugins")

      assert render_click(view, "plugin_connect", %{"name" => "google_calendar"}) =~
               escaped(@device_sentence)

      refute_received {:reached, _what}
    end

    test "a plugin's sign-out is refused and its grant stays", %{conn: conn} do
      Application.put_env(:fermix_core, :plugins, enabled: ["google_calendar"])
      :ok = write_plugin_grant("google_calendar", "ready")
      before = File.read!(auth_file())
      {:ok, view, _html} = live(conn, "/setup?tab=plugins")

      assert render_click(view, "plugin_disconnect", %{"name" => "google_calendar"}) =~
               escaped(@device_sentence)

      assert File.read!(auth_file()) == before
    end

    test "the notetaker's sign-in is refused and its browser never opens", %{conn: conn} do
      install_dev_local_meetbot(System.get_env("FERMIX_HOME"))
      {:ok, view, _html} = live(conn, "/setup?tab=plugins")
      render_click(view, "open_meetings_config", %{})

      assert render_click(view, "meetbot_signin", %{}) =~ escaped(@device_sentence)

      refute_received {:reached, _what}
    end

    test "the doctor's provider probe shows the refusal in its own row", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup?tab=doctor")

      render_click(view, "run_doctor", %{})
      assert render_until(view, escaped(@device_sentence)) =~ "Provider probe"
    end

    # The listing would raise if it were reached; the provider pane that shows
    # its result is the primary's, so the page shows the primary's sentence.
    test "a provider's live model list is never called", %{conn: conn} do
      Application.put_env(:fermix_web, :model_listing_impl, UnreachableListing)
      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      html =
        render_change(view, "provider_changed", %{
          "provider_form" => %{"provider" => "openrouter"}
        })

      assert html =~ "id=\"primary-only-pane\""

      assert html =~
               "These settings are Fermix-wide, so they live on your server, aws i-0f3b1c. " <>
                 "Change them in the Fermix app on any of your computers."
    end
  end

  describe "/setup embed presentation" do
    # `?embed=1` is the macOS app's in-app dress: same LiveView, native read.
    # The rail is label-only (the app chrome owns identity, theme, and origin),
    # the pane is unboxed, and the ground is transparent so the app's palette
    # shows through the WKWebView.
    test "embed=1 renders the native presentation without browser chrome", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/setup?embed=1")

      assert html =~ "data-embed"
      assert html =~ "bg-transparent"

      # Rail rows are label-only: every section is still reachable...
      for label <- ["Provider", "Channels", "Plugins", "Doctor"] do
        assert html =~ label
      end

      # ...but the website-sidebar chrome is gone: wordmark, step counter,
      # progress, theme toggle, per-tab subtext, and the config-path line.
      refute html =~ ~s(aria-label="Fermix")
      refute html =~ "Step 1 of"
      refute html =~ "data-phx-theme"
      refute html =~ "Model and key"
      refute html =~ ConfigStore.path()
    end

    test "a normal browser session renders none of the embed dress", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/setup")

      refute html =~ ~r/<main[^>]+data-embed/
      refute html =~ "Sign-in opens in your browser and returns here."
      assert html =~ "Step 1 of"
      assert html =~ "data-phx-theme"
    end

    test "embed persists in the socket across tab navigation", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup?embed=1")

      html = view |> element("button[phx-value-tab=\"plugins\"]") |> render_click()

      assert html =~ "data-embed"
      refute html =~ "Step 1 of"
    end

    # The restart patch stamps `?tab=…&embed=1`, and the post-restart reload
    # re-mounts from that url: both params must be honored together.
    test "the post-restart url re-mounts embedded on the stamped tab", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/setup?embed=1&tab=doctor")

      assert html =~ "data-embed"
      assert html =~ "Readiness doctor"
    end

    test "embed explains the browser hand-off under the sign-in action", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup?embed=1")

      html =
        view
        |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "openai_codex"})
        |> render_change()

      assert html =~ "Sign-in opens in your browser and returns here."
    end

    test "the browser presentation never renders the hand-off caption", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      html =
        view
        |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "openai_codex"})
        |> render_change()

      refute html =~ "Sign-in opens in your browser and returns here."
    end
  end

  describe "/setup shell" do
    test "renders the onboarding header and config path", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/setup")

      assert html =~ "Fermix setup"
      assert html =~ "Step 1 of"
      assert html =~ ~s(aria-label="Fermix")
      assert html =~ ConfigStore.path()
    end

    test "renders setup categories without a read-only tools step", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/setup")

      for label <-
            [
              "Provider",
              "Voice",
              "Phone calls",
              "Channels",
              "Plugins",
              "Search",
              "Media",
              "Sandbox",
              "Coding Harnesses",
              "Memory",
              "Personalization",
              "Doctor"
            ] do
        assert html =~ label
      end

      refute html =~ "Agent skills"
      refute html =~ ~s(phx-value-tab="tools")
    end

    test "guided navigation changes panes without placeholder content", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      # Provider pane is the default
      assert render(view) =~ "Provider &amp; Model"

      html = view |> element("button[phx-value-tab=\"realtime\"]") |> render_click()
      assert html =~ ~s(id="setup-pane-realtime")

      # Switch to Personalization
      html = view |> element("button[phx-value-tab=\"personalization\"]") |> render_click()
      assert html =~ "Personalization"
      assert html =~ "Your name"

      for {tab, expected} <- [
            {"channels", "Channel coverage"},
            {"plugins", "Integrations"},
            {"search", "Search backend"},
            {"media", "Image generation"},
            {"sandbox", "Sandbox policy"},
            {"coding", "Coding harnesses"},
            {"memory", "Memory tuning"},
            {"doctor", "Readiness doctor"}
          ] do
        html = view |> element("button[phx-value-tab=\"#{tab}\"]") |> render_click()
        assert html =~ expected
        refute html =~ "coming soon"
        refute html =~ "later M10 stage"
      end
    end

    test "channels pane marks unconfigured channels as not configured, not ready", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      html = view |> element("button[phx-value-tab=\"channels\"]") |> render_click()

      # Disabled/unconfigured channels must not render a green "Ready" pill.
      assert html =~ "Not configured"
    end

    test "channels pane does not treat unresolved keyring markers as stored secrets", %{
      conn: conn
    } do
      Application.put_env(:fermix_channels, :telegram,
        enabled: true,
        bot_token: "@keyring",
        owner_user_id: "111"
      )

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element("button[phx-value-tab=\"channels\"]") |> render_click()

      assert html =~ ~s(name="channels_form[telegram_bot_token]")
      assert html =~ ~s(placeholder="paste secret")
      refute html =~ "stored - leave blank to keep"
    end

    test "plugins pane renders bundled plugin cards", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      html = view |> element("button[phx-value-tab=\"plugins\"]") |> render_click()

      assert html =~ ~s(data-plugin-group="google")
      assert html =~ ~s(data-plugin-name="google_calendar")
      assert html =~ ~s(data-plugin-name="gmail")
      assert html =~ ~s(data-plugin-name="google_drive")
      # Cards show short names under the Google group ("Google Calendar" -> "Calendar").
      assert html =~ "Calendar"
      assert html =~ "Gmail"
      assert html =~ "Drive"
      assert html =~ "data:image/"
      refute html =~ "Weather"
      assert html =~ "OAuth desktop client"
      # Provider groups carry an info "i" linking to where to create the client.
      assert html =~ "How to get google OAuth credentials"
      refute html =~ "Available from the catalog"
      refute html =~ "Plugin catalog ships with Fermix"
      refute html =~ ~s(phx-click="catalog_refresh")
      refute html =~ "coming later"
      refute html =~ "data-plugin-auth-trigger"
      refute html =~ "Installed skills"
    end

    test "an api_key plugin card prompts for the credential and connects on submit", %{conn: conn} do
      checkout = FermixTestSupport.SafeRm.make_tmp_dir!("setup-live-apikey")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf(checkout) end)
      File.mkdir_p!(Path.join(checkout, "discord"))

      File.write!(
        Path.join([checkout, "discord", "plugin.json"]),
        Jason.encode!(%{
          "schema_version" => 2,
          "name" => "discord",
          "display_name" => "Discord",
          "description" => "Discord api_key fixture",
          "category" => "communication",
          "version" => "1.0.0",
          "min_core_version" => "0.1.0",
          "plugin_api" => 2,
          "auth" => %{
            "type" => "api_key",
            "header" => "authorization",
            "scheme" => "Bot",
            "prompt" => "Discord token",
            "help_url" => "https://discord.com/developers/docs",
            "scopes" => []
          },
          "tools" => [],
          "skills" => []
        })
      )

      Application.put_env(:fermix_core, :plugins, enabled: ["discord"], dev_local: checkout)

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element("button[phx-value-tab=\"plugins\"]") |> render_click()

      # An api_key plugin renders the keychained-secret form, not just enable/disable.
      assert html =~ ~s(data-plugin-name="discord")
      assert html =~ "Needs key"
      assert html =~ ~s(phx-submit="set_plugin_secret")
      assert html =~ ~s(name="plugin_secret_form[value]")
      assert html =~ "Discord token"

      # Submitting the secret keychains it (via the stub) and the plugin connects.
      view
      |> form(~s|#plugin-secret-form-discord|, %{
        "plugin_secret_form" => %{"value" => "xoxb-secret"}
      })
      |> render_submit()

      assert {:ok, "xoxb-secret"} = FermixTestSupport.SecretWriterStub.get(:discord_plugin_secret)
    end

    test "an installed computer-use sidecar card reflects the feature flag, not registry enablement",
         %{conn: conn} do
      checkout = FermixTestSupport.SafeRm.make_tmp_dir!("setup-live-cu")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf(checkout) end)
      write_cu_dev_local(checkout)

      # The signed sidecar is installed (a registry plugin), but the feature lives
      # under [fermix_core.computer_use], never the [fermix_core.plugins] enabled
      # list. With no binary on disk ComputerUse.ready?/0 is false => "Needs setup".
      prev_cu = Application.get_env(:fermix_core, :computer_use)
      on_exit(fn -> restore_env(:fermix_core, :computer_use, prev_cu) end)
      Application.put_env(:fermix_core, :plugins, dev_local: checkout)
      Application.put_env(:fermix_core, :computer_use, enabled: true)

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      card = view |> element(~s|section[data-feature-name="computer_use_sidecar"]|) |> render()

      assert card =~ "Disable"
      assert card =~ "Needs setup"
      # Pre-fix this read [fermix_core.plugins] and rendered the install-time
      # "Enable" with the status pill hidden (:not_configured).
      refute card =~ ~s(phx-click="plugin_enable")

      # Core owns the branding: "Computer Use" (not the manifest's "…Sidecar"),
      # with the bundled blue-monitor logo rather than a letter fallback.
      assert card =~ "Computer Use"
      refute card =~ "Sidecar"
      assert card =~ "data:image/svg+xml"
      # No inline description: the details ride the info-icon tooltip (data-tip) and
      # the icon links to the docs page. Asserted here because this card renders on
      # every platform (the computer-history card is macOS-gated).
      assert card =~ ~s(data-tip="Fermix sees your screen)
      assert card =~ "Operator-only, off by default."
      assert card =~ ~s(href="https://fermix.ai/docs/computer-use/")
    end

    test "the computer-use native-driver card shows the compux release version, not the catalog entry",
         %{conn: conn} do
      # The sidecar ships via the pinned compux release; the bundled catalog
      # still carries the pre-compux 0.1.0 entry, whose version must not leak
      # onto the card (name and logo are already core-owned the same way).
      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      card = view |> element(~s|section[data-feature-name="computer_use_sidecar"]|) |> render()

      compux_vsn = to_string(Application.spec(:compux, :vsn))
      assert card =~ "v" <> compux_vsn
      refute card =~ "v0.1.0"
    end

    # The Ready state requires an installed sidecar, and the installed-check
    # resolves through Compux.Binary.target/0 — impossible on hosts compux
    # ships no artifact for (e.g. the linux-aarch64 CI leg).
    case Compux.Binary.target() do
      {:ok, _target} ->
        :ok

      {:error, reason} ->
        @tag skip: "compux sidecar unsupported on this host: #{inspect(reason)}"
    end

    test "a ready computer-use sidecar card shows Ready without a registry health check",
         %{conn: conn} do
      checkout = FermixTestSupport.SafeRm.make_tmp_dir!("setup-live-cu-ready")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf(checkout) end)
      write_cu_dev_local(checkout)
      write_cu_dev_local_binary(checkout)

      prev_cu = Application.get_env(:fermix_core, :computer_use)
      on_exit(fn -> restore_env(:fermix_core, :computer_use, prev_cu) end)
      Application.put_env(:fermix_core, :plugins, dev_local: checkout)
      Application.put_env(:fermix_core, :computer_use, enabled: true)

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      card = view |> element(~s|section[data-feature-name="computer_use_sidecar"]|) |> render()

      assert card =~ "Ready"
      assert card =~ "Disable"
      # The config-gated sidecar's registry status is :not_configured, so the
      # generic Check button would flash "not ready"; it must not render.
      refute card =~ ~s(phx-click="plugin_check")
    end

    # The computer-history card renders only on macOS (its AXObserver capture does
    # not port). Compile the assertion in only there so Linux CI stays green.
    if :os.type() == {:unix, :darwin} do
      test "the computer-history native-driver card renders info tooltip + docs link + controls (§22.3)",
           %{conn: conn} do
        # The tooltip's summarizer clause reads the live config, so establish the
        # shipped posture here rather than inheriting whatever ran before.
        Application.put_env(:fermix_core, :computer_history, [])

        {:ok, view, _html} = live(conn, "/setup")
        view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

        card = view |> element(~s|section[data-feature-name="computer_history"]|) |> render()

        assert card =~ "Computer History"
        # No visible description paragraph: the privacy posture rides the info-icon
        # tooltip (data-tip) — anchored to the attribute so a regression back to a
        # visible <p> would fail — and the icon links to the docs page.
        assert card =~
                 ~r/data-tip="[^"]*Passwords and secure fields are never captured[^"]*off-device/

        assert card =~ ~s(href="https://fermix.ai/docs/computer-history/")
        # The allowlist is no longer an inline text field — Enable opens the app
        # picker modal — and the Accessibility grant action is present.
        refute card =~ ~s(name="computer_history_apps")
        assert card =~ ~s(phx-click="open_computer_history_apps")
        assert card =~ ~s(phx-click="computer_history_grant")
      end

      # The disclosure must name the destination raw activity actually reaches
      # (§23.3): "off-device" is false when the summarizer runs on this Mac.
      test "the tooltip says on-device, never off-device, for the local summarizer (§23.3)",
           %{conn: conn} do
        Application.put_env(:fermix_core, :computer_history, summarizer: :local)

        {:ok, view, _html} = live(conn, "/setup")
        view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

        card = view |> element(~s|section[data-feature-name="computer_history"]|) |> render()

        assert card =~ "Summarized on-device (local model); off by default."
        refute card =~ "off-device"
      end

      test "the tooltip names the pinned Tier-3 provider as the off-device summarizer (§23.3)",
           %{conn: conn} do
        Application.put_env(:fermix_core, :computer_history, summarizer: :anthropic)

        {:ok, view, _html} = live(conn, "/setup")
        view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

        card = view |> element(~s|section[data-feature-name="computer_history"]|) |> render()

        assert card =~ "Summarized off-device by anthropic; off by default."
      end

      test "the default summarizer posture names the resolved subagent provider (§23.3)",
           %{conn: conn} do
        routing = Application.get_env(:fermix_core, :routing)
        on_exit(fn -> restore_env(:fermix_core, :routing, routing) end)
        Application.put_env(:fermix_core, :routing, subagent_provider: :anthropic)
        Application.put_env(:fermix_core, :computer_history, [])

        {:ok, view, _html} = live(conn, "/setup")
        view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

        card = view |> element(~s|section[data-feature-name="computer_history"]|) |> render()

        # The subagent tier, not a hardcoded string and not the primary provider
        # (`:openai` in this suite's baseline agent config).
        assert card =~ "Summarized off-device by anthropic; off by default."
      end

      # §9.4: recall runs on the chain the turn runs on, so the card discloses
      # WHERE it will surface — and, when it cannot, the one grant that fixes it.
      test "the tooltip names the provider recall surfaces through (§9.4)", %{conn: conn} do
        Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-test", primary: true])
        Application.put_env(:fermix_core, :computer_history, [])

        {:ok, view, _html} = live(conn, "/setup")
        view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

        card = view |> element(~s|section[data-feature-name="computer_history"]|) |> render()

        # The card renders the Gate's own sentence, so the tooltip, `/history
        # status` and the doctor row cannot describe one chain three ways.
        assert card =~ "Chat: history turns run on openai."
      end

      test "the tooltip names the grant recall needs when the primary is ungranted (§9.4)", %{
        conn: conn
      } do
        Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-test", primary: true])
        Application.put_env(:fermix_core, :computer_history, summarizer: :local)

        {:ok, view, _html} = live(conn, "/setup")
        view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

        card = view |> element(~s|section[data-feature-name="computer_history"]|) |> render()

        assert card =~ "Chat: history cannot surface"
        assert card =~ "the lead of your chat chain openai is not granted"
        assert card =~ "remote_summaries = [&quot;openai&quot;]"
      end

      # M32.1 §2.1/§2.2: consent is per app, so the card must say that allowing a
      # browser records the address of EVERY site visited in it — and that typed
      # text is captured only outside private windows, which is the only gate left
      # on browser content.
      test "the tooltip claims every site and typed text outside private windows",
           %{conn: conn} do
        Application.put_env(:fermix_core, :computer_history, [])

        {:ok, view, _html} = live(conn, "/setup")
        view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

        card = view |> element(~s|section[data-feature-name="computer_history"]|) |> render()

        assert card =~
                 "Opt-in activity memory from the apps you allow: window titles, and in " <>
                   "browsers the page titles and addresses of every site you visit, plus " <>
                   "typed text outside private windows."

        assert card =~ "Passwords and secure fields are never captured."
        refute card =~ "only window titles"
      end
    end

    test "the app-picker modal lists installed apps by name, toggles a selection, and filters",
         %{conn: conn} do
      # Inject a fixed app list so the modal never scans the host (hermetic).
      Application.put_env(:fermix_web, :installed_apps_impl, fn ->
        [
          %{name: "Safari", bundle_id: "com.apple.Safari"},
          %{name: "Notes", bundle_id: "com.apple.Notes"}
        ]
      end)

      on_exit(fn -> Application.delete_env(:fermix_web, :installed_apps_impl) end)

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      # The card's Enable/Edit-apps button dispatches this; drive it directly so the
      # modal flow runs on every platform, not only where the macOS card renders.
      modal = render_hook(view, "open_computer_history_apps", %{})

      assert modal =~ "Apps to record"
      # The search form intercepts Enter (phx-submit) so a native submit can't reload
      # the LiveView and wipe the transient picker selection.
      assert modal =~ ~s(phx-submit="computer_history_apps_filter")
      assert modal =~ "Safari"
      assert modal =~ "com.apple.Safari"
      assert modal =~ "Notes"
      # Nothing selected yet → Save is disabled, and saving is refused with guidance.
      assert modal =~ ~r/phx-click="save_computer_history_apps"[^>]*disabled/
      assert render_hook(view, "save_computer_history_apps", %{}) =~ "Pick at least one app"

      # Toggle Safari on → one selected.
      assert render_hook(view, "toggle_computer_history_app", %{"bundle" => "com.apple.Safari"}) =~
               "1 selected"

      # Filtering to a non-match shows the empty state but keeps the selection.
      filtered = render_hook(view, "computer_history_apps_filter", %{"q" => "zzz"})
      assert filtered =~ "No app matches your search."
      assert filtered =~ "1 selected"

      # Cancelling closes the modal.
      refute render_hook(view, "close_computer_history_picker", %{}) =~ "Apps to record"
    end

    # The core consent transaction: with the shared sidecar installed, saving the
    # picker writes the chosen apps AND flips enabled in one act. Needs a resolvable
    # sidecar target, so it is skipped on hosts compux ships no artifact for.
    case Compux.Binary.target() do
      {:ok, _target} ->
        :ok

      {:error, reason} ->
        @tag skip: "compux sidecar unsupported on this host: #{inspect(reason)}"
    end

    test "saving the picker with the sidecar installed enables Computer History with the chosen apps",
         %{conn: conn} do
      checkout = FermixTestSupport.SafeRm.make_tmp_dir!("setup-live-ch-enable")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf(checkout) end)
      write_cu_dev_local(checkout)
      write_cu_dev_local_binary(checkout)

      prev_plugins = Application.get_env(:fermix_core, :plugins)
      on_exit(fn -> restore_env(:fermix_core, :plugins, prev_plugins) end)
      Application.put_env(:fermix_core, :plugins, dev_local: checkout)

      Application.put_env(:fermix_web, :installed_apps_impl, fn ->
        [%{name: "Safari", bundle_id: "com.apple.Safari"}]
      end)

      on_exit(fn -> Application.delete_env(:fermix_web, :installed_apps_impl) end)

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()
      render_hook(view, "open_computer_history_apps", %{})
      render_hook(view, "toggle_computer_history_app", %{"bundle" => "com.apple.Safari"})
      saved = render_hook(view, "save_computer_history_apps", %{})

      # Modal closes and the flash confirms the enable path (not the install path).
      refute saved =~ "Apps to record"
      assert saved =~ "Computer History enabled. Restart to apply."

      # The apps + enabled flag are persisted together.
      assert {:ok, persisted} = ConfigStore.load_runtime_config(resolve_secrets: false)
      ch = persisted[:fermix_core][:computer_history]
      assert ch[:enabled] == true
      assert "com.apple.Safari" in ch[:apps]
    end

    # The other half of the consent transaction: driver absent → save persists the
    # apps, installs the shared driver, and completion enables Computer History —
    # the feature the operator consented to — never Computer Use.
    test "saving the picker with the driver missing installs it, then enables Computer History, not Computer Use",
         %{conn: conn} do
      test_pid = self()

      Application.put_env(:fermix_web, :computer_use_installer, fn ->
        send(test_pid, :driver_install_ran)
        {:ok, :installed}
      end)

      on_exit(fn -> Application.delete_env(:fermix_web, :computer_use_installer) end)

      Application.put_env(:fermix_web, :installed_apps_impl, fn ->
        [%{name: "Safari", bundle_id: "com.apple.Safari"}]
      end)

      on_exit(fn -> Application.delete_env(:fermix_web, :installed_apps_impl) end)

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()
      render_hook(view, "open_computer_history_apps", %{})
      render_hook(view, "toggle_computer_history_app", %{"bundle" => "com.apple.Safari"})
      saved = render_hook(view, "save_computer_history_apps", %{})

      # Save takes the install path (driver missing) and says which feature will
      # turn on — not the generic Computer Use download flash.
      assert saved =~ "Computer History will turn on when it finishes."
      assert_receive :driver_install_ran

      # Install completion flips Computer History on (the `on_done` routing).
      render_until(view, "Computer History enabled. Restart to apply.")

      assert {:ok, persisted} = ConfigStore.load_runtime_config(resolve_secrets: false)
      ch = persisted[:fermix_core][:computer_history]
      assert ch[:enabled] == true
      assert "com.apple.Safari" in ch[:apps]
      # The driver install must complete the feature that asked for it — a
      # Computer History-initiated install never turns Computer Use on.
      cu = persisted[:fermix_core][:computer_use] || []
      refute Keyword.get(cu, :enabled, false)
    end

    test "the transcription tab is labelled Voice notes and there is no separate Meetings tab",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")
      html = render(view)

      # The transcription tab kept its id but got a clearer label.
      assert has_element?(view, ~s|button[phx-value-tab="transcription"]|)
      assert html =~ "Voice notes"

      # The Meetings tab is gone — its config lives in the card's panel now.
      refute has_element?(view, ~s|button[phx-value-tab="meetings"]|)
    end

    test "the meeting notetaker renders as a native-driver card beside computer-use, on-device is not a card",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      cu = view |> element(~s|section[data-feature-name="computer_use_sidecar"]|) |> render()
      meetings = view |> element(~s|section[data-feature-name="meetings"]|) |> render()

      assert cu =~ "Computer Use"
      assert cu =~ "Let Fermix drive the screen"

      # On-device speech lives in the Voice notes tab, not as its own card.
      refute has_element?(view, ~s|section[data-feature-name="local_transcription"]|)

      # Meeting notetaker: enable + a Configure button that opens the config panel.
      assert meetings =~ "Meeting Notetaker"
      assert meetings =~ "Joins Google Meet or Zoom on your ask"
      assert meetings =~ ~s(href="https://fermix.ai/docs/meeting-notetaker/")
      assert meetings =~ ~s(phx-click="enable_meetings")
      assert meetings =~ ~s(phx-click="open_meetings_config")
      refute meetings =~ ~s(phx-value-tab="meetings")
    end

    test "enabling the meeting notetaker from the card flips the config, asks for a restart, and installs",
         %{conn: conn} do
      parent = self()

      Application.put_env(:fermix_web, :meetbot_installer, fn ->
        send(parent, :meetbot_install_started)
        {:error, :no_pinned_release}
      end)

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      html = view |> element(~s|button[phx-click="enable_meetings"]|) |> render_click()

      assert html =~ "Restart to apply"
      assert_receive :meetbot_install_started
      assert render_async(view) =~ escaped(MeetbotInstaller.error_message(:no_pinned_release))
      assert Keyword.get(Application.get_env(:fermix_core, :meetings, []), :enabled) == true
    end

    test "opening the config while enabled-but-uninstalled resumes the install (version-bump heal)",
         %{conn: conn} do
      parent = self()
      prev = Application.get_env(:fermix_core, :meetings)
      on_exit(fn -> restore_env(:fermix_core, :meetings, prev) end)
      # Enabled in config, but the pinned sidecar is not on disk (a fresh tmp
      # home stands in for the version bump that stranded an older install).
      Application.put_env(:fermix_core, :meetings, enabled: true)

      Application.put_env(:fermix_web, :meetbot_installer, fn ->
        send(parent, :meetbot_install_started)
        {:error, :no_pinned_release}
      end)

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      html =
        view
        |> element(
          ~s|section[data-feature-name="meetings"] button[phx-click="open_meetings_config"]|
        )
        |> render_click()

      # Opening the config — not just enabling — kicks the install, and the hint
      # under the still-disabled sign-in reads as installing, not "enable first".
      assert_receive :meetbot_install_started
      assert html =~ "Installing the notetaker"
      refute html =~ "Enable the notetaker above"
    end

    test "an enabled meeting-notetaker card offers Disable and Configure, not Enable", %{
      conn: conn
    } do
      prev = Application.get_env(:fermix_core, :meetings)
      on_exit(fn -> restore_env(:fermix_core, :meetings, prev) end)
      Application.put_env(:fermix_core, :meetings, enabled: true)

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      card = view |> element(~s|section[data-feature-name="meetings"]|) |> render()

      assert card =~ ~s(phx-click="disable_meetings")
      assert card =~ ~s(phx-click="open_meetings_config")
      refute card =~ ~s(phx-click="enable_meetings")
    end

    test "oauth plugin connect requires Google client config before enabling", %{conn: conn} do
      parent = self()

      Application.put_env(:fermix_web, :plugin_auth_runner, fn name, _opts ->
        send(parent, {:unexpected_plugin_auth, name})
        {:error, :unexpected_auth_start}
      end)

      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"plugins\"]") |> render_click()

      html =
        view
        |> element(~s|button[phx-click="plugin_enable"][phx-value-name="google_calendar"]|)
        |> render_click()

      assert html =~ "Save a Google OAuth client first"
      refute_receive {:unexpected_plugin_auth, _name}, 50
      plugins = Application.get_env(:fermix_core, :plugins, [])
      refute "google_calendar" in Keyword.get(plugins, :enabled, [])
    end

    test "saving Google OAuth requires a desktop secret before auth opens", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"plugins\"]") |> render_click()

      view
      |> element(~s|button[phx-click="open_oauth_modal"][phx-value-provider="google"]|)
      |> render_click()

      html =
        view
        |> form("#oauth-client-form-google",
          oauth_client_form: %{client_id: "123.apps.googleusercontent.com", redirect_port: "1455"}
        )
        |> render_submit()

      assert html =~ "Google OAuth Client secret is required."
      refute html =~ ~s(data-plugin-auth-trigger="true")
      assert Application.get_env(:fermix_core, :oauth, %{}) == %{}
    end

    test "plugins pane saves OAuth config and enables plugins after auth succeeds", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      parent = self()

      Application.put_env(:fermix_web, :plugin_auth_runner, fn name, opts ->
        Keyword.fetch!(opts, :opener).("https://auth.example/#{name}")
        :ok = write_ready_plugin_auth(name)
        {:ok, _snapshot} = PluginConfig.enable(name)
        send(parent, {:plugin_auth_started, name})
        {:ok, %{status: "ready"}}
      end)

      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"plugins\"]") |> render_click()

      view
      |> element(~s|button[phx-click="open_oauth_modal"][phx-value-provider="google"]|)
      |> render_click()

      html =
        view
        |> form("#oauth-client-form-google",
          oauth_client_form: %{
            client_id: "123.apps.googleusercontent.com",
            client_secret: "desktop-secret",
            redirect_port: "1455"
          }
        )
        |> render_submit()

      assert html =~ "Google OAuth client saved."
      google = Application.get_env(:fermix_core, :oauth) |> Map.fetch!("google")
      assert Keyword.get(google, :client_id) == "123.apps.googleusercontent.com"
      assert Keyword.get(google, :client_secret) == "desktop-secret"
      assert render(view) =~ ~s(data-plugin-auth-trigger="true")

      html =
        view
        |> element(~s|button[phx-click="plugin_enable"][phx-value-name="google_drive"]|)
        |> render_click()

      assert html =~ "Opening Google Drive sign-in"
      assert_receive {:plugin_auth_started, "google_drive"}
      # The runner's completion lands async — poll rather than racing one render.
      html = render_until(view, "Google Drive connected.")
      assert html =~ "Ready"
      refute html =~ "https://auth.example/google_drive"

      plugins = Application.get_env(:fermix_core, :plugins)
      assert "google_drive" in Keyword.get(plugins, :enabled, [])

      html =
        view
        |> element(~s|button[phx-click="plugin_enable"][phx-value-name="google_calendar"]|)
        |> render_click()

      assert html =~ "Opening Google Calendar sign-in"
      assert_receive {:plugin_auth_started, "google_calendar"}
      html = render_until(view, "Google Calendar connected.")
      assert html =~ "Ready"
      refute html =~ "https://auth.example/google_calendar"

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "[fermix_core.oauth.google]"
      assert contents =~ ~s(client_id = "123.apps.googleusercontent.com")
      assert contents =~ "[fermix_core.plugins.google_drive]"
      assert contents =~ ~s(enabled = ["google_drive", "google_calendar"])
    end

    # The flash used to be the vendor's raw body, in which the redactor had
    # turned "Token" into "[REDACTED]". A refused sign-in client has a fix, and
    # the flash names it in the words every surface uses.
    test "a refused sign-in client flashes the sentence that names the fix", %{conn: conn} do
      detail = %{
        provider: "google",
        provider_name: "Google",
        status: 401,
        error: "invalid_client",
        description: "Unauthorized"
      }

      Application.put_env(:fermix_web, :plugin_auth_runner, fn _name, _opts ->
        {:error, {:oauth_client_rejected, detail}}
      end)

      view = start_google_calendar_auth(conn)

      html = render_until(view, ClientRejection.sentence(detail))
      refute html =~ "[REDACTED]"
      refute html =~ "oauth_client_rejected"
    end

    test "a refused sign-in client card names the cause and points at the client form", %{
      conn: conn
    } do
      Application.put_env(:fermix_core, :plugins, enabled: ["google_calendar"])

      Application.put_env(:fermix_core, :oauth, %{
        "google" => [client_id: "123.apps.googleusercontent.com", client_secret: "stale"]
      })

      :ok = write_plugin_grant("google_calendar", "client_rejected")

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      card = view |> element(~s|section[data-plugin-name="google_calendar"]|) |> render()

      assert card =~ ClientRejection.grant_sentence("google")
      # Signing in again stays available: it is the second half of the fix.
      assert card =~ ~s(phx-click="plugin_connect")
      assert card =~ "Reauthorize"

      view
      |> element(
        ~s|section[data-plugin-name="google_calendar"] button[phx-click="open_oauth_modal"]|
      )
      |> render_click()

      assert has_element?(view, "#oauth-client-form-google")
    end

    test "a grant that merely expired names no refused client", %{conn: conn} do
      Application.put_env(:fermix_core, :plugins, enabled: ["google_calendar"])

      Application.put_env(:fermix_core, :oauth, %{
        "google" => [client_id: "123.apps.googleusercontent.com", client_secret: "desktop"]
      })

      :ok = write_plugin_grant("google_calendar", "reauthorization_required")

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      card = view |> element(~s|section[data-plugin-name="google_calendar"]|) |> render()

      assert card =~ "Reauthorize"
      refute card =~ ClientRejection.grant_sentence("google")
      refute card =~ ~s(phx-click="open_oauth_modal")
    end

    test "oauth plugin enable clears the fallback URL after auth completes", %{
      conn: conn
    } do
      parent = self()

      Application.put_env(:fermix_web, :plugin_auth_runner, fn name, opts ->
        send(parent, {:plugin_auth_started, name})
        Keyword.fetch!(opts, :opener).("https://auth.example/#{name}")
        {:ok, %{status: "ready"}}
      end)

      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"plugins\"]") |> render_click()

      view
      |> element(~s|button[phx-click="open_oauth_modal"][phx-value-provider="google"]|)
      |> render_click()

      view
      |> form("#oauth-client-form-google",
        oauth_client_form: %{
          client_id: "123.apps.googleusercontent.com",
          client_secret: "desktop-secret",
          redirect_port: "1455"
        }
      )
      |> render_submit()

      view
      |> element(~s|button[phx-click="plugin_enable"][phx-value-name="google_calendar"]|)
      |> render_click()

      assert_receive {:plugin_auth_started, "google_calendar"}
      refute render(view) =~ "https://auth.example/google_calendar"
    end

    test "the oauth fallback sign-in link is rendered, then dropped when it expires", %{
      conn: conn
    } do
      parent = self()

      # No timeout override, so the production expiry applies: nothing can
      # retract the link while this test runs, and the runner parks until the
      # test releases it, so "auth is pending" is a state the test holds open
      # rather than a window it has to beat.
      Application.put_env(:fermix_web, :plugin_auth_runner, fn name, opts ->
        Keyword.fetch!(opts, :opener).("https://auth.example/#{name}")
        send(parent, {:plugin_auth_started, name, self()})

        receive do
          :finish_auth -> {:error, :cancelled}
        after
          5_000 -> {:error, :runner_never_released}
        end
      end)

      view = start_google_calendar_auth(conn)

      assert_receive {:plugin_auth_started, "google_calendar", runner}
      assert render(view) =~ "https://auth.example/google_calendar"

      # Drive the expiry the LiveView schedules for itself rather than racing
      # it. This message is in the LiveView's mailbox before render/1's sync
      # ping is created, so no amount of host slowness reorders the two; that
      # the LiveView schedules it at all is the next test's job.
      send(
        view.pid,
        {:clear_plugin_auth_url, "google_calendar", "https://auth.example/google_calendar"}
      )

      refute render(view) =~ "https://auth.example/google_calendar"

      send(runner, :finish_auth)
    end

    test "the fallback sign-in link expiry is scheduled from the configured timeout", %{
      conn: conn
    } do
      parent = self()
      Application.put_env(:fermix_web, :plugin_auth_url_timeout_ms, 20)

      Application.put_env(:fermix_web, :plugin_auth_runner, fn name, opts ->
        Keyword.fetch!(opts, :opener).("https://auth.example/#{name}")
        send(parent, {:plugin_auth_started, name, self()})

        receive do
          :finish_auth -> {:error, :cancelled}
        after
          5_000 -> {:error, :runner_never_released}
        end
      end)

      view = start_google_calendar_auth(conn)

      assert_receive {:plugin_auth_started, "google_calendar", runner}

      # Nothing asserts the link is still on screen here: at a 20 ms expiry it
      # is transient by construction and catching it is the race this test used
      # to lose. Waiting for a state to arrive is bounded-safe. The runner is
      # parked, so the scheduled expiry is the only thing that can drop the
      # link, and with no timer at all this poll runs out.
      assert render_until_missing(view, "https://auth.example/google_calendar"),
             "the sign-in link outlived its configured expiry"

      send(runner, :finish_auth)
    end

    test "the OAuth client modal stays closed until Connect, then opens on credentials", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element("button[phx-value-tab=\"plugins\"]") |> render_click()

      # The compact row replaces the always-visible client form; the form only
      # exists once the modal is opened.
      refute html =~ ~s(id="oauth-client-form-google")
      assert html =~ "Not set up · required to connect"

      modal_html =
        view
        |> element(~s|button[phx-click="open_oauth_modal"][phx-value-provider="google"]|)
        |> render_click()

      assert modal_html =~ ~s(role="dialog")
      assert modal_html =~ "Connect Google"
      assert modal_html =~ ~s(id="oauth-client-form-google")
    end

    test "saving the OAuth client advances the modal to the sign-in confirmation step", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/setup")
      view |> element("button[phx-value-tab=\"plugins\"]") |> render_click()

      view
      |> element(~s|button[phx-click="open_oauth_modal"][phx-value-provider="google"]|)
      |> render_click()

      html =
        view
        |> form("#oauth-client-form-google",
          oauth_client_form: %{
            client_id: "123.apps.googleusercontent.com",
            client_secret: "desktop-secret",
            redirect_port: "1455"
          }
        )
        |> render_submit()

      # The modal stays open on its confirmation step and the plugin cards now
      # carry the popup pre-open trigger (client configured).
      assert html =~ "Google OAuth client saved."
      assert html =~ "Connect each Google integration"
      assert html =~ ~s(phx-click="close_oauth_modal")
      assert html =~ ~s(data-plugin-auth-trigger="true")
    end

    test "closing the OAuth client modal removes the credentials form", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")
      view |> element("button[phx-value-tab=\"plugins\"]") |> render_click()

      opened =
        view
        |> element(~s|button[phx-click="open_oauth_modal"][phx-value-provider="google"]|)
        |> render_click()

      assert opened =~ ~s(id="oauth-client-form-google")

      closed = render_click(view, "close_oauth_modal", %{})
      refute closed =~ ~s(id="oauth-client-form-google")
    end

    test "doctor pane keeps read-only skill count", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      html = view |> element("button[phx-value-tab=\"doctor\"]") |> render_click()

      assert html =~ "Skill summary"
      assert html =~ "Operator trusted"
      assert html =~ "Guest scoped"
    end

    test "doctor pane surfaces a computer-use permission section", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      html = view |> element("button[phx-value-tab=\"doctor\"]") |> render_click()

      assert html =~ "Computer use"
    end

    test "Save & next saves the current step and advances", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      assert render(view) =~ "Provider &amp; Model"

      html =
        view
        |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "openai_codex"})
        |> render_submit(%{"__nav" => "next"})

      assert html =~ "Provider saved."
      assert html =~ ~s(id="setup-pane-realtime")
    end

    test "provider pane offers canonical reasoning effort levels (xhigh, not minimal)", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/setup")

      html =
        view
        |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "openai_codex"})
        |> render_change()

      assert html =~ "Reasoning effort"
      assert html =~ ~s(value="xhigh")
      refute html =~ ~s(value="minimal")
    end

    test "reasoning effort options follow the selected model (max only for gpt-5.6)", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/setup")

      older =
        view
        |> form("form[phx-submit=\"save_provider\"]",
          provider_form: %{provider: "openai", default_model: "gpt-5.5"}
        )
        |> render_change()

      assert older =~ ~s(value="xhigh")
      refute older =~ ~s(value="max")

      newer =
        view
        |> form("form[phx-submit=\"save_provider\"]",
          provider_form: %{provider: "openai", default_model: "gpt-5.6-sol"}
        )
        |> render_change()

      assert newer =~ ~s(value="max")
    end

    test "provider pane offers a Sub-agent model select that persists to routing", %{conn: conn} do
      routing = Application.get_env(:fermix_core, :routing, [])
      on_exit(fn -> Application.put_env(:fermix_core, :routing, routing) end)

      {:ok, view, _html} = live(conn, "/setup")

      html =
        view
        |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "openai"})
        |> render_change()

      assert html =~ "Sub-agent model"
      assert html =~ "Same as main model"

      view
      |> form("form[phx-submit=\"save_provider\"]",
        provider_form: %{
          provider: "openai",
          openai_api_key: "sk-x",
          subagent_model: "gpt-5.4-mini"
        }
      )
      |> render_submit()

      assert {:ok, persisted} = ConfigStore.load_runtime_config(resolve_secrets: false)
      routing_cfg = Keyword.get(persisted.fermix_core, :routing, [])
      assert Keyword.get(routing_cfg, :subagent_model) == "gpt-5.4-mini"
    end

    test "a sub-agent model not in the primary's catalog is not surfaced as current", %{
      conn: conn
    } do
      routing = Application.get_env(:fermix_core, :routing, [])
      on_exit(fn -> Application.put_env(:fermix_core, :routing, routing) end)
      # claude-haiku-4-5 is an Anthropic model; the primary pane (openai) doesn't list
      # it. Sub-agents run on the primary, so a stale cross-provider pin is NOT shown
      # as "(current)" — the select falls back to "Same as main" and self-heals on save.
      Application.put_env(:fermix_core, :routing, subagent_model: "claude-haiku-4-5")

      {:ok, view, _html} = live(conn, "/setup")

      html = render(view)
      refute html =~ "claude-haiku-4-5"
      assert html =~ "Same as main model"
    end

    test "the sub-agent model select appears only on the primary provider's pane", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      # The default pane is openai (the primary via agent.provider) -> select shown.
      assert render(view) =~ "Sub-agent model"

      # Switch to a non-primary provider pane -> the global select is hidden there.
      html =
        view
        |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "anthropic"})
        |> render_change()

      refute html =~ "Sub-agent model"
    end

    test "selecting a new keyed backend persists its key", %{conn: conn, tmp_home: tmp_home} do
      {:ok, view, _html} = live(conn, "/setup")

      view
      |> element("button[phx-value-tab=\"search\"]")
      |> render_click()

      html =
        view
        |> form("form[phx-submit=\"save_search\"]", search_form: %{backend: "brave"})
        |> render_change()

      assert html =~ "search_form[brave_api_key]"
      refute html =~ "search_form[perplexity_api_key]"

      view
      |> form("form[phx-submit=\"save_search\"]",
        search_form: %{backend: "brave", brave_api_key: "brave-live-test"}
      )
      |> render_submit()

      web_search =
        :fermix_core
        |> Application.get_env(:tools, [])
        |> Keyword.get(:web_search, [])

      assert Keyword.get(web_search, :backend) == :brave
      assert Keyword.get(web_search, :brave_api_key) == "brave-live-test"

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ ~s(backend = "brave")
      assert contents =~ ~s(brave_api_key = "@keyring")
    end

    test "Save & next persists the backend (same as Save search, then advances)", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"search\"]") |> render_click()

      view
      |> form("form[phx-submit=\"save_search\"]", search_form: %{backend: "duckduckgo"})
      |> render_submit(%{"__nav" => "next"})

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "[fermix_core.tools.web_search]"
      assert contents =~ ~s(backend = "duckduckgo")
    end
  end

  describe "restart navigation" do
    test "an explicit ?tab= lands the operator on that tab, not next_action_tab", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/setup?tab=doctor")

      # Provider is unconfigured here, so next_action_tab would normally choose
      # the provider tab; an explicit ?tab=doctor must win.
      assert html =~ "Readiness doctor"
      refute html =~ "Provider &amp; Model"
    end

    test "no tab param falls through to next_action_tab", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/setup")

      assert html =~ "Provider &amp; Model"
    end

    test "an unknown tab param falls back to next_action_tab without crashing", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/setup?tab=bogus")

      assert html =~ "Provider &amp; Model"
    end
  end

  describe "Search form" do
    test "selecting a backend reveals only that key and persists it", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view
      |> element("button[phx-value-tab=\"search\"]")
      |> render_click()

      # DuckDuckGo (default) exposes no key field.
      refute render(view) =~ "search_form[tavily_api_key]"

      # Selecting Tavily reveals only the Tavily key field.
      html =
        view
        |> form("form[phx-submit=\"save_search\"]", search_form: %{backend: "tavily"})
        |> render_change()

      assert html =~ "search_form[tavily_api_key]"
      refute html =~ "search_form[exa_api_key]"
      refute html =~ "search_form[parallel_api_key]"

      view
      |> form("form[phx-submit=\"save_search\"]",
        search_form: %{backend: "tavily", tavily_api_key: "tvly-live-test"}
      )
      |> render_submit()

      assert render(view) =~ "Search saved."

      web_search =
        :fermix_core
        |> Application.get_env(:tools, [])
        |> Keyword.get(:web_search, [])

      assert Keyword.get(web_search, :backend) == :tavily
      assert Keyword.get(web_search, :tavily_api_key) == "tvly-live-test"

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "[fermix_core.tools.web_search]"
      assert contents =~ ~s(backend = "tavily")
      assert contents =~ ~s(tavily_api_key = "@keyring")
    end

    test "selecting Firecrawl reveals only its key field and persists it", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view
      |> element("button[phx-value-tab=\"search\"]")
      |> render_click()

      html =
        view
        |> form("form[phx-submit=\"save_search\"]", search_form: %{backend: "firecrawl"})
        |> render_change()

      assert html =~ "search_form[firecrawl_api_key]"
      refute html =~ "search_form[tavily_api_key]"
      refute html =~ "search_form[perplexity_api_key]"

      view
      |> form("form[phx-submit=\"save_search\"]",
        search_form: %{backend: "firecrawl", firecrawl_api_key: "fc-live-test"}
      )
      |> render_submit()

      web_search =
        :fermix_core
        |> Application.get_env(:tools, [])
        |> Keyword.get(:web_search, [])

      assert Keyword.get(web_search, :backend) == :firecrawl
      assert Keyword.get(web_search, :firecrawl_api_key) == "fc-live-test"

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ ~s(backend = "firecrawl")
      assert contents =~ ~s(firecrawl_api_key = "@keyring")
    end

    # MILESTONE_31 §14.1: one key, two consumers. Reaching `place_search` must not
    # cost the operator their web backend — a field that renders only under the
    # Brave radio would make selecting Brave the price of entering the key.
    test "the Brave key is enterable without making Brave the web backend (M31 §14.1)", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      html = view |> element("button[phx-value-tab=\"search\"]") |> render_click()

      assert html =~ "search_form[brave_api_key]"

      view
      |> form("form[phx-submit=\"save_search\"]",
        search_form: %{backend: "duckduckgo", brave_api_key: "brave-place-only"}
      )
      |> render_submit()

      web_search =
        :fermix_core
        |> Application.get_env(:tools, [])
        |> Keyword.get(:web_search, [])

      assert Keyword.get(web_search, :backend) == :duckduckgo
      assert Keyword.get(web_search, :brave_api_key) == "brave-place-only"

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ ~s(backend = "duckduckgo")
      assert contents =~ ~s(brave_api_key = "@keyring")
    end

    test "the Brave key is labelled for both consumers (M31 §14.1)", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"search\"]") |> render_click()

      html =
        view
        |> form("form[phx-submit=\"save_search\"]", search_form: %{backend: "brave"})
        |> render_change()

      assert html =~ "Brave Search API key (web and place search)"
      refute html =~ ">Brave API key<"
    end

    test "the place posture is stated whatever the web backend (M31 §13.4)", %{conn: conn} do
      Application.put_env(:fermix_core, :tools, web_search: [], place_search: [backend: "brave"])

      {:ok, view, _html} = live(conn, "/setup")

      html = view |> element("button[phx-value-tab=\"search\"]") |> render_click()

      # DuckDuckGo is selected: place_search readiness and its posture are still
      # stated, because the Brave key does not require Brave as the web backend.
      assert html =~ "place_search"
      assert html =~ "metered separately"
      assert html =~ "transient"
      assert html =~ "https://api-dashboard.search.brave.com"
    end

    test "place readiness follows the saved Brave key", %{conn: conn} do
      Application.put_env(:fermix_core, :tools,
        web_search: [brave_api_key: "brave-secret"],
        place_search: [backend: "brave"]
      )

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element("button[phx-value-tab=\"search\"]") |> render_click()

      assert html =~ ~s(data-place-search="ready")
      refute html =~ "brave-secret"
    end

    test "place readiness reports the missing key", %{conn: conn} do
      Application.put_env(:fermix_core, :tools, web_search: [], place_search: [backend: "brave"])

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element("button[phx-value-tab=\"search\"]") |> render_click()

      assert html =~ ~s(data-place-search="unconfigured")
    end

    # M72 §14.1: Apple Maps needs no key and is not metered, so the note says so
    # rather than asking for a Brave key. Whether it is ready is the host's
    # (a Mac with the helper), which the tool's own suite holds with the
    # platform named; this case holds only what the note says either way.
    test "under Apple Maps the note asks for no key and states no metering", %{conn: conn} do
      Application.put_env(:fermix_core, :tools,
        web_search: [],
        place_search: [backend: "apple_maps"]
      )

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element("button[phx-value-tab=\"search\"]") |> render_click()

      assert html =~ "Apple Maps"
      assert html =~ "not metered"
      refute html =~ "needs a Brave Search API key"
      refute html =~ "metered separately"
    end
  end

  describe "Media form (M15)" do
    test "selecting Google reveals its key field and persists it", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"media\"]") |> render_click()

      # OpenAI (default) shows its own key field — no Gemini key field.
      refute render(view) =~ "image_form[google_api_key]"

      # Selecting Google reveals only the Gemini key field.
      html =
        view
        |> form("form[phx-submit=\"save_image\"]", image_form: %{backend: "google"})
        |> render_change()

      assert html =~ "image_form[google_api_key]"

      view
      |> form("form[phx-submit=\"save_image\"]",
        image_form: %{
          backend: "google",
          model: "gemini-2.5-flash-image",
          google_api_key: "gm-live-test"
        }
      )
      |> render_submit()

      assert render(view) =~ "Media saved."

      generate_image =
        :fermix_core
        |> Application.get_env(:tools, [])
        |> Keyword.get(:generate_image, [])

      assert Keyword.get(generate_image, :backend) == "google"
      assert Keyword.get(generate_image, :model) == "gemini-2.5-flash-image"

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "[fermix_core.tools.generate_image]"
      assert contents =~ ~s(backend = "google")
      assert contents =~ ~s(google_api_key = "@keyring")
      refute contents =~ "gm-live-test"
    end

    test "selecting OpenAI shows its own key field and persists the backend", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"media\"]") |> render_click()

      html =
        view
        |> form("form[phx-submit=\"save_image\"]", image_form: %{backend: "openai"})
        |> render_change()

      refute html =~ "image_form[google_api_key]"
      assert html =~ "image_form[openai_api_key]"

      view
      |> form("form[phx-submit=\"save_image\"]",
        image_form: %{backend: "openai", model: "gpt-image-2"}
      )
      |> render_submit()

      generate_image =
        :fermix_core
        |> Application.get_env(:tools, [])
        |> Keyword.get(:generate_image, [])

      assert Keyword.get(generate_image, :backend) == "openai"
      assert Keyword.get(generate_image, :model) == "gpt-image-2"
      refute Keyword.has_key?(generate_image, :google_api_key)

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ ~s(backend = "openai")
      refute contents =~ "google_api_key"
    end

    test "the model field is a dropdown of the backend's supported models", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      html = view |> element("button[phx-value-tab=\"media\"]") |> render_click()

      # OpenAI (default): a real <select> carrying every curated entry.
      assert html =~ ~r{<select[^>]*name="image_form\[model\]"}
      assert html =~ "gpt-image-2"
      assert html =~ "gpt-image-2.6-flare"
      assert html =~ "gpt-image-2.6-sunburst"
      assert html =~ "gpt-image-2.5-flare"
      assert html =~ "gpt-image-2.5-sunburst"
      assert html =~ "gpt-image-1.5"

      # Switching backend swaps the options to that backend's model and drops
      # the OpenAI-only secondary tier.
      html =
        view
        |> form("form[phx-submit=\"save_image\"]", image_form: %{backend: "xai"})
        |> render_change()

      assert html =~ "grok-imagine-image-quality"
      refute html =~ "gpt-image-1.5"
      refute html =~ "gpt-image-2.5-flare"
      refute html =~ "gpt-image-2.6-flare"
    end

    test "shows an editable OpenAI key field, marked configured when the key is set", %{
      conn: conn
    } do
      Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-live-openai"])

      {:ok, view, _html} = live(conn, "/setup")

      html = view |> element("button[phx-value-tab=\"media\"]") |> render_click()

      # The field name IS the provider secret key, so saving folds it straight to
      # providers.openai.api_key — the same key OpenAI uses for chat.
      assert html =~ "image_form[openai_api_key]"
      assert html =~ "Already configured"
      # The secret itself never reaches the browser.
      refute html =~ "sk-live-openai"
    end

    test "shows an empty OpenAI key field when no key is set", %{conn: conn} do
      # The harness forces providers to [] — OpenAI has no key.
      {:ok, view, _html} = live(conn, "/setup")

      html = view |> element("button[phx-value-tab=\"media\"]") |> render_click()

      assert html =~ "image_form[openai_api_key]"
      refute html =~ "Already configured"
    end

    test "switching to xAI reveals its own editable key field", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"media\"]") |> render_click()

      html =
        view
        |> form("form[phx-submit=\"save_image\"]", image_form: %{backend: "xai"})
        |> render_change()

      assert html =~ "image_form[xai_api_key]"
      refute html =~ "image_form[openai_api_key]"
    end

    test "saving an OpenAI key persists it to the provider block via the keyring sentinel", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"media\"]") |> render_click()

      view
      |> form("form[phx-submit=\"save_image\"]",
        image_form: %{
          backend: "openai",
          model: "gpt-image-2",
          openai_api_key: "sk-live-openai-key"
        }
      )
      |> render_submit()

      assert render(view) =~ "Media saved."

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "[fermix_core.providers.openai]"
      assert contents =~ ~s(api_key = "@keyring")
      # The secret lands in the keyring (stub), never the config file.
      refute contents =~ "sk-live-openai-key"

      assert {:ok, "sk-live-openai-key"} =
               FermixTestSupport.SecretWriterStub.get(:openai_api_key)
    end

    test "saving an xAI key persists it to the xAI provider block", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"media\"]") |> render_click()

      # Switch first so the model select carries the xAI option (it is validated
      # against the rendered options on submit).
      view
      |> form("form[phx-submit=\"save_image\"]", image_form: %{backend: "xai"})
      |> render_change()

      view
      |> form("form[phx-submit=\"save_image\"]",
        image_form: %{
          backend: "xai",
          model: "grok-imagine-image-quality",
          xai_api_key: "xai-live-key"
        }
      )
      |> render_submit()

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "[fermix_core.providers.xai]"
      assert contents =~ ~s(api_key = "@keyring")
      # The key landed in the keyring (stub); OpenAI was never touched.
      refute contents =~ "[fermix_core.providers.openai]"
      refute contents =~ "xai-live-key"

      assert {:ok, "xai-live-key"} = FermixTestSupport.SecretWriterStub.get(:xai_api_key)
    end

    test "setting an image key never flips an already-configured primary", %{conn: conn} do
      # OpenAI is the established primary, carried by an explicit `primary = true`
      # flag (not the legacy agent.provider) — exactly what an image save must not flip.
      # Persisted to disk (with its keyring-backed secret) first, the way a prior setup
      # would leave it: the save's secret-retention guard then sees openai as a real,
      # already-configured provider rather than dropping an unbacked sentinel.
      :ok = FermixTestSupport.SecretWriterStub.put(:openai_api_key, "sk-primary-key")
      Application.put_env(:fermix_core, :providers, openai: [api_key: "@keyring", primary: true])
      Application.put_env(:fermix_core, :agent, name: "fermix")
      :ok = ConfigStore.save_snapshot(ConfigStore.current_snapshot())

      {:ok, view, _html} = live(conn, "/setup")

      # Set an xAI image key from the Media tab.
      view |> element("button[phx-value-tab=\"media\"]") |> render_click()

      view
      |> form("form[phx-submit=\"save_image\"]", image_form: %{backend: "xai"})
      |> render_change()

      view
      |> form("form[phx-submit=\"save_image\"]",
        image_form: %{
          backend: "xai",
          model: "grok-imagine-image-quality",
          xai_api_key: "xai-live-key"
        }
      )
      |> render_submit()

      # OpenAI keeps its primary flag; xAI is configured but only a fallback.
      assert {:ok, persisted} = ConfigStore.load_runtime_config(resolve_secrets: false)
      providers = Keyword.get(persisted.fermix_core, :providers, [])
      assert Keyword.get(Keyword.get(providers, :openai, []), :primary) == true
      refute Keyword.get(Keyword.get(providers, :xai, []), :primary) == true
    end
  end

  describe "Transcription form (M21)" do
    test "every backend shows a key field; Deepgram's key persists as a sentinel", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      html = view |> element("button[phx-value-tab=\"transcription\"]") |> render_click()

      # OpenAI (default) now shows its own key field (an override for the chat key),
      # under the shared `api_key` field name.
      assert html =~ "transcription_form[api_key]"
      assert html =~ "OpenAI API key"

      # Selecting Deepgram relabels the same key field.
      html =
        view
        |> form("form[phx-submit=\"save_transcription\"]",
          transcription_form: %{backend: "deepgram"}
        )
        |> render_change()

      assert html =~ "transcription_form[api_key]"
      assert html =~ "Deepgram API key"

      view
      |> form("form[phx-submit=\"save_transcription\"]",
        transcription_form: %{
          backend: "deepgram",
          model: "nova-3",
          api_key: "dg-live-test"
        }
      )
      |> render_submit()

      assert render(view) =~ "Transcription saved."

      transcription =
        :fermix_core
        |> Application.get_env(:transcription, [])
        |> then(&Keyword.take(&1, [:backend, :model, :deepgram_api_key]))

      assert Keyword.get(transcription, :backend) == "deepgram"
      assert Keyword.get(transcription, :model) == "nova-3"

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "[fermix_core.transcription]"
      assert contents =~ ~s(backend = "deepgram")
      # The key rode to the deepgram slot, secured to the keyring.
      assert contents =~ ~s(deepgram_api_key = "@keyring")
      # The plaintext key never reaches config.toml.
      refute contents =~ "dg-live-test"

      assert {:ok, "dg-live-test"} = FermixTestSupport.SecretWriterStub.get(:deepgram_api_key)
    end

    test "Dictation follows voice notes until a provider of its own is chosen", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")
      view |> element("button[phx-value-tab=\"transcription\"]") |> render_click()
      form = "form[phx-submit=\"save_transcription\"]"
      key = ~s(input[name="transcription_form[dictation_api_key]"])
      saved = fn -> File.read!(Path.join(tmp_home, "config.toml")) end

      assert has_element?(view, "option[selected]", "Same as voice notes")
      refute has_element?(view, key)

      # Voice notes' own provider needs no second key.
      view |> form(form, transcription_form: %{dictation_backend: "openai"}) |> render_change()
      refute has_element?(view, key)

      view |> form(form, transcription_form: %{dictation_backend: "deepgram"}) |> render_change()
      assert has_element?(view, key)

      view
      |> form(form,
        transcription_form: %{dictation_backend: "deepgram", dictation_api_key: "dg-dictation"}
      )
      |> render_submit()

      assert saved.() =~ ~s(dictation_backend = "deepgram")
      assert saved.() =~ ~s(\nbackend = "openai")
      refute saved.() =~ "dg-dictation"
      assert {:ok, "dg-dictation"} = FermixTestSupport.SecretWriterStub.get(:deepgram_api_key)

      view |> form(form, transcription_form: %{dictation_backend: ""}) |> render_submit()
      refute saved.() =~ "dictation_backend"
    end

    test "openai and xai each expose a transcription key field; xai stays modelless",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"transcription\"]") |> render_click()

      html =
        view
        |> form("form[phx-submit=\"save_transcription\"]", transcription_form: %{backend: "xai"})
        |> render_change()

      # SpaceXAI now takes its own key (the Grok OAuth token won't work for STT).
      assert html =~ "transcription_form[api_key]"
      assert html =~ "SpaceXAI API key"
      assert html =~ "OAuth won&#39;t work here"
      # xai is modelless — the model dropdown is hidden.
      refute html =~ ~r{<select[^>]*name="transcription_form\[model\]"}

      # OpenAI's field is optional — it can reuse the chat key.
      openai_html =
        view
        |> form("form[phx-submit=\"save_transcription\"]",
          transcription_form: %{backend: "openai"}
        )
        |> render_change()

      assert openai_html =~ "OpenAI API key"
      assert openai_html =~ "reuse your OpenAI chat key"
    end

    test "the SpaceXAI transcription key persists to its own slot", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"transcription\"]") |> render_click()

      view
      |> form("form[phx-submit=\"save_transcription\"]",
        transcription_form: %{backend: "xai", api_key: "xai-live-test"}
      )
      |> render_submit()

      assert render(view) =~ "Transcription saved."

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ ~s(backend = "xai")
      assert contents =~ ~s(xai_api_key = "@keyring")
      refute contents =~ "xai-live-test"

      assert {:ok, "xai-live-test"} =
               FermixTestSupport.SecretWriterStub.get(:transcription_xai_api_key)
    end

    test "the model field is a dropdown that swaps options on backend change", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      html = view |> element("button[phx-value-tab=\"transcription\"]") |> render_click()

      # OpenAI (default): a real <select> carrying its curated entries.
      assert html =~ ~r{<select[^>]*name="transcription_form\[model\]"}
      assert html =~ "gpt-4o-mini-transcribe"
      assert html =~ "whisper-1"

      # Switching backend swaps the options to Deepgram's models and drops the
      # OpenAI-only entries.
      html =
        view
        |> form("form[phx-submit=\"save_transcription\"]",
          transcription_form: %{backend: "deepgram"}
        )
        |> render_change()

      assert html =~ "nova-3"
      refute html =~ "whisper-1"
    end
  end

  describe "Transcription form — on-device backend (M21 2b)" do
    # A release is pinned, so the real installer would download; every test here
    # drives the UI, not the network, so default the seam to the fail-loud refusal
    # (tests that assert a different outcome override it). Setup does not offer
    # the backend in a shipped build, so these cases say so: they are about the
    # flow behind `local_offered`, and the cases below cover the shipped posture.
    setup do
      Application.put_env(:fermix_web, :local_installer, fn _opts ->
        {:error, :no_release_pinned}
      end)

      offer_local()
      :ok
    end

    test "the on-device option is modelless and installs on selection, refusing honestly",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"transcription\"]") |> render_click()

      html =
        view
        |> form("form[phx-submit=\"save_transcription\"]",
          transcription_form: %{backend: "local"}
        )
        |> render_change()

      assert html =~ "On-device"
      assert html =~ "no audio leaves the host"
      # Modelless like xai — the shared model dropdown is hidden.
      refute html =~ ~r{<select[^>]*name="transcription_form\[model\]"}
      # Neither half is installed on a fresh home, and the card says which.
      assert html =~ "the speech engine is missing"

      # Selecting it ran the installer, which refuses loud with no pinned release.
      assert render_async(view) =~ escaped(LocalSttInstaller.error_message(:no_release_pinned))
    end

    # Offered and disabled rather than hidden: the operator learns why, and a
    # disabled control cannot start an install that could only refuse.
    test "on a machine with no build the choice is disabled and says why", %{conn: conn} do
      Application.put_env(:fermix_web, :local_transcription_opts, releases: %{})

      {:ok, view, _html} = live(conn, "/setup")

      html = view |> element("button[phx-value-tab=\"transcription\"]") |> render_click()

      assert has_element?(
               view,
               ~s(input[name="transcription_form[backend]"][value="local"][disabled])
             )

      assert html =~ escaped(LocalSttInstaller.error_message(:no_release_pinned))
    end

    # The disabled control is presentation; the handlers are the boundary, so a
    # request no control can send is refused rather than installed or saved.
    test "on such a machine a hand-made request for the choice is refused", %{conn: conn} do
      Application.put_env(:fermix_web, :local_transcription_opts, releases: %{})
      owner = self()

      Application.put_env(:fermix_web, :local_installer, fn _opts ->
        send(owner, :install_started)
        :ok
      end)

      {:ok, view, _html} = live(conn, "/setup")
      view |> element("button[phx-value-tab=\"transcription\"]") |> render_click()

      render_change(view, "transcription_changed", %{
        "transcription_form" => %{"backend" => "local"}
      })

      render_async(view)
      refute_received :install_started
      refusal = LocalSttInstaller.error_message(:no_release_pinned)
      assert has_element?(view, ~s([role="alert"]), refusal)

      assert has_element?(
               view,
               ~s(input[name="transcription_form[backend]"][value="openai"][checked])
             )

      render_submit(view, "save_transcription", %{"transcription_form" => %{"backend" => "local"}})

      assert Keyword.get(Application.get_env(:fermix_core, :transcription, []), :backend) ==
               "openai"
    end

    test "an on-device choice already in force on such a machine names that, not an install",
         %{conn: conn} do
      Application.put_env(:fermix_web, :local_transcription_opts, releases: %{})
      offer_local(backend: "local")

      {:ok, view, _html} = live(conn, "/setup")

      html = view |> element("button[phx-value-tab=\"transcription\"]") |> render_click()

      assert html =~ escaped(LocalSttInstaller.error_message(:no_release_pinned))
      refute html =~ "the speech engine is missing"
    end

    # The install result belongs to the tab that started it. The Integrations
    # page once showed it too, under the notetaker card, where it read as the
    # notetaker's own failure.
    test "the Integrations page does not repeat the on-device install result", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"transcription\"]") |> render_click()

      view
      |> form("form[phx-submit=\"save_transcription\"]", transcription_form: %{backend: "local"})
      |> render_change()

      assert render_async(view) =~ escaped(LocalSttInstaller.error_message(:no_release_pinned))

      html = view |> element("button[phx-value-tab=\"plugins\"]") |> render_click()

      refute html =~ escaped(LocalSttInstaller.error_message(:no_release_pinned))
    end

    test "an unpinned model renders the model-pins copy verbatim", %{conn: conn} do
      Application.put_env(:fermix_web, :local_installer, fn _opts ->
        {:error, :model_pins_missing}
      end)

      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"transcription\"]") |> render_click()

      view
      |> form("form[phx-submit=\"save_transcription\"]", transcription_form: %{backend: "local"})
      |> render_change()

      assert render_async(view) =~ escaped(LocalModelStore.error_message(:model_pins_missing))
    end

    test "install progress is rendered as it arrives", %{conn: conn} do
      # Selection starts a real install; the progress path is driven directly so
      # the assertion does not race the installer's own outcome.
      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"transcription\"]") |> render_click()

      view
      |> form("form[phx-submit=\"save_transcription\"]", transcription_form: %{backend: "local"})
      |> render_change()

      render_async(view)
      send(view.pid, {:local_install_progress, {:model, :downloading}})

      assert render(view) =~ "Downloading the speech model…"
    end

    test "install shows transient progress, not a lingering installed line",
         %{conn: conn} do
      Application.put_env(:fermix_web, :local_installer, fn _opts -> :ok end)

      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"transcription\"]") |> render_click()

      html =
        view
        |> form("form[phx-submit=\"save_transcription\"]",
          transcription_form: %{backend: "local"}
        )
        |> render_change()

      # Progress shows while installing; the finished state is the card itself,
      # not a persistent success banner cluttering the page.
      assert html =~ "Installing on-device speech…"
      refute render_async(view) =~ "On-device speech is installed and ready."
    end

    test "saving the on-device backend persists it with no model key", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view |> element("button[phx-value-tab=\"transcription\"]") |> render_click()

      # Switch first, exactly as the browser does: the model <select> disappears
      # with the backend, so the submit carries no model at all.
      view
      |> form("form[phx-submit=\"save_transcription\"]", transcription_form: %{backend: "local"})
      |> render_change()

      render_async(view)

      view |> form("form[phx-submit=\"save_transcription\"]") |> render_submit()

      assert render(view) =~ "Transcription saved."

      transcription = Application.get_env(:fermix_core, :transcription, [])
      assert Keyword.get(transcription, :backend) == "local"
      # The on-device checkpoint is a ModelStore catalog entry, never a user menu,
      # so the shared `model` key is dropped rather than left OpenAI-shaped.
      refute Keyword.has_key?(transcription, :model)

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ ~s(backend = "local")
      refute contents =~ "gpt-4o-mini-transcribe"
    end
  end

  # The shipped posture: picking on-device speech downloads a model on the spot
  # and that flow is unproven, so nothing offers the choice.
  describe "Transcription form — on-device speech a shipped build does not offer" do
    test "neither picker lists it", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      html = view |> element("button[phx-value-tab=\"transcription\"]") |> render_click()

      refute html =~ ~s(value="local")
      refute has_element?(view, ~s(input[name="transcription_form[backend]"][value="local"]))

      open_meetings_config(view)

      refute has_element?(
               view,
               ~s(select[name="meetings_form[transcription_backend]"] option[value="local"])
             )
    end

    test "a hand-made request for it is refused in the reason's own words", %{conn: conn} do
      owner = self()

      Application.put_env(:fermix_web, :local_installer, fn _opts ->
        send(owner, :install_started)
        :ok
      end)

      {:ok, view, _html} = live(conn, "/setup")
      view |> element("button[phx-value-tab=\"transcription\"]") |> render_click()

      render_change(view, "transcription_changed", %{
        "transcription_form" => %{"backend" => "local"}
      })

      render_async(view)
      refute_received :install_started
      assert has_element?(view, ~s([role="alert"]), LocalTranscription.unoffered_message())

      render_submit(view, "save_transcription", %{"transcription_form" => %{"backend" => "local"}})

      assert Keyword.get(Application.get_env(:fermix_core, :transcription, []), :backend) ==
               "openai"
    end

    # A home that already selects it keeps transcribing on-device, so the pane
    # shows what is in force rather than a picker with nothing selected.
    test "a configuration already naming it shows it, disabled, with that reason", %{conn: conn} do
      Application.put_env(:fermix_core, :transcription, backend: "local", max_file_mb: 20)

      {:ok, view, _html} = live(conn, "/setup")

      html = view |> element("button[phx-value-tab=\"transcription\"]") |> render_click()

      assert has_element?(
               view,
               ~s(input[name="transcription_form[backend]"][value="local"][disabled][checked])
             )

      assert html =~ escaped(LocalTranscription.unoffered_message())
      refute html =~ "Parakeet on this machine"
    end
  end

  # The meetings config lives in a modal opened from the Plugins-tab card, not a
  # tab. Navigate there and open it, returning the rendered html.
  defp open_meetings_config(view) do
    view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()
    view |> element(~s|button[phx-click="open_meetings_config"]|) |> render_click()
  end

  # Puts the on-device backend back in setup's pickers, which a shipped build
  # does not do: `local_offered` is how its whole flow is walked before it ships.
  defp offer_local(transcription \\ []) do
    Application.put_env(
      :fermix_core,
      :transcription,
      Keyword.merge([backend: "openai", max_file_mb: 20, local_offered: true], transcription)
    )
  end

  # The meetings form as a browser submits it, with the transcription choice given.
  defp meetings_params(transcription_backend) do
    %{
      "meetings_form" => %{
        "enabled" => "false",
        "bot_name" => "Notes Bot",
        "announce" => "true",
        "announce_message" => "",
        "transcription_backend" => transcription_backend
      }
    }
  end

  # A dev_local meetbot binary makes `SidecarInstaller.installed?/0` true without
  # a download. This is the intermediate state — binary present, browser not — so
  # the Meet lane reads "Preparing browser" and sign-in stays gated.
  defp install_dev_local_binary(home) do
    {:ok, target} = FermixCore.Meetings.SidecarInstaller.target()
    dev_local = Path.join(home, "dev-local")
    binary = Path.join([dev_local, "meetbot_sidecar", "bin", target, "fermix-meetbot"])
    File.mkdir_p!(Path.dirname(binary))
    File.write!(binary, "#!/bin/sh\n")
    File.chmod!(binary, 0o755)
    Application.put_env(:fermix_core, :plugins, dev_local: dev_local)
  end

  # A dev_local binary plus its browser marker is the fully-provisioned notetaker:
  # the sign-in button is enabled and the Meet lane leaves "Not installed" and
  # "Preparing browser" behind. The binary-only in-between has its own tests.
  defp install_dev_local_meetbot(home) do
    install_dev_local_binary(home)
    :ok = FermixCore.Meetings.SidecarInstaller.mark_browser_installed()
  end

  # The page as it is served on an Always On server: Google Meet cannot run
  # there (the `:meet_here` seam, `Meetings.meet_here/0`'s answer on one).
  defp on_server do
    previous = Application.get_env(:fermix_web, :meet_here)
    on_exit(fn -> restore_env(:fermix_web, :meet_here, previous) end)
    Application.put_env(:fermix_web, :meet_here, fn -> {:error, :meet_unavailable_on_server} end)
  end

  describe "Meetings form (M21 phase 3)" do
    # A release is pinned, so enabling would download the meetbot binary; these
    # tests drive the UI, so default the seam to the fail-loud refusal (tests that
    # assert a different outcome override it).
    setup do
      Application.put_env(:fermix_web, :meetbot_installer, fn ->
        {:error, :no_pinned_release}
      end)

      :ok
    end

    test "the card carries the notetaker, consent, backend and Zoom fields", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      html = open_meetings_config(view)

      assert html =~ "Meeting Notetaker"
      assert html =~ "meetings_form[enabled]"
      assert html =~ "meetings_form[bot_name]"
      assert html =~ "meetings_form[announce]"
      assert html =~ "meetings_form[announce_message]"
      assert html =~ "meetings_form[transcription_backend]"
      assert html =~ "meetings_form[zoom_account_id]"
      assert html =~ "meetings_form[zoom_client_id]"
      assert html =~ "meetings_form[zoom_client_secret]"
      assert html =~ "meetings_form[zoom_ws_subscription_id]"

      # Blank = the Voice notes choice; every backend setup offers is listed.
      assert html =~ "Global default"
      refute html =~ ~s(value="local")

      for {name, _module} <- TranscriptionRegistry.backends(), name != :local do
        assert html =~ ~s(value="#{name}")
      end

      # Zoom scope honesty and the consent posture are stated in the panel.
      assert html =~ "RTMS reaches only meetings hosted by your Zoom account"
      assert html =~ "Blank uses the built-in consent line"

      # Bot sign-in is a real button. With no sidecar installed it is disabled and
      # the Meet lane reads "Not installed" — never a green "installed = ready".
      assert html =~ ~s(phx-click="meetbot_signin")
      assert html =~ "Sign the bot in"
      assert html =~ "Enable the notetaker above to install it"
      assert html =~ "Not installed"
      refute html =~ "Google Meet notetaker installed."
    end

    test "an installed-but-not-signed-in Meet lane shows Sign-in needed, not a green ready state",
         %{conn: conn} do
      home = System.get_env("FERMIX_HOME")
      install_dev_local_meetbot(home)

      {:ok, view, _html} = live(conn, "/setup")
      html = open_meetings_config(view)

      # The amber pill is the honest in-between state — installed is not ready.
      assert html =~ "Sign-in needed"
      assert html =~ "skips the waiting room"
      # The sign-in button is enabled (no disabled attribute on it) once installed.
      refute html =~ ~r/phx-click="meetbot_signin"[^>]*\sdisabled/
    end

    test "an installed-but-unsigned notetaker card wears the Sign-in needed pill, not Ready",
         %{conn: conn} do
      prev = Application.get_env(:fermix_core, :meetings)
      on_exit(fn -> restore_env(:fermix_core, :meetings, prev) end)
      Application.put_env(:fermix_core, :meetings, enabled: true)
      install_dev_local_meetbot(System.get_env("FERMIX_HOME"))

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      card = view |> element(~s|section[data-feature-name="meetings"]|) |> render()

      # `Meetings.ready?/0` is true here (enabled + installed), but the bot cannot
      # join until it signs in — the card must show the same amber state its own
      # Configure modal does, never a green Ready.
      assert card =~ "Sign-in needed"
      refute card =~ ">Ready<"
    end

    test "clicking sign-in runs the flow and flips the Meet lane to ready", %{conn: conn} do
      home = System.get_env("FERMIX_HOME")
      install_dev_local_meetbot(home)
      Application.put_env(:fermix_web, :meetbot_signin_runner, fn -> {:ok, :signed_in} end)

      {:ok, view, _html} = live(conn, "/setup")
      open_meetings_config(view)
      view |> element(~s|button[phx-click="meetbot_signin"]|) |> render_click()
      html = render_async(view)

      # Success shows as the readiness flipping and the button offering a re-sign,
      # not as a green "installed" claim.
      assert html =~ "Sign in again"
      refute html =~ "Sign-in needed"
    end

    test "a cancelled sign-in reports it honestly", %{conn: conn} do
      home = System.get_env("FERMIX_HOME")
      install_dev_local_meetbot(home)
      Application.put_env(:fermix_web, :meetbot_signin_runner, fn -> {:error, :cancelled} end)

      {:ok, view, _html} = live(conn, "/setup")
      open_meetings_config(view)
      view |> element(~s|button[phx-click="meetbot_signin"]|) |> render_click()
      html = render_async(view)

      assert html =~ "cancelled"
      # Still not signed in after a cancel.
      assert html =~ "Sign-in needed"
    end

    test "enabling refuses loud with the unpinned-release copy verbatim", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      open_meetings_config(view)

      view
      |> form("form[phx-submit=\"save_meetings\"]",
        meetings_form: %{enabled: "true", bot_name: "Fermix Notetaker"}
      )
      |> render_submit()

      assert render_async(view) =~ escaped(MeetbotInstaller.error_message(:no_pinned_release))
    end

    test "an installed binary without its browser shows Preparing browser and gates sign-in",
         %{conn: conn} do
      home = System.get_env("FERMIX_HOME")
      # The in-between state: the sidecar binary is present, its browser is not.
      install_dev_local_binary(home)

      {:ok, view, _html} = live(conn, "/setup")
      html = open_meetings_config(view)

      # Installed is not ready — the browser still has to come down first.
      assert html =~ "Preparing browser"
      refute html =~ "Sign-in needed"
      # Sign-in stays gated until the browser is present.
      assert html =~ ~r/phx-click="meetbot_signin"[^>]*\sdisabled/
    end

    test "a saved enable installs the notetaker then chains its browser install",
         %{conn: conn} do
      parent = self()
      Application.put_env(:fermix_web, :meetbot_installer, fn -> {:ok, "/tmp/fermix-meetbot"} end)

      Application.put_env(:fermix_web, :meetbot_browser_installer, fn ->
        send(parent, :meetbot_browser_ran)
        {:ok, :installed}
      end)

      {:ok, view, _html} = live(conn, "/setup")

      open_meetings_config(view)

      html =
        view
        |> form("form[phx-submit=\"save_meetings\"]", meetings_form: %{enabled: "true"})
        |> render_submit()

      # The binary downloads first, with transient progress only.
      assert html =~ "Downloading the meeting notetaker…"

      # The binary success chains straight into the browser install…
      final = render_async(view)
      assert_receive :meetbot_browser_ran
      # …and once both resolve, no persistent "installed" line lingers.
      refute final =~ "The meeting notetaker is installed."
      refute final =~ "Downloading the meeting notetaker…"
    end

    test "saving with the toggle off never runs the installer", %{conn: conn} do
      parent = self()

      Application.put_env(:fermix_web, :meetbot_installer, fn ->
        send(parent, :meetbot_install_ran)
        {:ok, "/tmp/fermix-meetbot"}
      end)

      {:ok, view, _html} = live(conn, "/setup")

      open_meetings_config(view)

      view
      |> form("form[phx-submit=\"save_meetings\"]", meetings_form: %{enabled: "false"})
      |> render_submit()

      assert render(view) =~ "Meetings saved."
      refute_received :meetbot_install_ran
    end

    # M97 D24: the server's own setup page. Google Meet cannot run on an
    # Always On server, so enabling meetings there downloads neither the
    # notetaker nor its browser, and Sign in opens no browser on a machine
    # with no screen: each says Google Meet's sentence instead.
    test "on an Always On server enabling meetings installs nothing and says why",
         %{conn: conn} do
      parent = self()
      on_server()

      Application.put_env(:fermix_web, :meetbot_installer, fn ->
        send(parent, :meetbot_install_ran)
        {:ok, "/tmp/fermix-meetbot"}
      end)

      browser_installer = Application.get_env(:fermix_web, :meetbot_browser_installer)
      on_exit(fn -> restore_env(:fermix_web, :meetbot_browser_installer, browser_installer) end)

      Application.put_env(:fermix_web, :meetbot_browser_installer, fn ->
        send(parent, :meetbot_browser_ran)
        {:ok, :installed}
      end)

      {:ok, view, _html} = live(conn, "/setup")
      open_meetings_config(view)

      view
      |> form("form[phx-submit=\"save_meetings\"]", meetings_form: %{enabled: "true"})
      |> render_submit()

      html = render(view)
      assert html =~ escaped(FermixCore.Meetings.meet_unavailable_sentence(false))
      refute_received :meetbot_install_ran
      refute_received :meetbot_browser_ran
    end

    test "on an Always On server Sign in opens no browser and says why", %{conn: conn} do
      parent = self()
      on_server()
      install_dev_local_meetbot(System.get_env("FERMIX_HOME"))

      Application.put_env(:fermix_web, :meetbot_signin_runner, fn ->
        send(parent, :meetbot_signin_ran)
        {:ok, :signed_in}
      end)

      {:ok, view, _html} = live(conn, "/setup")
      open_meetings_config(view)

      html = render_click(view, "meetbot_signin", %{})
      assert html =~ escaped(FermixCore.Meetings.meet_unavailable_sentence(false))
      refute_received :meetbot_signin_ran
    end

    # The meetings tools are seeded at boot from `Meetings.ready?/0`, so a save
    # that completes the Zoom credential set has no effect until a restart.
    test "completing the Zoom credentials offers the restart the tools need", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      open_meetings_config(view)

      html =
        view
        |> form("form[phx-submit=\"save_meetings\"]",
          meetings_form: %{
            enabled: "false",
            zoom_account_id: "acct-1",
            zoom_client_id: "client-1",
            zoom_client_secret: "zoom-live-test",
            zoom_ws_subscription_id: "sub-1"
          }
        )
        |> render_submit()

      assert html =~ "Meetings saved. Restart to apply."
      assert html =~ "Apply &amp; restart"
      assert html =~ ~s(phx-click="apply_restart")
    end

    test "a text-only change is live immediately and asks for no restart", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      open_meetings_config(view)

      html =
        view
        |> form("form[phx-submit=\"save_meetings\"]",
          meetings_form: %{
            enabled: "false",
            bot_name: "Notes Bot",
            announce_message: "Recording for the team."
          }
        )
        |> render_submit()

      assert html =~ "Meetings saved."
      # The restart signal is the flash clause, not the toggle's explanatory hint.
      refute html =~ "Meetings saved. Restart to apply"
    end

    test "on a machine with no on-device build, that transcription choice is disabled", %{
      conn: conn
    } do
      Application.put_env(:fermix_web, :local_transcription_opts, releases: %{})
      offer_local()

      {:ok, view, _html} = live(conn, "/setup")
      open_meetings_config(view)

      assert has_element?(
               view,
               ~s(select[name="meetings_form[transcription_backend]"] option[value="local"][disabled])
             )

      refute has_element?(
               view,
               ~s(select[name="meetings_form[transcription_backend]"] option[value="deepgram"][disabled])
             )
    end

    # A browser leaves a disabled selected option out of the submission, so an
    # absent transcription field is the operator not touching it, never a clear.
    test "a save without the transcription field keeps the choice in force", %{conn: conn} do
      Application.put_env(:fermix_core, :meetings, enabled: false, transcription_backend: "local")

      {:ok, view, _html} = live(conn, "/setup")
      open_meetings_config(view)

      render_submit(view, "save_meetings", %{
        "meetings_form" => %{
          "enabled" => "false",
          "bot_name" => "Notes Bot",
          "announce" => "true",
          "announce_message" => ""
        }
      })

      meetings = Application.get_env(:fermix_core, :meetings, [])
      assert Keyword.get(meetings, :bot_name) == "Notes Bot"
      assert Keyword.get(meetings, :transcription_backend) == "local"
    end

    test "on a machine with no build, a hand-made switch to on-device speech is refused", %{
      conn: conn
    } do
      Application.put_env(:fermix_web, :local_transcription_opts, releases: %{})
      offer_local()

      {:ok, view, _html} = live(conn, "/setup")
      open_meetings_config(view)

      render_submit(view, "save_meetings", meetings_params("local"))

      assert has_element?(
               view,
               ~s([role="alert"]),
               LocalSttInstaller.error_message(:no_release_pinned)
             )

      meetings = Application.get_env(:fermix_core, :meetings, [])
      refute Keyword.get(meetings, :bot_name) == "Notes Bot"
      refute Keyword.get(meetings, :transcription_backend) == "local"
    end

    # Only a change to it is refused: the rest of the form still saves around a
    # choice that is already in force.
    test "an on-device choice already in force passes through a save", %{conn: conn} do
      Application.put_env(:fermix_web, :local_transcription_opts, releases: %{})
      Application.put_env(:fermix_core, :meetings, enabled: false, transcription_backend: "local")

      {:ok, view, _html} = live(conn, "/setup")
      open_meetings_config(view)

      render_submit(view, "save_meetings", meetings_params("local"))

      meetings = Application.get_env(:fermix_core, :meetings, [])
      assert Keyword.get(meetings, :bot_name) == "Notes Bot"
      assert Keyword.get(meetings, :transcription_backend) == "local"
    end

    test "submitting persists the section and secures the Zoom secret", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      open_meetings_config(view)

      view
      |> form("form[phx-submit=\"save_meetings\"]",
        meetings_form: %{
          enabled: "false",
          bot_name: "Notes Bot",
          announce: "true",
          announce_message: "",
          transcription_backend: "deepgram",
          zoom_account_id: "acct-1",
          zoom_client_id: "client-1",
          zoom_client_secret: "zoom-live-test",
          zoom_ws_subscription_id: "sub-1"
        }
      )
      |> render_submit()

      # The Zoom credential set changed, so the save carries the restart signal.
      assert render(view) =~ "Meetings saved. Restart to apply."

      meetings = Application.get_env(:fermix_core, :meetings, [])
      assert Keyword.get(meetings, :bot_name) == "Notes Bot"
      assert Keyword.get(meetings, :announce) == true
      assert Keyword.get(meetings, :transcription_backend) == "deepgram"
      assert Keyword.get(meetings, :zoom_account_id) == "acct-1"

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "[fermix_core.meetings]"
      assert contents =~ ~s(bot_name = "Notes Bot")
      assert contents =~ ~s(zoom_client_secret = "@keyring")
      refute contents =~ "zoom-live-test"

      assert {:ok, "zoom-live-test"} =
               FermixTestSupport.SecretWriterStub.get(:meetings_zoom_client_secret)
    end

    test "an untouched secret field keeps the stored Zoom secret", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      open_meetings_config(view)

      view
      |> form("form[phx-submit=\"save_meetings\"]",
        meetings_form: %{enabled: "false", zoom_client_secret: "zoom-live-test"}
      )
      |> render_submit()

      html =
        view
        |> form("form[phx-submit=\"save_meetings\"]",
          meetings_form: %{enabled: "false", bot_name: "Notes Bot", zoom_client_secret: ""}
        )
        |> render_submit()

      assert html =~ "Already set"

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ ~s(zoom_client_secret = "@keyring")

      assert {:ok, "zoom-live-test"} =
               FermixTestSupport.SecretWriterStub.get(:meetings_zoom_client_secret)
    end
  end

  describe "Realtime form" do
    test "submitting persists voice companion settings", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      realtime_html =
        view
        |> element("button[phx-value-tab=\"realtime\"]")
        |> render_click()

      # The model, voice, and reasoning-effort dropdowns display their supported
      # values (model: mini at the top; voice: the curated list; effort: the
      # Realtime levels) — all sourced from the common Config lists.
      assert realtime_html =~ ~s(name="realtime_form[model]")
      assert realtime_html =~ ~s(name="realtime_form[voice]")
      assert realtime_html =~ ~s(name="realtime_form[reasoning_effort]")

      for value <-
            FermixCore.Realtime.Config.valid_models() ++
              FermixCore.Realtime.Config.valid_voices() ++
              FermixCore.Realtime.Config.valid_reasoning_efforts() do
        assert realtime_html =~ value
      end

      # One Model control spans both engines: every model of every engine, in
      # catalog order, each option naming the engine that model speaks through.
      # The engine is a property of the model, never a second control the
      # operator has to keep in agreement with the first.
      assert option_values(view, "model") == FermixCore.Realtime.Config.all_models()

      assert option_labels(view, "model") ==
               Enum.map(
                 FermixCore.Realtime.Config.valid_models("openai_realtime"),
                 &(&1 <> " · Realtime, integrated tools")
               ) ++
                 Enum.map(
                   FermixCore.Realtime.Config.valid_models("openai_live"),
                   &(&1 <> " · Live, with your Fermix agent")
                 ) ++
                 Enum.map(
                   FermixCore.Realtime.Config.valid_models("xai_realtime"),
                   &(&1 <> " · Grok, with your Fermix agent")
                 )

      view
      |> form("form[phx-submit=\"save_realtime\"]",
        realtime_form: %{
          enabled: "true",
          model: "gpt-realtime-2.1-mini",
          reasoning_effort: "high",
          voice: "cedar",
          max_session_minutes: "20",
          persist_transcripts: "true"
        }
      )
      |> render_submit()

      assert render(view) =~ "Voice saved."
      assert render(view) =~ "Apply &amp; restart"

      realtime = Application.get_env(:fermix_core, :realtime, [])
      assert Keyword.get(realtime, :enabled) == true
      assert Keyword.get(realtime, :engine) == "openai_realtime"
      assert Keyword.get(realtime, :model) == "gpt-realtime-2.1-mini"
      assert Keyword.get(realtime, :reasoning_effort) == "high"
      assert Keyword.get(realtime, :voice) == "cedar"
      assert Keyword.get(realtime, :max_session_minutes) == 20
      assert Keyword.get(realtime, :persist_transcripts) == true

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ ~s(engine = "openai_realtime")
      assert contents =~ ~s(model = "gpt-realtime-2.1-mini")
      assert contents =~ ~s(reasoning_effort = "high")
      assert contents =~ ~s(voice = "cedar")
      assert contents =~ "max_session_minutes = 20"
    end

    # The pane is scoped to the model the operator is LOOKING at, not to the one
    # last saved. Picking a Live model re-scopes the voices and withdraws the
    # Realtime-only reasoning effort on the spot — otherwise the only way to see
    # what Live offers is to save an engine whose surface the page cannot draw.
    test "choosing a Live model re-scopes the pane without saving", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view
      |> element("button[phx-value-tab=\"realtime\"]")
      |> render_click()

      config_path = Path.join(tmp_home, "config.toml")
      config_before = File.read(config_path)

      view
      |> form("form[phx-submit=\"save_realtime\"]", realtime_form: %{model: "gpt-live-1"})
      |> render_change()

      assert selected_options(view, "model") == ["gpt-live-1"]

      assert option_values(view, "voice") ==
               FermixCore.Realtime.Config.valid_voices("openai_live")

      assert length(option_values(view, "voice")) == 48
      refute render(view) =~ ~s(name="realtime_form[reasoning_effort]")

      # A re-scope is a re-render, not a save: nothing reaches app env or disk
      # until the operator presses Save.
      assert Application.get_env(:fermix_core, :realtime) == []
      assert File.read(config_path) == config_before
    end

    test "choosing a Realtime model restores its voices and reasoning effort", %{conn: conn} do
      # Establish the saved posture this case unwinds: Live, on a voice only
      # Live speaks. The module baseline is Realtime, so the case owns this.
      Application.put_env(:fermix_core, :realtime,
        engine: "openai_live",
        model: "gpt-live-1",
        voice: "beacon"
      )

      {:ok, view, _html} = live(conn, "/setup")

      live_html =
        view
        |> element("button[phx-value-tab=\"realtime\"]")
        |> render_click()

      refute live_html =~ ~s(name="realtime_form[reasoning_effort]")

      view
      |> form("form[phx-submit=\"save_realtime\"]", realtime_form: %{model: "gpt-realtime-2.1"})
      |> render_change()

      assert option_values(view, "voice") ==
               FermixCore.Realtime.Config.valid_voices("openai_realtime")

      # A Live-only voice has no Realtime counterpart, so the pane lands on the
      # voice both catalogs open with rather than on one the save would refuse.
      assert selected_options(view, "voice") == ["marin"]
      assert selected_options(view, "reasoning_effort") == ["low"]
    end

    # The model names the engine, so a Live pick carries the engine with it and
    # leaves no reasoning effort behind: a persisted pair the engine refuses is
    # a config.toml the next boot will not load.
    test "submitting a Live model persists its engine with Live's model and no effort", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      realtime_html =
        view
        |> element("button[phx-value-tab=\"realtime\"]")
        |> render_click()

      assert realtime_html =~ "gpt-live-1 · Live, with your Fermix agent"

      view
      |> form("form[phx-submit=\"save_realtime\"]",
        realtime_form: %{
          enabled: "true",
          model: "gpt-live-1",
          voice: "cedar"
        }
      )
      |> render_submit()

      assert render(view) =~ "Voice saved."

      realtime = Application.get_env(:fermix_core, :realtime, [])
      assert Keyword.get(realtime, :engine) == "openai_live"
      assert Keyword.get(realtime, :model) == "gpt-live-1"
      assert Keyword.get(realtime, :voice) == "cedar"
      refute Keyword.has_key?(realtime, :reasoning_effort)

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ ~s(engine = "openai_live")
      assert contents =~ ~s(model = "gpt-live-1")
      refute contents =~ "reasoning_effort"

      # The pane re-renders against the engine it just saved: Live's voices and
      # no reasoning effort control at all.
      live_html =
        view
        |> element("button[phx-value-tab=\"realtime\"]")
        |> render_click()

      refute live_html =~ ~s(name="realtime_form[reasoning_effort]")
      assert live_html =~ "beacon"
    end

    # M70 §06: Grok is a task engine on SpaceXAI, so picking it re-scopes the
    # voices, withdraws reasoning effort as Live does, and points the key field
    # at the SpaceXAI provider's slot.
    test "choosing the Grok model re-scopes the pane to Grok without saving", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      openai_html =
        view
        |> element("button[phx-value-tab=\"realtime\"]")
        |> render_click()

      assert openai_html =~ "OpenAI API key for voice"

      grok_html =
        view
        |> form("form[phx-submit=\"save_realtime\"]", realtime_form: %{model: "grok-voice-3.0"})
        |> render_change()

      assert selected_options(view, "model") == ["grok-voice-3.0"]
      assert option_values(view, "voice") == ~w(eve ara rex sal leo)
      assert selected_options(view, "voice") == ["eve"]
      refute grok_html =~ ~s(name="realtime_form[reasoning_effort]")
      assert grok_html =~ "SpaceXAI API key for Grok voice"
      refute grok_html =~ "OpenAI API key for voice"
      assert Application.get_env(:fermix_core, :realtime) == []
    end

    # A field's hint is one short line: anything longer runs out of the
    # pane, so the explanation sits behind the label's info icon.
    test "the voice pane's explanations sit behind info icons, not under the fields", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view
      |> element("button[phx-value-tab=\"realtime\"]")
      |> render_click()

      grok_html =
        view
        |> form("form[phx-submit=\"save_realtime\"]", realtime_form: %{model: "grok-voice-3.0"})
        |> render_change()

      assert has_element?(view, ~s(span.tooltip[data-tip*="bill by the minute"]))
      assert has_element?(view, ~s(span.tooltip[data-tip*="SpaceXAI sign-in does not"]))

      hints =
        grok_html
        |> Floki.parse_fragment!()
        |> Floki.find("form[phx-submit=\"save_realtime\"] span.label.text-xs")
        |> Enum.map(&Floki.text/1)

      assert hints != []
      assert Enum.all?(hints, &(String.length(String.trim(&1)) <= 48))
    end

    test "submitting the Grok model persists SpaceXAI's engine and stores the key in its slot", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view
      |> element("button[phx-value-tab=\"realtime\"]")
      |> render_click()

      view
      |> form("form[phx-submit=\"save_realtime\"]", realtime_form: %{model: "grok-voice-3.0"})
      |> render_change()

      view
      |> form("form[phx-submit=\"save_realtime\"]",
        realtime_form: %{
          enabled: "true",
          model: "grok-voice-3.0",
          voice: "rex",
          api_key: "xai-voice-key"
        }
      )
      |> render_submit()

      assert render(view) =~ "Voice saved."

      realtime = Application.get_env(:fermix_core, :realtime, [])
      assert Keyword.get(realtime, :provider) == "xai"
      assert Keyword.get(realtime, :engine) == "xai_realtime"
      assert Keyword.get(realtime, :model) == "grok-voice-3.0"
      assert Keyword.get(realtime, :voice) == "rex"
      assert Keyword.get(realtime, :screen_share) == true
      refute Keyword.has_key?(realtime, :reasoning_effort)

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ ~s(engine = "xai_realtime")
      assert contents =~ "[fermix_core.providers.xai]"
      refute contents =~ "[fermix_core.providers.openai]"
      refute contents =~ "xai-voice-key"

      assert {:ok, "xai-voice-key"} = FermixTestSupport.SecretWriterStub.get(:xai_api_key)

      # A voice key never makes its provider the primary chat provider.
      xai = :fermix_core |> Application.get_env(:providers, []) |> Keyword.get(:xai, [])
      refute Keyword.get(xai, :primary) == true
    end
  end

  # The phone channel's facts, scripted per case: each answer is one reply, or a
  # list replied in order with the last one repeated, or a function of the call's
  # arguments. Every call is told to the case, so it can assert what ran.
  defmodule PhoneProviderStub do
    @moduledoc false

    def status(opts), do: take(opts, :status, [])
    def pair_start(opts), do: take(opts, :start, [])
    def pair_get(session, opts), do: take(opts, :get, [session])
    def pair_decide(session, approved, opts), do: take(opts, :decide, [session, approved])
    def pair_cancel(session, opts), do: take(opts, :cancel, [session])
    def devices_list(opts), do: take(opts, :devices, [])
    def devices_revoke(device, opts), do: take(opts, :revoke, [device])

    defp take(opts, call, args) do
      send(Keyword.fetch!(opts, :test_pid), {:phone_call, call, args})

      Agent.get_and_update(Keyword.fetch!(opts, :script), fn answers ->
        case Map.fetch!(answers, call) do
          [next | rest] when rest != [] -> {next, Map.put(answers, call, rest)}
          [last] -> {last, answers}
          answer when is_function(answer, 1) -> {answer.(args), answers}
          answer -> {answer, answers}
        end
      end)
    end
  end

  # Every case's default: a case that shows the Phone card without `put_phone/2`
  # fails loudly here rather than reaching the phone channel this VM runs.
  defmodule UnstubbedPhoneProvider do
    @moduledoc false

    def status(_opts), do: raise("the Phone card was shown without put_phone/2")
    def pair_start(_opts), do: raise("the Phone card was shown without put_phone/2")
    def pair_get(_session, _opts), do: raise("the Phone card was shown without put_phone/2")
    def pair_decide(_s, _a, _opts), do: raise("the Phone card was shown without put_phone/2")
    def pair_cancel(_session, _opts), do: raise("the Phone card was shown without put_phone/2")
    def devices_list(_opts), do: raise("the Phone card was shown without put_phone/2")
    def devices_revoke(_device, _opts), do: raise("the Phone card was shown without put_phone/2")
  end

  setup do
    previous = Application.get_env(:fermix_web, :phone)
    Application.put_env(:fermix_web, :phone, mobile: [provider: UnstubbedPhoneProvider])
    on_exit(fn -> restore_env(:fermix_web, :phone, previous) end)
  end

  @phone_link "fermix://pair?v=2&k=c2VjcmV0LXBhaXJpbmc&h=192.0.2.10:4031"
  @phone_session "5b0c7d2e-8f41-4a6b-9c3d-2e7f1a8b4c60"
  @phone_device "3f4a1a55-69a0-4f8a-9132-17d6ac728f84"

  defp phone_status(fields \\ []) do
    Map.merge(
      %{
        enabled: true,
        started: true,
        refused: false,
        refusal: nil,
        hold: nil,
        listener: %{status: :ready, reason: nil, port: 4031, bind: "0.0.0.0", candidates: []},
        mdns: :disabled,
        tailnet: %{detected: false, candidates: []},
        identity: %{present: true, fingerprint: "3f9a 1c2e"},
        apns: %{enabled: false, credentials: :missing, delivery: :down, reason: nil},
        remote: %{state: :off},
        paired_devices: 0,
        protocol_version: 1,
        pairing: nil
      },
      Map.new(fields)
    )
  end

  defp phone_session(state, fields \\ []) do
    Map.merge(
      %{
        session_id: @phone_session,
        state: state,
        ttl_ms: 112_000,
        request: nil,
        outcome: nil,
        failure: nil
      },
      Map.new(fields)
    )
  end

  defp phone_request do
    %{
      device_name: "Sam's phone",
      model: "Google Pixel 9 Pro",
      platform: "android",
      app_version: "1.0.0",
      sas: "481062",
      build_role: :release,
      boot_state: %{verified: true, locked: true},
      attestation: :verified
    }
  end

  defp phone_device do
    %{
      device_id: @phone_device,
      name: "Sam's phone",
      model: "Google Pixel 9 Pro",
      kind: :phone,
      platform: "android",
      signer_role: :release,
      boot_state: %{verified: true, locked: true},
      push_registered: false,
      created_at: "2026-09-26T12:01:05Z",
      last_seen: nil
    }
  end

  # The Phone card's seams for one case: the scripted provider, settings writes
  # whose live switch is `switch`, and a scheduler that hands every later read to
  # the case instead of a clock.
  defp put_phone(script, switch \\ fn _on -> :ok end) do
    answers =
      Map.merge(
        %{
          status: {:ok, phone_status()},
          start: {:ok, %{session: phone_session(:awaiting_scan), uri: @phone_link}},
          get: {:ok, phone_session(:awaiting_scan)},
          decide: {:ok, phone_session(:approved, request: phone_request())},
          cancel: {:ok, phone_session(:cancelled, outcome: %{reason: :cancelled})},
          devices: {:ok, []},
          revoke: fn [device] -> {:ok, %{device_id: device}} end
        },
        script
      )

    {:ok, agent} = Agent.start_link(fn -> answers end)
    test_pid = self()
    previous = Application.get_env(:fermix_web, :phone)
    on_exit(fn -> restore_env(:fermix_web, :phone, previous) end)

    Application.put_env(:fermix_web, :phone,
      mobile: [provider: PhoneProviderStub, script: agent, test_pid: test_pid],
      settings: [mobile_switch: switch, mobile_reach_switch: fn _on -> :ok end],
      schedule: fn message, wait_ms -> send(test_pid, {:phone_scheduled, message, wait_ms}) end
    )

    agent
  end

  defp phone_card(conn) do
    {:ok, view, _html} = live(conn, "/setup?tab=channels")

    view
    |> element(~s(button[phx-click="select_channel"][phx-value-channel="mobile"]))
    |> render_click()

    view
  end

  defp open_pairing(view),
    do: view |> element(~s(#phone-panel button[phx-value-intent="pair"])) |> render_click()

  # Drops the calls the case has already seen, so the next assertion is about
  # what runs after this point. Bounded: a case makes a few dozen calls at most.
  defp flush_phone_calls(left \\ 200)
  defp flush_phone_calls(0), do: flunk("more phone calls than a case makes")

  defp flush_phone_calls(left) do
    receive do
      {:phone_call, _call, _args} -> flush_phone_calls(left - 1)
    after
      0 -> :ok
    end
  end

  # The next read the page scheduled, delivered now.
  defp deliver_read(view) do
    assert_receive {:phone_scheduled, message, _wait_ms}
    send(view.pid, message)
    render(view)
  end

  describe "the Phone card" do
    setup %{conn: conn} do
      {:ok, conn: authorize_setup(conn)}
    end

    test "is a channel card that reads the phone channel only once it is shown", %{conn: conn} do
      put_phone(%{})
      {:ok, view, html} = live(conn, "/setup?tab=channels")

      assert html =~ ~s(phx-value-channel="mobile")
      refute_received {:phone_call, _call, _args}

      html =
        view
        |> element(~s(button[phx-click="select_channel"][phx-value-channel="mobile"]))
        |> render_click()

      assert_received {:phone_call, :status, []}
      assert html =~ "No phone paired"
      assert html =~ "Pair a phone…"
      refute html =~ ~s(phx-submit="save_channels")
    end

    test "pairs a phone: the code, the six digits, the decision, the phone listed", %{conn: conn} do
      agent = put_phone(%{})
      view = phone_card(conn)
      html = open_pairing(view)

      assert_received {:phone_call, :start, []}
      assert html =~ "On your Android phone, open Fermix and scan this code."
      assert html =~ ~s(aria-label="Pairing code for your phone")
      assert html =~ "Expires in 1:52"
      refute html =~ "fermix://pair"

      Agent.update(agent, fn answers ->
        %{
          answers
          | get:
              {:ok, phone_session(:awaiting_decision, ttl_ms: 60_000, request: phone_request())}
        }
      end)

      html = deliver_read(view)
      assert_received {:phone_call, :get, [@phone_session]}
      assert html =~ "Sam&#39;s phone wants to pair"
      assert html =~ "481 062"
      assert html =~ "Approve only if the phone shows the same six digits."
      assert html =~ "Secure hardware, locked bootloader, official Fermix build."

      Agent.update(agent, fn answers ->
        %{
          answers
          | status: {:ok, phone_status(paired_devices: 1)},
            devices: {:ok, [phone_device()]}
        }
      end)

      html =
        view
        |> form("#phone-dialog form[phx-submit=phone_decide]")
        |> render_submit(%{"approved" => "true"})

      assert_received {:phone_call, :decide, [@phone_session, true]}
      assert html =~ "Paired with Sam&#39;s phone."

      html =
        view |> element(~s(#phone-dialog button[phx-value-intent="phones"])) |> render_click()

      assert html =~ "Google Pixel 9 Pro · Not seen yet"
      assert html =~ "Pair another phone"
    end

    test "the link is shown only when asked for, and never as an event's value", %{conn: conn} do
      put_phone(%{})
      view = phone_card(conn)
      open_pairing(view)

      html = view |> element(~s(button[phx-click="phone_show_link"])) |> render_click()

      assert html =~ "Pairing link"
      assert html =~ "fermix://pair?v=2&amp;k=c2VjcmV0LXBhaXJpbmc"
      assert html =~ ~s(phx-hook="CopyText")
      refute html =~ ~r/phx-value-[a-z-]+="fermix:/
      refute html =~ ~r/id="[^"]*fermix:/
    end

    test "the page's state never prints the link, as its crash report would", %{conn: conn} do
      put_phone(%{})
      view = phone_card(conn)
      open_pairing(view)

      state = :sys.get_state(view.pid)
      report = LiveViewChannel.format_status(:terminate, [%{}, state])
      printed = inspect(report, limit: :infinity, printable_limit: :infinity)

      refute printed =~ "c2VjcmV0LXBhaXJpbmc"
      # The report did print the step that holds the link.
      assert printed =~ "#PairingLink<withheld>"
    end

    test "a channel that is off is turned on, then pairs in the same step", %{conn: conn} do
      off = phone_status(enabled: false, started: false)
      parent = self()

      agent =
        put_phone(%{status: {:ok, off}}, fn on ->
          send(parent, {:phone_switch, on})
          :ok
        end)

      view = phone_card(conn)
      html = open_pairing(view)

      assert html =~ "Lets a paired phone chat with this Fermix."
      assert html =~ ~s(phx-click="phone_turn_on")
      refute_received {:phone_call, :start, []}

      Agent.update(agent, &%{&1 | status: {:ok, phone_status()}})
      html = view |> element(~s(button[phx-click="phone_turn_on"])) |> render_click()

      assert_received {:phone_switch, true}
      assert_received {:phone_call, :start, []}
      assert html =~ "On your Android phone, open Fermix and scan this code."
    end

    test "a channel that is on but not running offers the setup's own Restart", %{conn: conn} do
      put_phone(%{status: {:ok, phone_status(started: false)}})
      view = phone_card(conn)
      html = open_pairing(view)

      assert html =~ "Fermix stops and starts again."

      assert has_element?(
               view,
               ~s(#phone-dialog button[phx-click="apply_restart"]),
               "Restart Fermix"
             )

      refute_received {:phone_call, :start, []}
    end

    # A boot whose setup was not finished holds the phone channel, and a
    # restart before setup is finished holds it again: no Restart is offered,
    # the window is asked for, and the daemon's refusal says what it waits for.
    test "a channel held until setup is finished offers no Restart and says so", %{conn: conn} do
      put_phone(%{
        status: {:ok, phone_status(started: false, hold: :setup)},
        start: {:error, :mobile_waiting_for_setup}
      })

      view = phone_card(conn)
      assert render(view) =~ "Starts once setup is finished"

      html = open_pairing(view)

      assert_received {:phone_call, :start, []}
      assert html =~ "The phone channel starts once setup is finished."
      refute has_element?(view, ~s(#phone-dialog button[phx-click="apply_restart"]))
    end

    test "Cancel closes the window, and a read for the closed dialog is dropped", %{conn: conn} do
      put_phone(%{})
      view = phone_card(conn)
      open_pairing(view)
      assert_receive {:phone_scheduled, stale_read, _wait_ms}

      html =
        view
        |> element(~s(#phone-dialog button[phx-click="phone_close"]), "Cancel")
        |> render_click()

      assert_received {:phone_call, :cancel, [@phone_session]}
      refute html =~ ~s(id="phone-dialog")

      send(view.pid, stale_read)
      render(view)
      refute_received {:phone_call, :get, _args}
    end

    test "the page cancels the window it shows when it goes away", %{conn: conn} do
      put_phone(%{})
      view = phone_card(conn)
      open_pairing(view)
      ref = Process.monitor(view.pid)
      # The case is linked to the page it stops, as a browser's socket is.
      Process.flag(:trap_exit, true)

      GenServer.stop(view.pid, {:shutdown, :closed})

      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
      assert_received {:phone_call, :cancel, [@phone_session]}
    end

    test "a window open elsewhere with a phone waiting is resumed here", %{conn: conn} do
      waiting = %{session_id: "s-elsewhere", state: :awaiting_decision}

      put_phone(%{
        start: {:error, :pairing_active},
        status: [{:ok, phone_status()}, {:ok, phone_status(pairing: waiting)}],
        get:
          {:ok,
           phone_session(:awaiting_decision, session_id: "s-elsewhere", request: phone_request())}
      })

      view = phone_card(conn)
      html = open_pairing(view)

      assert_received {:phone_call, :get, ["s-elsewhere"]}
      assert html =~ "Sam&#39;s phone wants to pair"
    end

    test "a code open elsewhere is started over", %{conn: conn} do
      scanning = %{session_id: "s-elsewhere", state: :awaiting_scan}

      put_phone(%{
        start: [
          {:error, :pairing_active},
          {:ok, %{session: phone_session(:awaiting_scan), uri: @phone_link}}
        ],
        status: [
          {:ok, phone_status()},
          {:ok, phone_status()},
          {:ok, phone_status(pairing: scanning)},
          {:ok, phone_status()}
        ]
      })

      view = phone_card(conn)
      html = open_pairing(view)
      assert html =~ "A pairing code is already open somewhere else."

      html = view |> element(~s(button[phx-click="phone_start_over"])) |> render_click()
      assert_received {:phone_call, :cancel, ["s-elsewhere"]}
      assert html =~ "On your Android phone, open Fermix and scan this code."
    end

    test "an expired code says how long codes last", %{conn: conn} do
      agent = put_phone(%{})
      view = phone_card(conn)
      open_pairing(view)

      expired = phone_session(:expired, ttl_ms: nil, outcome: %{reason: :timeout})
      Agent.update(agent, &%{&1 | get: {:ok, expired}})

      assert deliver_read(view) =~ "The code expired. Pairing codes last two minutes."
      assert render(view) =~ "Pair again"
    end

    test "Forget asks in the phone's row, then forgets it", %{conn: conn} do
      agent =
        put_phone(%{
          status: {:ok, phone_status(paired_devices: 1)},
          devices: {:ok, [phone_device()]}
        })

      view = phone_card(conn)
      html = view |> element(~s(#phone-panel button[phx-value-intent="phones"])) |> render_click()
      assert html =~ "Sam&#39;s phone"

      html = view |> element(~s(button[phx-click="phone_forget_ask"])) |> render_click()
      assert html =~ "Forget this phone"
      refute_received {:phone_call, :revoke, _args}

      Agent.update(agent, &%{&1 | status: {:ok, phone_status()}, devices: {:ok, []}})
      html = view |> element(~s(button[phx-click="phone_forget"])) |> render_click()

      assert_received {:phone_call, :revoke, [@phone_device]}
      refute html =~ "Forget this phone"
      assert html =~ "Pair a phone…"
    end

    test "a refused forget stays under that phone, in the daemon's words", %{conn: conn} do
      put_phone(%{
        status: {:ok, phone_status(paired_devices: 1)},
        devices: {:ok, [phone_device()]},
        revoke: {:error, :device_not_found}
      })

      view = phone_card(conn)
      view |> element(~s(#phone-panel button[phx-value-intent="phones"])) |> render_click()
      view |> element(~s(button[phx-click="phone_forget_ask"])) |> render_click()
      html = view |> element(~s(button[phx-click="phone_forget"])) |> render_click()

      assert html =~ "No paired phone has that id."
    end

    test "Deny ends the window and says so", %{conn: conn} do
      agent = put_phone(%{})
      view = phone_card(conn)
      open_pairing(view)

      waiting = phone_session(:awaiting_decision, ttl_ms: 60_000, request: phone_request())
      Agent.update(agent, &%{&1 | get: {:ok, waiting}})
      deliver_read(view)

      denied = phone_session(:denied, ttl_ms: nil, outcome: %{reason: :denied})
      Agent.update(agent, &%{&1 | decide: {:ok, denied}})

      html =
        view
        |> form("#phone-dialog form[phx-submit=phone_decide]")
        |> render_submit(%{"approved" => "false"})

      assert_received {:phone_call, :decide, [@phone_session, false]}
      assert html =~ "You denied this phone."
    end

    test "no decision or forget is taken that the dialog did not ask for", %{conn: conn} do
      agent = put_phone(%{})
      view = phone_card(conn)
      open_pairing(view)

      # Scan is showing, not Compare: a decision sent anyway is not taken.
      render_click(view, "phone_decide", %{"approved" => "true"})
      refute_received {:phone_call, :decide, _args}

      Agent.update(agent, fn answers ->
        %{
          answers
          | status: {:ok, phone_status(paired_devices: 1)},
            devices: {:ok, [phone_device()]}
        }
      end)

      view
      |> element(~s(#phone-dialog button[phx-click="phone_close"]), "Cancel")
      |> render_click()

      view |> element(~s(#phone-panel button[phx-value-intent="phones"])) |> render_click()

      # Forget… was not pressed first: the second press alone forgets nothing.
      render_click(view, "phone_forget", %{"device" => @phone_device})
      refute_received {:phone_call, :revoke, _args}
    end

    test "a window that never ends is given up after 150 reads, and cancelled", %{conn: conn} do
      put_phone(%{})
      view = phone_card(conn)
      open_pairing(view)

      for _read <- 1..150, do: deliver_read(view)
      refute_received {:phone_call, :cancel, _args}

      html = deliver_read(view)
      assert_received {:phone_call, :cancel, [@phone_session]}
      assert html =~ "Fermix answered a pairing code this app cannot show."
    end

    @tag :capture_log
    test "a channel status that cannot be read ends the dialog in the daemon's words", %{
      conn: conn
    } do
      put_phone(%{status: [{:ok, phone_status()}, {:error, :mobile_surface_refused_by_test}]})
      view = phone_card(conn)
      html = open_pairing(view)

      assert html =~ ManagementProtocol.error_messages().unavailable
      refute_received {:phone_call, :start, []}
    end

    test "a switch the channel did not follow stays on Turn on, in the daemon's words", %{
      conn: conn
    } do
      sentence = "The phone channel is on but could not start. See the daemon log."
      off = phone_status(enabled: false, started: false)
      put_phone(%{status: {:ok, off}}, fn _on -> {:error, sentence} end)

      view = phone_card(conn)
      open_pairing(view)
      html = view |> element(~s(button[phx-click="phone_turn_on"])) |> render_click()

      assert html =~ sentence
      refute_received {:phone_call, :start, []}
    end

    @tag :capture_log
    test "the reach line backs off while the status is refused, then follows again", %{
      conn: conn
    } do
      ready = %{state: :ready, connected: true, endpoint_id: nil, relay: nil, failure: nil}
      up = {:ok, phone_status(paired_devices: 1, remote: ready)}
      refused = {:error, :status_refused_by_test}

      put_phone(%{status: [up, up, refused, refused, up], devices: {:ok, [phone_device()]}})
      view = phone_card(conn)
      view |> element(~s(#phone-panel button[phx-value-intent="phones"])) |> render_click()

      for expected <- [1_000, 2_000, 4_000] do
        assert_receive {:phone_scheduled, {:phone_reach, _gen} = tick, ^expected}
        send(view.pid, tick)
        render(view)
      end

      assert_receive {:phone_scheduled, {:phone_reach, _gen}, 1_000}
      assert render(view) =~ "Connected to Fermix&#39;s relays."
    end

    test "the switch in the panel turns the phone channel on at once", %{conn: conn} do
      parent = self()

      put_phone(%{status: {:ok, phone_status(enabled: false, started: false)}}, fn on ->
        send(parent, {:phone_switch, on})
        :ok
      end)

      view = phone_card(conn)

      view
      |> element(~s(#phone-panel input[phx-value-key="mobile_enabled"]))
      |> render_click()

      assert_received {:phone_switch, true}
    end

    test "the Phones step's rows: the Advanced fold, a whole-number port and a key outside it",
         %{conn: conn} do
      put_phone(%{
        status: {:ok, phone_status(paired_devices: 1)},
        devices: {:ok, [phone_device()]}
      })

      view = phone_card(conn)
      html = view |> element(~s(#phone-panel button[phx-value-intent="phones"])) |> render_click()
      refute html =~ ~s(id="phone-row-mobile_port")

      html = view |> element(~s(button[phx-click="phone_advanced"])) |> render_click()
      assert html =~ ~s(id="phone-row-mobile_port")

      html = render_click(view, "phone_setting", %{"key" => "mobile_port", "value" => "40x1"})
      assert html =~ "Enter a whole number."

      html = render_click(view, "phone_setting", %{"key" => "telegram_bot_token", "value" => "x"})
      assert html =~ "That setting is not part of the phone channel."

      render_click(view, "phone_setting", %{"key" => "mobile_port", "value" => "4040"})
      assert {:ok, %{"rows" => rows}} = ManagementSettings.get("channels.mobile")
      assert Enum.find(rows, &(&1["key"] == "mobile_port"))["value"] == 4040
      # The port is read when the channel starts, so the page owes a restart.
      assert :sys.get_state(view.pid).socket.assigns.restart_pending?
    end

    test "turning Reach from anywhere on follows its line again", %{conn: conn} do
      agent =
        put_phone(%{
          status: {:ok, phone_status(paired_devices: 1, remote: %{state: :off})},
          devices: {:ok, [phone_device()]}
        })

      Application.put_env(
        :fermix_channels,
        :mobile,
        Keyword.put(Application.get_env(:fermix_channels, :mobile), :iroh, false)
      )

      view = phone_card(conn)
      view |> element(~s(#phone-panel button[phx-value-intent="phones"])) |> render_click()
      refute_received {:phone_scheduled, {:phone_reach, _gen}, _wait_ms}

      starting = %{state: :starting, connected: false, endpoint_id: nil, relay: nil, failure: nil}

      Agent.update(
        agent,
        &%{&1 | status: {:ok, phone_status(paired_devices: 1, remote: starting)}}
      )

      html =
        view
        |> element(~s(#phone-dialog input[phx-value-key="mobile_iroh"]))
        |> render_click()

      assert html =~ "Starting…"
      assert_receive {:phone_scheduled, {:phone_reach, _gen}, 1_000}
    end

    test "the reach line says whether this computer reaches Fermix's relays", %{conn: conn} do
      ready = %{state: :ready, connected: true, endpoint_id: nil, relay: nil, failure: nil}

      put_phone(%{
        status: {:ok, phone_status(paired_devices: 1, remote: ready)},
        devices: {:ok, [phone_device()]}
      })

      view = phone_card(conn)
      html = view |> element(~s(#phone-panel button[phx-value-intent="phones"])) |> render_click()

      assert html =~ "Reach from anywhere"
      assert html =~ "Connected to Fermix&#39;s relays."

      # A rail that is up can lose its relay, so the line is followed.
      flush_phone_calls()
      deliver_read(view)
      assert_received {:phone_call, :status, []}
    end
  end

  describe "channel cards" do
    test "renders a selectable card per channel with status", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/setup?tab=channels")

      for title <- ["Telegram", "WhatsApp", "Discord", "Slack", "Signal", "ACP"] do
        assert html =~ title
      end

      assert html =~ ~s(phx-click="select_channel")
      assert html =~ "Not configured"
    end

    test "selecting a channel loads its fields into the form", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup?tab=channels")

      html =
        view
        |> element(~s(button[phx-click="select_channel"][phx-value-channel="whatsapp"]))
        |> render_click()

      assert html =~ ~s(name="channels_form[whatsapp_access_token]")
      refute html =~ ~s(name="channels_form[telegram_bot_token]")
    end

    test "the acp channel renders a single enable toggle and saves it", %{conn: conn} do
      acp = Application.fetch_env(:fermix_channels, :acp)
      on_exit(fn -> restore_env(:fermix_channels, :acp, acp) end)
      Application.put_env(:fermix_channels, :acp, enabled: false)

      {:ok, view, _html} = live(conn, "/setup?tab=channels")

      html =
        view
        |> element(~s(button[phx-click="select_channel"][phx-value-channel="acp"]))
        |> render_click()

      assert html =~ ~s(name="channels_form[acp_enabled]")
      refute html =~ ~s(name="channels_form[telegram_bot_token]")

      html =
        view
        |> form("form[phx-submit=\"save_channels\"]", channels_form: %{acp_enabled: "true"})
        |> render_submit()

      assert html =~ "Channels saved."
      assert Keyword.get(Application.get_env(:fermix_channels, :acp, []), :enabled) == true
    end

    # M75: Slack takes events by webhook or over Socket Mode, each with its own
    # credential beside the bot token, and the card offers both.
    test "the slack card chooses how events arrive and takes the app-level token", %{
      conn: conn
    } do
      slack = Application.fetch_env(:fermix_channels, :slack)
      on_exit(fn -> restore_env(:fermix_channels, :slack, slack) end)
      Application.put_env(:fermix_channels, :slack, enabled: false, mode: :webhook)

      {:ok, view, _html} = live(conn, "/setup?tab=channels")

      html =
        view
        |> element(~s(button[phx-click="select_channel"][phx-value-channel="slack"]))
        |> render_click()

      assert html =~ ~s(name="channels_form[slack_mode]")
      assert html =~ ~r/<option value="socket"[^>]*>\s*Socket Mode, with no public address\s*</
      assert html =~ ~s(name="channels_form[slack_app_token]")
      assert html =~ ~s(name="channels_form[slack_signing_secret]")

      html =
        view
        |> form("form[phx-submit=\"save_channels\"]", channels_form: %{slack_mode: "socket"})
        |> render_submit()

      assert html =~ "Channels saved."
      saved = Application.get_env(:fermix_channels, :slack, [])
      assert Keyword.get(saved, :mode) == :socket
      # Choosing the way is a setting; only the switch or a credential turns it on.
      assert Keyword.get(saved, :enabled) == false
    end

    # The phone channel's card pairs and switches through the management calls
    # (M51 web setup pairing); it has no token form, and nothing of its push
    # settings, the APNs key least of all, is ever drawn.
    test "the Phone card has no token form and never draws the push settings", %{conn: conn} do
      put_phone(%{})

      Application.put_env(:fermix_channels, :mobile,
        enabled: true,
        mode: :listener,
        port: 4031,
        push: [
          enabled: true,
          team_id: "ABCDE12345",
          key_id: "KEY987",
          key: "private-key-must-not-render",
          topic: "io.tezra.fermix.app",
          environment: "production"
        ]
      )

      {:ok, view, html} = live(conn, "/setup?tab=channels")
      assert html =~ ~s(phx-value-channel="mobile")

      html =
        view
        |> element(~s(button[phx-click="select_channel"][phx-value-channel="mobile"]))
        |> render_click()

      assert html =~ ~s(id="phone-panel")
      refute html =~ "channels_form[mobile_"
      refute html =~ "APNs"
      refute html =~ "private-key-must-not-render"
      refute html =~ "fermix pair"
    end

    test "mobile params injected into a save POST are ignored", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup?tab=channels")

      html =
        render_submit(view, "save_channels", %{
          "channels_form" => %{
            "telegram_owner_user_id" => "owner-1",
            "mobile_enabled" => "true",
            "mobile_port" => "4040",
            "mobile_push_enabled" => "true",
            "mobile_push_team_id" => "ABCDE12345",
            "mobile_push_key_id" => "KEY987",
            "mobile_push_key" => "private-key-must-not-persist",
            "mobile_push_topic" => "io.tezra.fermix.app",
            "mobile_push_environment" => "development"
          }
        })

      assert html =~ "Channels saved."

      mobile = Application.get_env(:fermix_channels, :mobile, [])
      assert Keyword.get(mobile, :enabled) == false
      assert Keyword.get(mobile, :port) == 4031

      contents = File.read!(ConfigStore.path())
      refute contents =~ "private-key-must-not-persist"
      refute contents =~ "ABCDE12345"
      refute contents =~ "io.tezra.fermix.app"
    end

    # Web setup round-trips the whole live config to disk on every save. A
    # section the form no longer owns is only safe if the pipeline preserves it —
    # otherwise saving Telegram would silently un-enable a hand-enabled channel.
    test "a hand-enabled mobile section survives a channels save", %{conn: conn} do
      Application.put_env(:fermix_channels, :mobile,
        enabled: true,
        mode: :listener,
        port: 4040,
        bind: "127.0.0.1",
        advertise_mdns: false,
        push: [
          enabled: true,
          team_id: "ABCDE12345",
          key_id: "KEY987",
          topic: "io.tezra.fermix.app",
          environment: "development"
        ]
      )

      {:ok, view, _html} = live(conn, "/setup?tab=channels")

      html =
        view
        |> form("form[phx-submit=\"save_channels\"]",
          channels_form: %{telegram_owner_user_id: "owner-1"}
        )
        |> render_submit()

      assert html =~ "Channels saved."

      assert {:ok, saved} = ConfigStore.load_runtime_config()
      mobile = Keyword.fetch!(saved.fermix_channels, :mobile)
      push = Keyword.fetch!(mobile, :push)

      assert Keyword.get(mobile, :enabled) == true
      assert Keyword.get(mobile, :port) == 4040
      assert Keyword.get(mobile, :bind) == "127.0.0.1"
      assert Keyword.get(mobile, :advertise_mdns) == false
      assert Keyword.get(push, :enabled) == true
      assert Keyword.get(push, :team_id) == "ABCDE12345"
      assert Keyword.get(push, :key_id) == "KEY987"
      assert Keyword.get(push, :topic) == "io.tezra.fermix.app"
      assert Keyword.get(push, :environment) == "development"
    end

    # M54 §10.3: the iMessage card exists only on the Mac whose Messages it
    # reads. The platform is named through the seam, never read from the host.
    test "the iMessage card is offered on a Mac and nowhere else", %{conn: conn} do
      Application.put_env(:fermix_web, :imessage_macos?, false)
      {:ok, view, html} = live(conn, "/setup?tab=channels")

      refute html =~ ~s(phx-value-channel="imessage")
      refute html =~ "channels_form[imessage_"

      html =
        render_submit(view, "save_channels", %{
          "channels_form" => %{
            "telegram_owner_user_id" => "owner-1",
            "imessage_owner_user_id" => "+15551234567"
          }
        })

      assert html =~ "Channels saved."

      refute Keyword.has_key?(
               Application.get_env(:fermix_channels, :imessage, []),
               :owner_user_id
             )

      Application.put_env(:fermix_web, :imessage_macos?, true)
      {:ok, _view, html} = live(conn, "/setup?tab=channels")

      assert html =~ ~s(phx-value-channel="imessage")
      assert html =~ "iMessage"
    end

    # The account is not asked: the helper derives it when the recipients are
    # confirmed, so the card carries no account choice and saves none.
    test "the iMessage form saves the owner and the guests and leaves it off", %{
      conn: conn
    } do
      Application.put_env(:fermix_web, :imessage_macos?, true)
      {:ok, view, _html} = live(conn, "/setup?tab=channels")

      html =
        view
        |> element(~s(button[phx-click="select_channel"][phx-value-channel="imessage"]))
        |> render_click()

      refute html =~ "imessage_posture"
      refute html =~ ~s(value="own_account")
      assert html =~ ~s(name="channels_form[imessage_owner_user_id]")
      assert html =~ ~s(name="channels_form[imessage_allowed_sender_ids]")
      assert html =~ ~s(phx-click="imessage_grant")
      assert html =~ ~s(phx-value-service="full_disk_access")
      assert html =~ ~s(phx-value-service="automation")
      assert html =~ ~s(phx-click="imessage_policy_confirm")

      html =
        view
        |> form("form[phx-submit=\"save_channels\"]",
          channels_form: %{
            imessage_owner_user_id: "+1 555 123 4567",
            imessage_allowed_sender_ids: "Friend@Example.com"
          }
        )
        |> render_submit()

      assert html =~ "Channels saved."

      imessage = Application.get_env(:fermix_channels, :imessage, [])
      refute Keyword.has_key?(imessage, :posture)
      assert imessage[:owner_user_id] == "+15551234567"
      assert imessage[:allowed_sender_ids] == ["friend@example.com"]
      refute imessage[:enabled] == true
    end

    test "the iMessage grant and confirm buttons ask the helper and say what happened", %{
      conn: conn
    } do
      parent = self()
      Application.put_env(:fermix_web, :imessage_macos?, true)

      Application.put_env(:fermix_web, :imessage_grant_impl, fn service ->
        send(parent, {:granted, service})
        {:ok, %{full_disk_access: :granted, automation: :granted}}
      end)

      Application.put_env(:fermix_web, :imessage_confirm_impl, fn ->
        {:error, {:helper_error, :policy_refused, "Cancelled"}}
      end)

      {:ok, view, _html} = live(conn, "/setup?tab=channels")

      view
      |> element(~s(button[phx-click="select_channel"][phx-value-channel="imessage"]))
      |> render_click()

      view
      |> element(~s(button[phx-click="imessage_grant"][phx-value-service="full_disk_access"]))
      |> render_click()

      assert_receive {:granted, :full_disk_access}
      assert render_async(view) =~ "Fermix Messages"

      view
      |> element(~s(button[phx-click="imessage_policy_confirm"]))
      |> render_click()

      assert render_async(view) =~ "The recipients were not confirmed"
    end

    test "an owner that is this Mac's own address names the separate Apple ID", %{conn: conn} do
      Application.put_env(:fermix_web, :imessage_macos?, true)

      Application.put_env(:fermix_web, :imessage_confirm_impl, fn ->
        {:error, {:helper_error, :owner_is_this_mac, "signed in as the owner"}}
      end)

      {:ok, view, _html} = live(conn, "/setup?tab=channels")

      view
      |> element(~s(button[phx-click="select_channel"][phx-value-channel="imessage"]))
      |> render_click()

      view
      |> element(~s(button[phx-click="imessage_policy_confirm"]))
      |> render_click()

      assert render_async(view) =~ "Sign Messages in with a separate Apple ID for Fermix"
    end

    test "saving a channel keeps that channel selected, not bounced to telegram", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup?tab=channels")

      view
      |> element(~s(button[phx-click="select_channel"][phx-value-channel="discord"]))
      |> render_click()

      html =
        view
        |> form("form[phx-submit=\"save_channels\"]",
          channels_form: %{discord_bot_token: "tok", discord_owner_user_id: "1"}
        )
        |> render_submit()

      assert html =~ "Channels saved."
      assert html =~ ~s(name="channels_form[discord_bot_token]")
      refute html =~ ~s(name="channels_form[telegram_bot_token]")
    end
  end

  describe "Import Claude Code login" do
    setup do
      Application.put_env(:fermix_web, :anthropic_login_impl, ObservedAnthropicLogin)
      FermixTestSupport.NamedTest.register!(ObservedAnthropicLogin)

      Application.put_env(:fermix_core, :providers,
        anthropic: [api_key: "sk-ant", primary: true, default_model: "claude-opus-4-8"]
      )

      :ok = ConfigStore.save_snapshot(ConfigStore.current_snapshot())
      :ok
    end

    # The read can wait on the login keychain's prompt for as long as the page's
    # own push waits for a reply, and the browser reloads the page when that
    # wait runs out, so the click must answer before the import does.
    test "the click answers at once, and a prompt nobody answered shows its sentence", %{
      conn: conn
    } do
      view = open_anthropic_oauth(conn)

      html = render_click(view, "anthropic_import", %{})

      assert html =~ "Importing Claude Code login"
      assert_received {:anthropic_login, {:import_claude_code, importer}}

      timeout = {:claude_code_import, :keychain_read_timeout}
      send(importer, {:import_answer, {:error, timeout}})
      html = render_async(view)

      assert html =~ escaped(AnthropicLogin.failure_sentence(timeout))
      refute html =~ "Importing Claude Code login"
      refute_received {:anthropic_login, {:import_claude_code, _importer}}
    end

    test "a login the import read connects Anthropic when it answers", %{conn: conn} do
      view = open_anthropic_oauth(conn)

      render_click(view, "anthropic_import", %{})
      assert_received {:anthropic_login, {:import_claude_code, importer}}

      entry = %{
        auth_mode: "claude_code_import",
        provider: "anthropic",
        tokens: %{access_token: "kc-imported", refresh_token: nil},
        expires_at: nil,
        last_refresh: nil,
        status: "ready"
      }

      :ok = Store.write("anthropic_oauth", entry)
      send(importer, {:import_answer, {:ok, entry}})

      assert render_async(view) =~ "Anthropic OAuth connected"
      assert provider_auth_mode(:anthropic) == :oauth
    end

    test "an import that stopped says so instead of leaving the page waiting", %{conn: conn} do
      view = open_anthropic_oauth(conn)

      render_click(view, "anthropic_import", %{})
      assert_received {:anthropic_login, {:import_claude_code, importer}}
      send(importer, {:import_answer, :crash})
      html = render_async(view)

      assert html =~ "The Claude Code import stopped before it answered"
      refute html =~ "Importing Claude Code login"
    end

    test "no Claude Code login to import says so", %{conn: conn} do
      view = open_anthropic_oauth(conn)

      render_click(view, "anthropic_import", %{})
      assert_received {:anthropic_login, {:import_claude_code, importer}}
      absent = {:claude_code_import, :no_claude_code_credentials}
      send(importer, {:import_answer, {:error, absent}})

      assert render_async(view) =~ escaped(AnthropicLogin.failure_sentence(absent))
    end

    # A report runs on mount and after every save, in the page's own process,
    # so it asks only whether a login exists, which reads no secret.
    test "with Anthropic primary, the page asks whether a login exists and never reads it", %{
      conn: conn
    } do
      {:ok, _view, _html} = live(conn, "/setup?tab=provider")

      assert_received {:anthropic_login, :claude_code_present?}
      refute_received {:anthropic_login, {:import_claude_code, _importer}}
    end
  end

  describe "primary provider cards" do
    setup do
      Application.put_env(:fermix_core, :providers,
        openai: [api_key: "sk-openai", primary: true, default_model: "gpt-5.5"],
        anthropic: [api_key: "sk-ant", default_model: "claude-opus-4-8"]
      )

      # Persist to disk so the keys are real config, not env-only secrets that a
      # later primary-only save would strip.
      :ok = ConfigStore.save_snapshot(ConfigStore.current_snapshot())

      :ok
    end

    test "render each provider with its primary/fallback/not-configured status", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/setup?tab=provider")

      # openai = configured + primary; anthropic = configured fallback;
      # openai_codex + xai = unconfigured.
      assert html =~ "Fallback"
      assert html =~ "Not configured"
    end

    test "selecting a provider loads it into the configure form", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      html =
        view
        |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "anthropic"})
        |> render_change()

      assert html =~ "Configuring Anthropic"
      assert html =~ ~s(name="provider_form[anthropic_api_key]")
    end

    test "an unconfigured provider can be selected to configure (nothing disabled)", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      html =
        view
        |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "xai"})
        |> render_change()

      assert html =~ "Configuring SpaceXAI"
    end

    test "ollama pane shows a keyless base_url field and saves it", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      html =
        view
        |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "ollama"})
        |> render_change()

      assert html =~ "Configuring Ollama"
      # Keyless: a base_url plain field, no secret input, no auth-mode picker.
      assert html =~ ~s(name="provider_form[ollama_base_url]")
      refute html =~ ~s(name="provider_form[ollama_api_key]")
      refute html =~ ~s(name="provider_form[auth_mode]")

      view
      |> form("form[phx-submit=\"save_provider\"]",
        provider_form: %{
          provider: "ollama",
          ollama_base_url: "http://tail.example:11434/v1",
          default_model: "qwen3:32b"
        }
      )
      |> render_submit()

      {:ok, persisted} = ConfigStore.load_runtime_config()
      providers = Keyword.get(persisted.fermix_core, :providers, [])

      assert Keyword.get(providers[:ollama], :base_url) == "http://tail.example:11434/v1"
      assert Keyword.get(providers[:ollama], :default_model) == "qwen3:32b"
      # Editing a non-primary pane never steals primary (openai stays).
      assert Keyword.get(providers[:openai], :primary) == true
    end

    test "an in-place edit keeps the ollama base_url input populated", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      view
      |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "ollama"})
      |> render_change()

      # Type a base_url AND change another field in the same change event: the
      # in-place re-render must not blank out the base_url the user just typed.
      html =
        view
        |> form("form[phx-submit=\"save_provider\"]",
          provider_form: %{
            provider: "ollama",
            ollama_base_url: "http://tail.example:11434/v1",
            default_model: "gpt-oss:20b"
          }
        )
        |> render_change()

      assert html =~ ~s(value="http://tail.example:11434/v1")
    end

    test "openrouter pane saves its API key through the generic field plumbing", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      html =
        view
        |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "openrouter"})
        |> render_change()

      assert html =~ "Configuring OpenRouter"
      assert html =~ ~s(name="provider_form[openrouter_api_key]")

      view
      |> form("form[phx-submit=\"save_provider\"]",
        provider_form: %{
          provider: "openrouter",
          openrouter_api_key: "sk-or-live",
          default_model: "openai/gpt-5.5"
        }
      )
      |> render_submit()

      {:ok, persisted} = ConfigStore.load_runtime_config()
      providers = Keyword.get(persisted.fermix_core, :providers, [])

      assert Keyword.get(providers[:openrouter], :api_key) == "sk-or-live"
      assert Keyword.get(providers[:openrouter], :default_model) == "openai/gpt-5.5"
    end

    # M49 §4: the Venice card is descriptor-driven like every other provider —
    # this proves the pane, its key field and the save path with no
    # Venice-specific code behind any of them.
    test "venice pane renders its key field and saves the provider block", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      html =
        view
        |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "venice"})
        |> render_change()

      assert html =~ "Configuring Venice"
      assert html =~ ~s(name="provider_form[venice_api_key]")

      view
      |> form("form[phx-submit=\"save_provider\"]",
        provider_form: %{
          provider: "venice",
          venice_api_key: "vk-live",
          default_model: "grok-4-6"
        }
      )
      |> render_submit()

      {:ok, persisted} = ConfigStore.load_runtime_config()
      providers = Keyword.get(persisted.fermix_core, :providers, [])

      assert Keyword.get(providers[:venice], :api_key) == "vk-live"
      assert Keyword.get(providers[:venice], :default_model) == "grok-4-6"
    end

    # M105 §4: the Vercel AI Gateway card is descriptor-driven too — the pane,
    # its key field and the save path, with no Vercel-specific page code.
    test "vercel pane renders its key field and saves the provider block", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      html =
        view
        |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "vercel"})
        |> render_change()

      assert html =~ "Configuring Vercel AI Gateway"
      assert html =~ ~s(name="provider_form[vercel_api_key]")

      view
      |> form("form[phx-submit=\"save_provider\"]",
        provider_form: %{
          provider: "vercel",
          vercel_api_key: "vck-live",
          default_model: "spacexai/grok-4.7"
        }
      )
      |> render_submit()

      {:ok, persisted} = ConfigStore.load_runtime_config()
      providers = Keyword.get(persisted.fermix_core, :providers, [])

      assert Keyword.get(providers[:vercel], :api_key) == "vck-live"
      assert Keyword.get(providers[:vercel], :default_model) == "spacexai/grok-4.7"
    end

    # The page lists a provider's live models when the registry says it has a
    # listing (`impl.live?/1`). This stub asks the real registry for Vercel and
    # answers the listing itself, so nothing leaves the test.
    test "vercel pane offers the live gateway listing", %{conn: conn} do
      defmodule VercelLiveListing do
        alias FermixCore.Providers.ModelListing

        def live?(:vercel), do: ModelListing.live?(:vercel)
        def live?(_provider), do: false

        def live_models(:vercel, _opts) do
          {:ok,
           [
             %{id: "vendor/brand-new", label: "Brand New", context_window: 2_000_000},
             %{
               id: "anthropic/claude-sonnet-4.6",
               label: "Claude Sonnet 4.6",
               context_window: 1_000_000
             }
           ]}
        end
      end

      Application.put_env(:fermix_web, :model_listing_impl, VercelLiveListing)

      on_exit(fn ->
        Application.put_env(
          :fermix_web,
          :model_listing_impl,
          FermixWebWeb.TestSupport.StaticModelListing
        )
      end)

      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      view
      |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "vercel"})
      |> render_change()

      html = render_async(view)

      assert html =~ "vendor/brand-new"
      assert html =~ "Brand New"
      # The live listing replaces the curated suggestions.
      refute html =~ "GPT-6 Luna via Vercel"
      assert html =~ ~s(name="provider_form[default_model]")
      assert html =~ "<datalist"
    end

    # With a key, Vercel AI Gateway lists only what the key's team may use
    # (M105 §11.9), so the pane asks with the key as soon as it is entered,
    # before it is saved, and with the bytes a save would store. The key field
    # reports on blur, so a key being typed sends no request per keystroke.
    test "vercel pane lists with the key being entered", %{conn: conn} do
      Application.put_env(:fermix_web, :model_listing_impl, VercelKeyedListing)

      on_exit(fn ->
        Application.put_env(
          :fermix_web,
          :model_listing_impl,
          FermixWebWeb.TestSupport.StaticModelListing
        )
      end)

      {:ok, view, _html} = live(conn, "/setup?tab=provider")
      form = form(view, "form[phx-submit=\"save_provider\"]")

      render_change(form, provider_form: %{provider: "vercel"})
      html = render_async(view)
      assert html =~ "public/every-model"

      [key_input] = Regex.run(~r/<input[^>]*name="provider_form\[vercel_api_key\]"[^>]*>/, html)
      assert key_input =~ ~s(phx-debounce="blur")
      assert key_input =~ ~s(phx-update="ignore")

      render_change(form, provider_form: %{provider: "vercel", vercel_api_key: "vck-entered"})
      html = render_async(view)

      assert html =~ "team/key-11"
      refute html =~ "public/every-model"

      # A save stores the key as pasted, spaces and all, so the listing asks
      # with the same 13 bytes.
      render_change(form, provider_form: %{provider: "vercel", vercel_api_key: " vck-entered "})
      assert render_async(view) =~ "team/key-13"

      render_change(form, provider_form: %{provider: "vercel", vercel_api_key: "  "})
      assert render_async(view) =~ "public/every-model"
    end

    # The key field is the browser's (`phx-update="ignore"`). The reply to the
    # event its own blur sends would otherwise reset it to the blank it is
    # rendered with, and a save would then keep the old key: headless Chrome
    # showed exactly that (M105 §11.9). It is a new, empty element whenever the
    # form is built again from the saved settings: another provider's pane, a
    # save.
    test "the key field is the browser's until the form is built again", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup?tab=provider")
      form = form(view, "form[phx-submit=\"save_provider\"]")
      key_field = fn html -> hd(Regex.run(~r/<input[^>]*type="password"[^>]*>/, html)) end
      id_of = fn input -> hd(Regex.run(~r/ id="([^"]+)"/, input, capture: :all_but_first)) end

      first = form |> render_change(provider_form: %{provider: "vercel"}) |> key_field.()
      assert first =~ ~s(phx-update="ignore")

      typed =
        form
        |> render_change(provider_form: %{provider: "vercel", vercel_api_key: "vck-typed"})
        |> key_field.()

      assert id_of.(typed) == id_of.(first)

      other = form |> render_change(provider_form: %{provider: "openai"}) |> key_field.()
      back = form |> render_change(provider_form: %{provider: "vercel"}) |> key_field.()
      refute id_of.(back) in [id_of.(first), id_of.(other)]

      saved =
        form
        |> render_submit(
          provider_form: %{
            provider: "vercel",
            vercel_api_key: "vck-live",
            default_model: "spacexai/grok-4.7"
          }
        )
        |> key_field.()

      # The page rebuilds the form for the configuration's current provider
      # (OpenAI here): the same provider's key field as before, as a new element.
      assert saved =~ ~s(name="provider_form[openai_api_key]")
      refute id_of.(saved) == id_of.(other)
    end

    # Leaving the pane drops the key field, so the list on return is the
    # configured key's again, not the team's of a key no longer entered.
    test "back on the provider tab, the vercel list follows the empty key field", %{conn: conn} do
      Application.put_env(:fermix_web, :model_listing_impl, VercelKeyedListing)

      on_exit(fn ->
        Application.put_env(
          :fermix_web,
          :model_listing_impl,
          FermixWebWeb.TestSupport.StaticModelListing
        )
      end)

      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      view
      |> form("form[phx-submit=\"save_provider\"]")
      |> render_change(provider_form: %{provider: "vercel", vercel_api_key: "vck-entered"})

      assert render_async(view) =~ "team/key-11"
      render_click(view, "select_tab", %{"tab" => "search"})
      render_click(view, "select_tab", %{"tab" => "provider"})
      html = render_async(view)
      assert html =~ "public/every-model"
      refute html =~ "team/key-11"
    end

    # A refused key or a team with no usable models leaves a typed model field.
    # It reports on blur like the picker, so a model id typed letter by letter
    # is one change rather than one per letter.
    test "vercel pane's typed model field after a refused key reports on blur", %{conn: conn} do
      defmodule VercelRefusedListing do
        alias FermixCore.Providers.ModelListing

        def live?(:vercel), do: ModelListing.live?(:vercel)
        def live?(_provider), do: false

        def live_models(:vercel, opts) do
          case Keyword.get(opts, :api_key) do
            nil -> {:ok, [%{id: "public/every-model", label: "Every", context_window: 200_000}]}
            "vck-refused" -> {:error, "HTTP 401 from https://ai-gateway.vercel.sh/v1/models"}
            "vck-no-models" -> {:ok, []}
          end
        end
      end

      Application.put_env(:fermix_web, :model_listing_impl, VercelRefusedListing)

      on_exit(fn ->
        Application.put_env(
          :fermix_web,
          :model_listing_impl,
          FermixWebWeb.TestSupport.StaticModelListing
        )
      end)

      {:ok, view, _html} = live(conn, "/setup?tab=provider")
      form = form(view, "form[phx-submit=\"save_provider\"]")

      for key <- ["vck-refused", "vck-no-models"] do
        render_change(form, provider_form: %{provider: "vercel", vercel_api_key: key})
        html = render_async(view)

        [model_input] =
          Regex.run(~r/<input[^>]*name="provider_form\[default_model\]"[^>]*>/, html)

        refute model_input =~ ~s(list=")
        assert model_input =~ ~s(phx-debounce="blur")
      end
    end

    # An empty live list is Ollama's "nothing pulled" only on the Ollama pane.
    # Any other provider with a listing names itself and keeps the typed field;
    # the default-model field is read alone, since the provider cards above it
    # name Ollama on every pane.
    test "an empty live list names the provider, and only Ollama's says ollama pull", %{
      conn: conn
    } do
      defmodule EmptyLiveListing do
        alias FermixCore.Providers.ModelListing

        @listed [:vercel, :openrouter, :venice, :ollama]

        def live?(provider) when provider in @listed, do: ModelListing.live?(provider)
        def live?(_provider), do: false

        def live_models(provider, _opts) when provider in @listed, do: {:ok, []}
      end

      Application.put_env(:fermix_web, :model_listing_impl, EmptyLiveListing)

      on_exit(fn ->
        Application.put_env(
          :fermix_web,
          :model_listing_impl,
          FermixWebWeb.TestSupport.StaticModelListing
        )
      end)

      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      for provider <- [:vercel, :openrouter, :venice] do
        provider_pane_html(view, Atom.to_string(provider))
        render_async(view)
        field = view |> element("label.form-control", "Default model") |> render()
        label = Descriptor.fetch!(provider).label

        assert field =~ "#{label} listed no models Fermix can use; enter a model id manually."
        assert field =~ ~s(type="text" name="provider_form[default_model]")
        refute field =~ "<datalist"
        refute String.downcase(field) =~ "ollama"
      end

      provider_pane_html(view, "ollama")
      render_async(view)
      field = view |> element("label.form-control", "Default model") |> render()

      assert field =~
               "No models installed on this server; run <code>ollama pull &lt;model&gt;</code>."

      assert field =~ ~s(type="text" name="provider_form[default_model]")
      refute field =~ "listed no models"
    end

    # M49 §3.4: the model explanation is the descriptor's, drawn beside "Default
    # model" behind an info control rather than inline, and read out of the same
    # field the management wire publishes as the row's `info`. A provider that
    # declares none draws nothing.
    test "the model info control renders for a provider that declares one", %{conn: conn} do
      info = Descriptor.fetch!(:venice).model_info
      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      venice = provider_pane_html(view, "venice")

      assert venice =~ "hero-information-circle"
      assert venice =~ ~s(data-tip="#{info}")
      assert venice =~ ~s(<span class="sr-only">#{info}</span>)

      openai = provider_pane_html(view, "openai")

      assert openai =~ "Default model"
      refute openai =~ info
      refute openai =~ "hero-information-circle"
    end

    test "Model behavior panel is hidden for effort-less providers", %{conn: conn} do
      {:ok, view, html} = live(conn, "/setup?tab=provider")

      # openai (effort-capable) shows the panel…
      assert html =~ "Model behavior"

      # …openrouter and ollama (no effort) hide it entirely.
      for provider <- ["openrouter", "ollama"] do
        html =
          view
          |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: provider})
          |> render_change()

        refute html =~ "Model behavior"
        refute html =~ ~s(name="provider_form[reasoning_effort]")
      end
    end

    test "ollama pane lists only the installed models and shows the detected banner", %{
      conn: conn
    } do
      defmodule OllamaUpListing do
        def live?(:ollama), do: true
        def live?(_provider), do: false

        def live_models(:ollama, _opts) do
          {:ok,
           [
             %{id: "qwen3:32b", label: "qwen3:32b (32.8B)", context_window: 128_000},
             %{id: "tinyllama:1b", label: "tinyllama:1b", context_window: nil}
           ]}
        end
      end

      Application.put_env(:fermix_web, :model_listing_impl, OllamaUpListing)

      on_exit(fn ->
        Application.put_env(
          :fermix_web,
          :model_listing_impl,
          FermixWebWeb.TestSupport.StaticModelListing
        )
      end)

      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      view
      |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "ollama"})
      |> render_change()

      html = render_async(view)

      assert html =~ "Ollama server detected"
      assert html =~ "2 installed model(s)"
      assert html =~ "qwen3:32b (32.8B)"
      assert html =~ "tinyllama:1b"
      # Installed models only — no static catalog guesses.
      refute html =~ "gpt-oss:20b"
    end

    test "unreachable ollama server renders install/serve guidance and a manual input", %{
      conn: conn
    } do
      defmodule OllamaDownListing do
        def live?(:ollama), do: true
        def live?(_provider), do: false

        def live_models(:ollama, _opts),
          do: {:error, "connection refused at http://localhost:11434/api/tags"}
      end

      Application.put_env(:fermix_web, :model_listing_impl, OllamaDownListing)

      on_exit(fn ->
        Application.put_env(
          :fermix_web,
          :model_listing_impl,
          FermixWebWeb.TestSupport.StaticModelListing
        )
      end)

      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      view
      |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "ollama"})
      |> render_change()

      html = render_async(view)

      assert html =~ "No Ollama server responded"
      assert html =~ "ollama serve"
      assert html =~ "ollama.com"
      assert html =~ "connection refused"
      # Manual model input instead of a select of uninstalled guesses.
      assert html =~ ~s(type="text" name="provider_form[default_model]")
    end

    test "openrouter pane lists the live upstream catalog", %{conn: conn} do
      defmodule OpenRouterLiveListing do
        def live?(:openrouter), do: true
        def live?(_provider), do: false

        def live_models(:openrouter, _opts) do
          {:ok,
           [
             %{id: "vendor/brand-new", label: "Brand New", context_window: 2_000_000},
             %{
               id: "anthropic/claude-sonnet-4.6",
               label: "Claude Sonnet 4.6",
               context_window: 1_000_000
             }
           ]}
        end
      end

      Application.put_env(:fermix_web, :model_listing_impl, OpenRouterLiveListing)

      on_exit(fn ->
        Application.put_env(
          :fermix_web,
          :model_listing_impl,
          FermixWebWeb.TestSupport.StaticModelListing
        )
      end)

      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      view
      |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "openrouter"})
      |> render_change()

      html = render_async(view)

      assert html =~ "vendor/brand-new"
      assert html =~ "Brand New"
      # The static curated entries are replaced by the live catalog.
      refute html =~ "Kimi K2.6"
      # Searchable: a free-text model field backed by a <datalist> of live ids.
      assert html =~ ~s(name="provider_form[default_model]")
      assert html =~ "<datalist"
    end

    test "Set primary flips the flag to a configured fallback without re-entering creds", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      html =
        view
        |> element(~s(button[phx-click="set_primary"][phx-value-provider="anthropic"]))
        |> render_click()

      assert html =~ "Primary provider set to anthropic"

      {:ok, persisted} = ConfigStore.load_runtime_config()
      providers = Keyword.get(persisted.fermix_core, :providers, [])
      assert Keyword.get(providers[:anthropic], :primary) == true
      refute Keyword.get(providers[:openai], :primary) == true
      # Credentials are untouched by a Set-primary flip.
      assert Keyword.get(providers[:anthropic], :api_key) == "sk-ant"
    end

    test "Set primary resets the sub-agent model pin to same-as-main", %{conn: conn} do
      # A sub-agent model pinned while the old provider was primary (e.g. a Codex
      # model) must not linger on the new primary's pane.
      prior_routing = Application.get_env(:fermix_core, :routing)

      on_exit(fn ->
        if prior_routing,
          do: Application.put_env(:fermix_core, :routing, prior_routing),
          else: Application.delete_env(:fermix_core, :routing)
      end)

      Application.put_env(:fermix_core, :routing, subagent_model: "gpt-5.4-mini")
      :ok = ConfigStore.save_snapshot(ConfigStore.current_snapshot())

      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      view
      |> element(~s(button[phx-click="set_primary"][phx-value-provider="anthropic"]))
      |> render_click()

      {:ok, persisted} = ConfigStore.load_runtime_config()
      routing = Keyword.get(persisted.fermix_core, :routing, [])
      refute Keyword.has_key?(routing, :subagent_model)

      providers = Keyword.get(persisted.fermix_core, :providers, [])
      assert Keyword.get(providers[:anthropic], :primary) == true
    end

    test "Set primary applies to configured OpenRouter (keyed) and Ollama (keyless) too", %{
      conn: conn
    } do
      Application.put_env(:fermix_core, :providers,
        openai: [api_key: "sk-openai", primary: true, default_model: "gpt-5.5"],
        openrouter: [api_key: "sk-or", default_model: "anthropic/claude-sonnet-4.6"],
        ollama: [base_url: "http://localhost:11434/v1", default_model: "llama3.1"]
      )

      :ok = ConfigStore.save_snapshot(ConfigStore.current_snapshot())

      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      # Both a keyed and a keyless configured fallback expose Set primary.
      assert has_element?(
               view,
               ~s(button[phx-click="set_primary"][phx-value-provider="openrouter"])
             )

      assert has_element?(view, ~s(button[phx-click="set_primary"][phx-value-provider="ollama"]))

      view
      |> element(~s(button[phx-click="set_primary"][phx-value-provider="ollama"]))
      |> render_click()

      {:ok, persisted} = ConfigStore.load_runtime_config()
      providers = Keyword.get(persisted.fermix_core, :providers, [])
      assert Keyword.get(providers[:ollama], :primary) == true
      refute Keyword.get(providers[:openai], :primary) == true
    end

    test "the primary provider and unconfigured providers expose no Set primary button", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      # openai is already primary; xai is unconfigured.
      refute has_element?(view, ~s(button[phx-click="set_primary"][phx-value-provider="openai"]))
      refute has_element?(view, ~s(button[phx-click="set_primary"][phx-value-provider="xai"]))
    end
  end

  describe "Provider form" do
    test "phx-change updates the model list without crashing the LV", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      # Submit a change with provider=anthropic but keep the model+effort at
      # their initial (openai-rendered) values so form validation passes. The
      # LV's re-render after handle_event/3 should swap the model list.
      html =
        view
        |> form("form[phx-submit=\"save_provider\"]",
          provider_form: %{
            provider: "anthropic",
            default_model: "gpt-5.5",
            reasoning_effort: "none"
          }
        )
        |> render_change()

      assert html =~ "claude-sonnet-4-6"
      assert html =~ ~s(name="provider_form[anthropic_api_key]")
      refute html =~ "gpt-5.5</option>"
    end

    test "submitting persists provider, model, reasoning effort and api key", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view
      |> form("form[phx-submit=\"save_provider\"]",
        provider_form: %{
          provider: "openai",
          default_model: "gpt-5.5",
          reasoning_effort: "high",
          openai_api_key: "sk-from-live-test"
        }
      )
      |> render_submit()

      assert render(view) =~ "Provider saved."
      assert render(view) =~ "Apply &amp; restart"

      providers = Application.get_env(:fermix_core, :providers, [])
      openai = Keyword.get(providers, :openai, [])

      assert Keyword.get(openai, :default_model) == "gpt-5.5"
      assert Keyword.get(openai, :reasoning_effort) == :high

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ ~s(default_model = "gpt-5.5")
      assert contents =~ ~s(reasoning_effort = "high")
    end

    test "the Fast mode switch is offered where a provider has one, and not on OpenAI Codex", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/setup")

      for {provider, offered?} <- [{"openai", true}, {"anthropic", true}, {"openai_codex", false}] do
        html =
          view
          |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: provider})
          |> render_change()

        assert html =~ ~s(name="provider_form[fast]") == offered?, provider
      end
    end

    test "submitting persists fast mode on the provider being configured", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view
      |> form("form[phx-submit=\"save_provider\"]",
        provider_form: %{
          provider: "openai",
          default_model: "gpt-6.2-sol",
          fast: "true",
          openai_api_key: "sk-from-live-test"
        }
      )
      |> render_submit()

      assert render(view) =~ "Provider saved."

      openai = :fermix_core |> Application.get_env(:providers, []) |> Keyword.get(:openai, [])
      assert Keyword.get(openai, :fast) == true
      assert File.read!(Path.join(tmp_home, "config.toml")) =~ "fast = true"

      view
      |> form("form[phx-submit=\"save_provider\"]",
        provider_form: %{provider: "openai", fast: "false"}
      )
      |> render_submit()

      openai = :fermix_core |> Application.get_env(:providers, []) |> Keyword.get(:openai, [])
      assert Keyword.get(openai, :fast) == false
    end

    test "submitting persists Anthropic model and api key", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view
      |> form("form[phx-submit=\"save_provider\"]",
        provider_form: %{
          provider: "anthropic",
          default_model: "gpt-5.5",
          reasoning_effort: "none"
        }
      )
      |> render_change()

      view
      |> form("form[phx-submit=\"save_provider\"]",
        provider_form: %{
          provider: "anthropic",
          default_model: "claude-sonnet-4-6",
          anthropic_api_key: "sk-ant-from-live-test"
        }
      )
      |> render_submit()

      assert render(view) =~ "Provider saved."

      providers = Application.get_env(:fermix_core, :providers, [])
      anthropic = Keyword.get(providers, :anthropic, [])

      assert Keyword.get(anthropic, :default_model) == "claude-sonnet-4-6"
      assert Keyword.get(anthropic, :api_key) == "sk-ant-from-live-test"

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "[fermix_core.providers.anthropic]"
      assert contents =~ ~s(api_key = "@keyring")
    end

    test "phx-change to xAI swaps in xAI models and the xAI api-key field", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      html =
        view
        |> form("form[phx-submit=\"save_provider\"]",
          provider_form: %{
            provider: "xai",
            default_model: "gpt-5.5",
            reasoning_effort: "none"
          }
        )
        |> render_change()

      # The form actually switches to xAI (not falling back to OpenAI): xAI
      # models replace OpenAI models, and the xAI secret field renders.
      assert html =~ "grok-4.3"
      assert html =~ ~s(name="provider_form[xai_api_key]")
      refute html =~ "gpt-5.5</option>"
      # xAI supports reasoning effort (like the CLI wizard), so the field shows.
      assert html =~ "Reasoning effort"
    end

    test "submitting persists xAI model, reasoning effort, and api key", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view
      |> form("form[phx-submit=\"save_provider\"]",
        provider_form: %{provider: "xai", default_model: "gpt-5.5", reasoning_effort: "none"}
      )
      |> render_change()

      view
      |> form("form[phx-submit=\"save_provider\"]",
        provider_form: %{
          provider: "xai",
          default_model: "grok-4.3",
          reasoning_effort: "high",
          xai_api_key: "xai-from-live-test"
        }
      )
      |> render_submit()

      assert render(view) =~ "Provider saved."

      providers = Application.get_env(:fermix_core, :providers, [])
      xai = Keyword.get(providers, :xai, [])

      assert Keyword.get(xai, :default_model) == "grok-4.3"
      assert Keyword.get(xai, :reasoning_effort) == :high
      assert Keyword.get(xai, :api_key) == "xai-from-live-test"

      assert Keyword.get(xai, :primary) == true

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "[fermix_core.providers.xai]"
    end

    test "shows the API key / OAuth picker for xAI and anthropic", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      html =
        view
        |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "xai"})
        |> render_change()

      assert html =~ "Authentication"
      assert html =~ ~s(name="provider_form[auth_mode]")
    end

    test "xAI OAuth connect stores the token and switches auth_mode to oauth", %{conn: conn} do
      parent = self()

      Application.put_env(:fermix_web, :xai_login_runner, fn opts ->
        Keyword.fetch!(opts, :opener).("https://auth.x.ai/grok")
        send(parent, {:xai_login_started, Keyword.keys(opts)})

        :ok =
          Store.write("xai_oauth", %{
            auth_mode: "oauth_pkce",
            provider: "xai",
            tokens: %{access_token: "xai-at", refresh_token: "xai-rt"},
            expires_at: nil,
            last_refresh: nil,
            status: "ready"
          })

        {:ok, %{provider: "xai"}}
      end)

      {:ok, view, _html} = live(conn, "/setup")

      view
      |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "xai"})
      |> render_change()

      view
      |> form("form[phx-submit=\"save_provider\"]",
        provider_form: %{provider: "xai", auth_mode: "oauth"}
      )
      |> render_change()

      html = view |> element(~s|button[phx-click="xai_login"]|) |> render_click()
      assert html =~ "Opening Grok sign-in"
      assert_receive {:xai_login_started, keys}
      assert :opener in keys

      html = render_until(view, "Grok OAuth connected.")
      assert html =~ "Grok OAuth connected"
      assert {:ok, _entry} = Store.read("xai_oauth")
      assert provider_auth_mode(:xai) == :oauth
    end

    test "Anthropic OAuth: pasting a token and Save provider stores it and sets auth_mode", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view
      |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "anthropic"})
      |> render_change()

      view
      |> form("form[phx-submit=\"save_provider\"]",
        provider_form: %{provider: "anthropic", auth_mode: "oauth"}
      )
      |> render_change()

      html =
        view
        |> form("form[phx-submit=\"save_provider\"]",
          provider_form: %{
            provider: "anthropic",
            auth_mode: "oauth",
            anthropic_setup_token: "sk-ant-oat01"
          }
        )
        |> render_submit()

      assert html =~ "Provider saved"
      assert {:ok, _entry} = Store.read("anthropic_oauth")
      assert provider_auth_mode(:anthropic) == :oauth
    end

    test "Anthropic OAuth: Save provider with a blank token keeps existing and sets auth_mode", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view
      |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "anthropic"})
      |> render_change()

      view
      |> form("form[phx-submit=\"save_provider\"]",
        provider_form: %{provider: "anthropic", auth_mode: "oauth"}
      )
      |> render_change()

      html =
        view
        |> form("form[phx-submit=\"save_provider\"]",
          provider_form: %{provider: "anthropic", auth_mode: "oauth", anthropic_setup_token: ""}
        )
        |> render_submit()

      assert html =~ "Provider saved"
      assert provider_auth_mode(:anthropic) == :oauth
    end
  end

  defp provider_auth_mode(provider) do
    {:ok, snapshot} = ConfigStore.load_runtime_config()

    snapshot.fermix_core
    |> Keyword.get(:providers, [])
    |> Keyword.get(provider, [])
    |> Keyword.get(:auth_mode)
  end

  describe "OpenAI Codex card: Sign in with ChatGPT (M57)" do
    test "not connected offers Continue with ChatGPT and keeps the model picker closed", %{
      conn: conn
    } do
      {view, html} = open_codex_card(conn)

      assert html =~ "Configuring OpenAI Codex"
      assert html =~ "Use your ChatGPT plan in Fermix."
      assert has_element?(view, ~s(button[phx-click="chatgpt_login"]), "Continue with ChatGPT")
      assert html =~ "Connect ChatGPT with plan usage on to choose a model"
      refute html =~ ~s(name="provider_form[default_model]")
      # The Codex-client sign-in, its import and Fast mode are gone.
      refute html =~ "Sign in with Codex"
      refute html =~ "codex_login"
      refute html =~ "Import Codex"
      refute html =~ "Fast mode"
      refute html =~ ~s(name="provider_form[fast]")
    end

    test "the provider list has OpenAI Codex and no separate ChatGPT provider", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup?tab=provider")

      assert has_element?(view, ~s(input[name="provider_form[provider]"][value="openai_codex"]))
      refute has_element?(view, ~s(input[name="provider_form[provider]"][value="chatgpt"]))
    end

    test "connected with plan usage shows the account, Manage usage, the live picker and Sign out",
         %{conn: conn} do
      :ok = Store.write("chatgpt", chatgpt_entry())
      Application.put_env(:fermix_web, :model_listing_impl, CodexListing)

      {view, _html} = open_codex_card(conn)
      html = render_async(view)

      assert html =~ "mara@example.test · Connected · Using ChatGPT plan"

      assert has_element?(
               view,
               ~s(a[href="https://chatgpt.com/settings/usage"][target="_blank"][rel="noopener noreferrer"]),
               "Manage usage"
             )

      assert has_element?(view, ~s(button[phx-click="chatgpt_logout"]), "Sign out")
      assert html =~ ~s(name="provider_form[default_model]")
      assert html =~ "gpt-plan-alpha"
      # The one-time notice belongs to the sign-in that just finished.
      refute html =~ "Eligible usage in Fermix uses your ChatGPT plan."
    end

    test "plan usage off offers to turn it on and to sign out", %{conn: conn} do
      :ok =
        Store.write(
          "chatgpt",
          chatgpt_entry(%{granted_scopes: ~w(openid profile email offline_access)})
        )

      {view, html} = open_codex_card(conn)

      assert html =~ "signed in. ChatGPT plan usage is off."

      assert has_element?(
               view,
               ~s(button[phx-click="chatgpt_login"]),
               "Turn on ChatGPT plan usage"
             )

      assert has_element?(view, ~s(button[phx-click="chatgpt_logout"]), "Sign out")
      refute html =~ ~s(name="provider_form[default_model]")
    end

    test "a refused refresh asks to reconnect", %{conn: conn} do
      :ok = Store.write("chatgpt", chatgpt_entry(%{status: "reauthorization_required"}))

      {view, html} = open_codex_card(conn)

      assert html =~ "Your ChatGPT connection needs to be renewed."
      assert has_element?(view, ~s(button[phx-click="chatgpt_login"]), "Reconnect to ChatGPT")
    end

    test "Continue starts the sign-in, opens the link, and the pasted address reaches it", %{
      conn: conn
    } do
      parent = self()
      authorize_url = "https://auth.openai.test/api/accounts/authorize?client_id=dynamic"
      pasted = "http://127.0.0.1:50123/auth/callback?code=c0de&state=st4te"

      Application.put_env(
        :fermix_web,
        :chatgpt_login_runner,
        waiting_runner(parent, authorize_url)
      )

      {view, _html} = open_codex_card(conn)

      html = view |> element(~s(button[phx-click="chatgpt_login"])) |> render_click()
      assert html =~ "Opening ChatGPT sign-in."
      assert_receive {:chatgpt_login_started, task_pid, keys}
      assert :opener in keys
      assert_push_event(view, "chatgpt-auth-open", %{url: ^authorize_url})

      html = render(view)
      assert html =~ "Waiting for your browser"

      assert html =~
               "If your browser shows that it can&#39;t reach 127.0.0.1, copy the address " <>
                 "from its address bar and paste it here."

      assert has_element?(view, ~s(a[href="#{authorize_url}"]), "Open sign-in")
      assert has_element?(view, ~s(button[phx-click="chatgpt_cancel"]), "Cancel")

      view |> form("#chatgpt-paste-form", %{callback_url: "  #{pasted} "}) |> render_submit()

      assert_receive {:chatgpt_pasted, ^task_pid, ^pasted}
      html = render_until(view, "Sign-in was cancelled in the browser.")
      assert html =~ "Continue with ChatGPT"
      refute html =~ authorize_url
    end

    test "only one ChatGPT sign-in runs at a time", %{conn: conn} do
      Application.put_env(
        :fermix_web,
        :chatgpt_login_runner,
        waiting_runner(self(), "https://auth.openai.test/authorize")
      )

      {view, _html} = open_codex_card(conn)
      view |> element(~s(button[phx-click="chatgpt_login"])) |> render_click()
      assert_receive {:chatgpt_login_started, _task_pid, _keys}

      assert render_hook(view, "chatgpt_login", %{}) =~ "ChatGPT sign-in is already open."
      refute_receive {:chatgpt_login_started, _task_pid, _keys}, 100
    end

    test "Cancel stops the waiting sign-in", %{conn: conn} do
      Application.put_env(
        :fermix_web,
        :chatgpt_login_runner,
        waiting_runner(self(), "https://auth.openai.test/authorize")
      )

      {view, _html} = open_codex_card(conn)
      view |> element(~s(button[phx-click="chatgpt_login"])) |> render_click()
      assert_receive {:chatgpt_login_started, task_pid, _keys}
      monitor = Process.monitor(task_pid)

      html = view |> element(~s(button[phx-click="chatgpt_cancel"])) |> render_click()

      assert html =~ "ChatGPT sign-in cancelled."
      assert html =~ "Continue with ChatGPT"
      assert_receive {:DOWN, ^monitor, :process, ^task_pid, :killed}
    end

    test "a sign-in with plan usage sets the first listed model, makes OpenAI Codex primary and shows the notice",
         %{conn: conn, tmp_home: tmp_home} do
      Application.put_env(:fermix_web, :model_listing_impl, CodexListing)
      Application.put_env(:fermix_web, :chatgpt_login_runner, signing_in_runner(chatgpt_entry()))

      {view, _html} = open_codex_card(conn)
      view |> element(~s(button[phx-click="chatgpt_login"])) |> render_click()

      html = render_until(view, "OpenAI Codex connected. Its model is now gpt-plan-alpha.")

      assert html =~ "Eligible usage in Fermix uses your ChatGPT plan."
      assert html =~ "mara@example.test · Connected · Using ChatGPT plan"
      assert html =~ ~s(value="gpt-plan-alpha")
      assert PrimaryConfig.primary() == {:ok, :openai_codex}

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "[fermix_core.providers.openai_codex]"
      assert contents =~ ~s(default_model = "gpt-plan-alpha")
      assert contents =~ "primary = true"
      refute contents =~ "providers.chatgpt"
    end

    test "a sign-in with plan usage keeps a model the account lists", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      Application.put_env(:fermix_core, :providers,
        openai_codex: [default_model: "gpt-plan-beta"]
      )

      Application.put_env(:fermix_web, :model_listing_impl, CodexListing)
      Application.put_env(:fermix_web, :chatgpt_login_runner, signing_in_runner(chatgpt_entry()))

      {view, _html} = open_codex_card(conn)
      view |> element(~s(button[phx-click="chatgpt_login"])) |> render_click()
      html = render_until(view, "OpenAI Codex connected.")

      refute html =~ "Its model is now"
      assert PrimaryConfig.primary() == {:ok, :openai_codex}
      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ ~s(default_model = "gpt-plan-beta")
      refute contents =~ "gpt-plan-alpha"
    end

    test "a sign-in with plan usage replaces a model the account does not list", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      Application.put_env(:fermix_core, :providers,
        openai_codex: [default_model: "gpt-5.5-codex"]
      )

      Application.put_env(:fermix_web, :model_listing_impl, CodexListing)
      Application.put_env(:fermix_web, :chatgpt_login_runner, signing_in_runner(chatgpt_entry()))

      {view, _html} = open_codex_card(conn)
      view |> element(~s(button[phx-click="chatgpt_login"])) |> render_click()
      render_until(view, "OpenAI Codex connected. Its model is now gpt-plan-alpha.")

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ ~s(default_model = "gpt-plan-alpha")
      refute contents =~ "gpt-5.5-codex"
    end

    test "a model list that cannot be read is shown and the picker stays open", %{conn: conn} do
      Application.put_env(:fermix_web, :model_listing_impl, CodexListingDown)
      Application.put_env(:fermix_web, :chatgpt_login_runner, signing_in_runner(chatgpt_entry()))

      {view, _html} = open_codex_card(conn)
      view |> element(~s(button[phx-click="chatgpt_login"])) |> render_click()

      html =
        render_until(
          view,
          "OpenAI Codex is connected, but its models could not be listed: unexpected response",
          80
        )

      assert PrimaryConfig.primary() == {:ok, :openai_codex}
      assert html =~ ~s(name="provider_form[default_model]")
      assert Keyword.get(codex_block(), :default_model) == nil
    end

    test "a sign-in without plan usage neither becomes primary nor picks a model", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      entry = chatgpt_entry(%{granted_scopes: ~w(openid profile email offline_access)})

      Application.put_env(
        :fermix_web,
        :chatgpt_login_runner,
        signing_in_runner(entry, :off)
      )

      {view, _html} = open_codex_card(conn)
      view |> element(~s(button[phx-click="chatgpt_login"])) |> render_click()

      html =
        render_until(view, "ChatGPT plan usage is off. Turn it on to use your plan in Fermix.")

      assert has_element?(
               view,
               ~s(button[phx-click="chatgpt_login"]),
               "Turn on ChatGPT plan usage"
             )

      refute html =~ "Eligible usage in Fermix uses your ChatGPT plan."
      refute PrimaryConfig.primary() == {:ok, :openai_codex}

      case File.read(Path.join(tmp_home, "config.toml")) do
        {:ok, contents} -> refute contents =~ "providers.openai_codex"
        {:error, :enoent} -> :ok
      end
    end

    test "a failed sign-in shows the sentence for its reason", %{conn: conn} do
      Application.put_env(:fermix_web, :chatgpt_login_runner, fn _opts ->
        {:error, :callback_timeout}
      end)

      {view, _html} = open_codex_card(conn)
      view |> element(~s(button[phx-click="chatgpt_login"])) |> render_click()

      html =
        render_until(view, "The ChatGPT sign-in timed out before the browser came back.")

      assert html =~ "Start the sign-in again."
      refute html =~ "callback_timeout"
    end

    # A sign-in that meets another Fermix process refreshing or signing in the
    # same account refuses before it spends anything; the flash says to retry
    # rather than showing the reason's atom.
    test "a sign-in refused by a busy profile says to try again", %{conn: conn} do
      Application.put_env(:fermix_web, :chatgpt_login_runner, fn _opts ->
        {:error, :profile_busy}
      end)

      {view, _html} = open_codex_card(conn)
      view |> element(~s(button[phx-click="chatgpt_login"])) |> render_click()

      html = render_until(view, "Try again shortly.")

      assert html =~
               "Another Fermix process is refreshing or signing in to this account. " <>
                 "Try again shortly."

      refute html =~ "profile_busy"
    end

    test "Sign out that ChatGPT confirmed returns the card to Continue", %{conn: conn} do
      Application.put_env(:fermix_web, :model_listing_impl, CodexListing)
      :ok = Store.write("chatgpt", chatgpt_entry())
      Application.put_env(:fermix_web, :chatgpt_logout_runner, signing_out_runner(self(), true))

      {view, _html} = open_codex_card(conn)
      view |> element(~s(button[phx-click="chatgpt_logout"])) |> render_click()

      assert_receive {:chatgpt_logout, []}
      html = render_until(view, "Signed out of ChatGPT.")
      assert html =~ "Continue with ChatGPT"
    end

    test "Sign out that ChatGPT did not confirm says where to disconnect", %{conn: conn} do
      Application.put_env(:fermix_web, :model_listing_impl, CodexListing)
      :ok = Store.write("chatgpt", chatgpt_entry())
      Application.put_env(:fermix_web, :chatgpt_logout_runner, signing_out_runner(self(), false))

      {view, _html} = open_codex_card(conn)
      view |> element(~s(button[phx-click="chatgpt_logout"])) |> render_click()

      assert_receive {:chatgpt_logout, []}
      html = render_until(view, "Signed out on this computer, but ChatGPT")
      assert html =~ "disconnect Fermix in ChatGPT Settings &gt; Security and login."
      assert html =~ "Continue with ChatGPT"
    end

    test "the media pane offers no Codex image backend", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      html = view |> element("button[phx-value-tab=\"media\"]") |> render_click()

      for backend <- ~w(openai xai google) do
        assert has_element?(view, ~s(input[name="image_form[backend]"][value="#{backend}"]))
      end

      refute has_element?(view, ~s(input[name="image_form[backend]"][value="openai_codex"]))
      refute html =~ "Codex sign-in"
      refute html =~ "no API key"
    end
  end

  defp open_codex_card(conn) do
    {:ok, view, _html} = live(conn, "/setup")

    html =
      view
      |> form("form[phx-submit=\"save_provider\"]", provider_form: %{provider: "openai_codex"})
      |> render_change()

    {view, html}
  end

  defp chatgpt_entry(overrides \\ %{}) do
    Map.merge(
      %{
        auth_mode: "oauth_siwc",
        provider: "chatgpt",
        client_id: "oaiapp_W3b",
        subject: "user-sub-w3b",
        account: %{email: "mara@example.test"},
        granted_scopes:
          ~w(openid profile email offline_access resource.invoke chatgpt.tokens.use.direct),
        tokens: %{access_token: "AT-w3b", refresh_token: "RT-w3b"},
        expires_at: DateTime.add(DateTime.utc_now(), 3_600, :second),
        last_refresh: nil,
        status: "ready"
      },
      overrides
    )
  end

  # Stands in for `Auth.ChatGPT.login/1` while it waits for the browser: it
  # opens the link, then takes a pasted address the way the real one does.
  defp waiting_runner(parent, authorize_url) do
    fn opts ->
      send(parent, {:chatgpt_login_started, self(), Keyword.keys(opts)})
      :ok = Keyword.fetch!(opts, :opener).(authorize_url)

      receive do
        {:chatgpt_callback, url} ->
          send(parent, {:chatgpt_pasted, self(), url})
          {:error, :access_denied}
      after
        2_000 -> {:error, :callback_timeout}
      end
    end
  end

  defp signing_in_runner(entry, plan_usage \\ :on) do
    fn opts ->
      :ok = Keyword.fetch!(opts, :opener).("https://auth.openai.test/authorize")
      :ok = Store.write("chatgpt", entry)
      {:ok, %{account: "mara@example.test", plan_usage: plan_usage}}
    end
  end

  defp signing_out_runner(parent, revoked?) do
    fn opts ->
      send(parent, {:chatgpt_logout, opts})
      :ok = Store.delete_provider("chatgpt")
      {:ok, %{revoked: revoked?}}
    end
  end

  defp codex_block do
    :fermix_core
    |> Application.get_env(:providers, [])
    |> Keyword.get(:openai_codex, [])
  end

  describe "Personalization form" do
    test "defaults the timezone field to America/New_York when none is set", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")

      html =
        view
        |> element("button[phx-value-tab=\"personalization\"]")
        |> render_click()

      assert html =~ "America/New_York"
    end

    test "submitting persists name, timezone, and communication style", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")

      view
      |> element("button[phx-value-tab=\"personalization\"]")
      |> render_click()

      view
      |> form("form[phx-submit=\"save_personalization\"]",
        personalization_form: %{
          user_name: "Sujeeth",
          timezone: "Asia/Singapore",
          communication_style: "concise and direct"
        }
      )
      |> render_submit()

      assert render(view) =~ "Personalization saved."

      personalization = Application.get_env(:fermix_core, :personalization, [])
      assert Keyword.get(personalization, :user_name) == "Sujeeth"
      assert Keyword.get(personalization, :timezone) == "Asia/Singapore"
      assert Keyword.get(personalization, :communication_style) == "concise and direct"

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "Sujeeth"
      assert contents =~ "Asia/Singapore"
    end

    test "the personalization pane no longer renders the harness card", %{conn: conn} do
      Application.put_env(:fermix_web, :harness_detector, fn -> harness_detections(true, true) end)

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element("button[phx-value-tab=\"personalization\"]") |> render_click()

      refute html =~ "Allow coding harnesses to run on this machine"
      refute html =~ ~s(name="personalization_form[harness_default_vendor]")
      refute html =~ ~s(name="coding_form[harness_approved]")
    end

    # M106 §8: the line names where proposals arrive: the Fermix app as a
    # place, never its internal word; a DM by its platform's word as before.
    test "the skill-curation line names the Fermix app as a place, a DM as it always did", %{
      conn: conn
    } do
      jobs = Application.fetch_env(:fermix_core, :jobs)
      telegram = Application.fetch_env(:fermix_channels, :telegram)

      on_exit(fn ->
        restore_env(:fermix_core, :jobs, jobs)
        restore_env(:fermix_channels, :telegram, telegram)
      end)

      Application.delete_env(:fermix_channels, :telegram)

      Application.put_env(:fermix_core, :jobs,
        delivery_channels: FermixTestSupport.AppInbox.channels()
      )

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element("button[phx-value-tab=\"personalization\"]") |> render_click()
      assert html =~ "Proposals arrive in the Fermix app."
      refute html =~ "Proposals arrive in companion."

      Application.put_env(:fermix_core, :jobs, delivery_channels: %{})
      Application.put_env(:fermix_channels, :telegram, owner_user_id: "40017")

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element("button[phx-value-tab=\"personalization\"]") |> render_click()
      assert html =~ "Proposals arrive in telegram."
    end

    test "the skill-curation toggle renders checked by default and names the destination", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element("button[phx-value-tab=\"personalization\"]") |> render_click()

      assert html =~ "Suggest new skills from tasks you repeat"
      assert html =~ ~s(name="personalization_form[skill_curation_enabled]")
      assert html =~ ~s(data-skill-curation="true")
      # No channel owner configured in the test home -> the honest fallback.
      assert html =~ "/skills proposals"
    end

    test "declining skill curation persists enabled=false; re-accepting deletes the key", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      {:ok, view, _html} = live(conn, "/setup")
      view |> element("button[phx-value-tab=\"personalization\"]") |> render_click()

      view
      |> form("form[phx-submit=\"save_personalization\"]",
        personalization_form: %{skill_curation_enabled: "false"}
      )
      |> render_submit()

      html = render(view)
      assert html =~ "Personalization saved."
      # The Scheduler is a child-absent gate, so the change offers a restart.
      assert html =~ "Apply &amp; restart"

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "[fermix_core.skill_curation]"
      assert contents =~ "enabled = false"

      # Re-accepting writes NOTHING — the default is already true.
      view
      |> form("form[phx-submit=\"save_personalization\"]",
        personalization_form: %{skill_curation_enabled: "true"}
      )
      |> render_submit()

      refute File.read!(Path.join(tmp_home, "config.toml")) =~ "[fermix_core.skill_curation]"
    end

    test "the Personalization card draws no open-loops switch", %{conn: conn} do
      Application.put_env(:fermix_core, :open_loops, [])

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element("button[phx-value-tab=\"personalization\"]") |> render_click()

      # The switch is the app's (Settings, Personality) and the terminal setup
      # question's. This page draws neither the switch nor its sentence.
      assert html =~ "Suggest new skills from tasks you repeat"
      refute html =~ "open_loops"
      refute html =~ "data-open-loops"
      refute html =~ "Check in on things you plan to do by a date"
    end

    test "a save of Personalization leaves open loops off when they were off", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      Application.put_env(:fermix_core, :open_loops, enabled: false)

      {:ok, view, _html} = live(conn, "/setup")
      view |> element("button[phx-value-tab=\"personalization\"]") |> render_click()

      view
      |> form("form[phx-submit=\"save_personalization\"]",
        personalization_form: %{user_name: "Ilse Varga"}
      )
      |> render_submit()

      assert render(view) =~ "Personalization saved."

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "[fermix_core.open_loops]\nenabled = false"
    end

    test "a posted open-loops value is not read", %{conn: conn, tmp_home: tmp_home} do
      Application.put_env(:fermix_core, :open_loops, [])

      {:ok, view, _html} = live(conn, "/setup")
      view |> element("button[phx-value-tab=\"personalization\"]") |> render_click()

      html =
        render_submit(view, "save_personalization", %{
          "personalization_form" => %{
            "user_name" => "Ilse Varga",
            "open_loops_enabled" => "false"
          }
        })

      assert html =~ "Personalization saved."
      # Nothing that needs a restart changed, so none is offered.
      refute html =~ "Apply &amp; restart"
      refute File.read!(Path.join(tmp_home, "config.toml")) =~ "[fermix_core.open_loops]"
    end
  end

  describe "Coding Agents form" do
    test "coding pane renders detected vendor CLIs and their auth state", %{conn: conn} do
      Application.put_env(:fermix_web, :harness_detector, fn ->
        harness_detections(true, false)
      end)

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element("button[phx-value-tab=\"coding\"]") |> render_click()

      assert html =~ "Coding harnesses"
      assert html =~ "codex 1.0.0 · sign-in found"
      assert html =~ "not installed"
      # The cloud rail is off this release — a static note, no cloud control.
      assert html =~ "Cloud runs (Codex cloud) are off in this release"
    end

    # M98 D10: an agent whose last run failed to sign in reads signed out, in
    # the words doctor uses, until a check sees its sign-in file change.
    test "coding pane names an agent whose last run failed to sign in", %{conn: conn} do
      prior = Application.get_env(:fermix_web, :harness_sign_in_marks)
      on_exit(fn -> restore_env(:fermix_web, :harness_sign_in_marks, prior) end)

      Application.put_env(:fermix_web, :harness_detector, fn ->
        harness_detections(true, false)
      end)

      Application.put_env(:fermix_web, :harness_sign_in_marks, fn ->
        {:ok, %{"codex" => %{run_id: "hr_0a1b2c3d4e5f"}}}
      end)

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element("button[phx-value-tab=\"coding\"]") |> render_click()

      assert html =~ "codex 1.0.0 · signed out (a run failed to sign in)"
    end

    test "coding pane shows the CLI dropdown when both CLIs are detected", %{
      conn: conn
    } do
      Application.put_env(:fermix_web, :harness_detector, fn -> harness_detections(true, true) end)

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element("button[phx-value-tab=\"coding\"]") |> render_click()

      assert html =~ ~s(name="coding_form[harness_default_vendor]")
    end

    test "coding pane still shows the CLI dropdown with a single detected CLI", %{
      conn: conn
    } do
      Application.put_env(:fermix_web, :harness_detector, fn ->
        harness_detections(true, false)
      end)

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element("button[phx-value-tab=\"coding\"]") |> render_click()

      # The dropdown doubles as the vendor/auth status display, so it renders
      # whenever any CLI is installed; the uninstalled vendor is a disabled option.
      assert html =~ ~s(name="coding_form[harness_default_vendor]")
      assert html =~ "not installed"
    end

    test "coding pane disables the consent toggle and prompts to install when no CLI is detected",
         %{conn: conn} do
      Application.put_env(:fermix_web, :harness_detector, fn ->
        harness_detections(false, false)
      end)

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element("button[phx-value-tab=\"coding\"]") |> render_click()

      refute html =~ ~s(name="coding_form[harness_default_vendor]")
      refute html =~ ~s(name="coding_form[harness_approved]")
      assert html =~ "No coding CLI detected"
      assert html =~ "disabled"
      refute has_element?(view, "[data-harness-none] input[checked]")
    end

    # A new home has the approval on before any coding CLI is there.
    test "coding pane shows a consent that is on where no CLI is detected", %{conn: conn} do
      Application.put_env(:fermix_core, :harness, approved: true)

      Application.put_env(:fermix_web, :harness_detector, fn ->
        harness_detections(false, false)
      end)

      {:ok, view, _html} = live(conn, "/setup")
      view |> element("button[phx-value-tab=\"coding\"]") |> render_click()
      assert has_element?(view, "[data-harness-none] input[checked][disabled]")
    end

    test "selecting a harness default vendor persists it to config", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      Application.put_env(:fermix_web, :harness_detector, fn -> harness_detections(true, true) end)

      {:ok, view, _html} = live(conn, "/setup")
      view |> element("button[phx-value-tab=\"coding\"]") |> render_click()

      view
      |> form("form[phx-submit=\"save_coding\"]",
        coding_form: %{harness_default_vendor: "codex"}
      )
      |> render_submit()

      assert render(view) =~ "Coding harnesses saved."

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "default_vendor"
      assert contents =~ "codex"
    end

    test "coding pane renders the first-use consent toggle and status", %{conn: conn} do
      Application.put_env(:fermix_web, :harness_detector, fn ->
        harness_detections(true, false)
      end)

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element("button[phx-value-tab=\"coding\"]") |> render_click()

      assert html =~ "Allow coding harnesses to run on this machine"
      assert html =~ ~s(name="coding_form[harness_approved]")
      assert html =~ "Off. Fermix starts no coding run from your chats or jobs."
    end

    test "toggling harness consent on persists approved=true to this computer's machine file", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      Application.put_env(:fermix_web, :harness_detector, fn ->
        harness_detections(true, false)
      end)

      {:ok, view, _html} = live(conn, "/setup")
      view |> element("button[phx-value-tab=\"coding\"]") |> render_click()

      view
      |> form("form[phx-submit=\"save_coding\"]",
        coding_form: %{harness_approved: "true"}
      )
      |> render_submit()

      html = render(view)
      assert html =~ "Coding harnesses saved."
      # Consent gates whether the harness section renders in the (per-profile
      # cached) runtime prompt, so granting it offers the restart (design §23.4).
      assert html =~ "Apply &amp; restart"

      # The approval is this computer's own (M98 D5).
      assert File.read!(Path.join(tmp_home, "machine.toml")) =~ "approved = true"
      refute File.read!(Path.join(tmp_home, "config.toml")) =~ "approved"
    end
  end

  # The computer use row of the setup page's doctor is the setup surface of a
  # Linux install, where nothing is granted: the two booleans say whether this
  # session's pixel route serves screenshots, and the pointer and keys. On Linux
  # the card shows the doctor's Linux rows under its sentence, the rows the Linux
  # app's pane shows, and the sentence names the row below that says why and that
  # controls still work; it never says "granted", gives macOS steps or asks for a
  # `fermix` command there, and offers no grant button.
  describe "the doctor's computer use row" do
    @controls "Controls still work wherever the accessibility bus answers."
    # A `fermix` verb is what the CLI's user types, never what the setup page asks
    # of its owner (the copy gate's rule for the management surfaces).
    @fermix_command ~r/\bfermix\s+[a-z]/

    test "Linux on X11 with both halves names the X server, not a grant", %{conn: conn} do
      html = computer_use_card(conn, linux_probe())

      assert_card(html, "Screen capture and input control go through this session's X server.")
      refute html =~ "granted"
      refute html =~ "Grant macOS permissions"
    end

    test "Linux on GNOME Wayland with both halves names the portal", %{conn: conn} do
      probe = linux_probe(display_server: "wayland", pixel_route: route("portal"))
      html = computer_use_card(conn, probe)

      assert_card(
        html,
        "Screen capture and input control go through GNOME's desktop portal, which " <>
          "asks on first use."
      )
    end

    test "Linux on X11 without input names the x11 pixels row", %{conn: conn} do
      html = computer_use_card(conn, linux_probe(input_control: false))

      assert_card(
        html,
        "Input control is not available: the X11 pixel route needs XTEST and the " <>
          "keyboard map, and the x11 pixels row below says what this session has. " <>
          @controls
      )

      refute html =~ "silently dropped"
      refute html =~ "Grant macOS permissions"
    end

    test "Linux on X11 with no X endpoint names the x11 pixels row", %{conn: conn} do
      probe = linux_probe(screen_capture: false, input_control: false, x11_pixels: nil)
      html = computer_use_card(conn, probe)

      assert_card(
        html,
        "Screen capture and input control are not available: the x11 pixels row below " <>
          "says why. " <> @controls
      )
    end

    # A stored no refuses screenshots, and on Wayland a point comes only from a
    # screenshot, so nothing can be aimed by point; keys and controls still act.
    test "Linux with a stored Screenshot no names the kept no and its reset", %{conn: conn} do
      probe =
        linux_probe(
          display_server: "wayland",
          screen_capture: false,
          pixel_route: route("portal"),
          portal: %{running: true, version: nil, registry: true, screenshot_permission: "no"}
        )

      html = computer_use_card(conn, probe)

      assert_card(
        html,
        "Screen capture is not available: the desktop keeps a \"no\" for Fermix's " <>
          "screenshots, so nothing can be aimed by point until the command in the portal " <>
          "screenshot row below resets it. Keys and typing still work, and controls " <>
          "wherever the accessibility bus answers."
      )

      refute html =~ "Screen Recording"
      refute html =~ "Grant macOS permissions"
    end

    test "Linux with no pixel route names the pixel route row", %{conn: conn} do
      none = %{route("none") | cause: "unsupported_desktop", desktop: "kde"}

      probe =
        linux_probe(
          display_server: "wayland",
          screen_capture: false,
          input_control: false,
          pixel_route: none
        )

      html = computer_use_card(conn, probe)

      assert_card(
        html,
        "Screen capture and input control are not available: this session has no " <>
          "pixel route, and the pixel route row below says why. " <> @controls
      )

      refute html =~ "1.18"
    end

    # A probe with no route named (an older helper), and a stored no with input
    # refused too, a state the helper never reports, still read true.
    test "Linux with no cause this page reads names the rows below", %{conn: conn} do
      older =
        linux_probe(
          display_server: "wayland",
          screen_capture: false,
          input_control: false,
          pixel_route: nil
        )

      assert_card(
        computer_use_card(conn, older),
        "Screen capture and input control are not available: the rows below say why. " <>
          @controls
      )

      refused =
        linux_probe(
          display_server: "wayland",
          screen_capture: false,
          input_control: false,
          pixel_route: route("portal"),
          portal: %{running: true, version: nil, registry: true, screenshot_permission: "no"}
        )

      assert_card(
        computer_use_card(conn, refused),
        "Screen capture and input control are not available: the desktop keeps a \"no\" for " <>
          "Fermix's screenshots, so nothing can be aimed by point until the command in the " <>
          "portal screenshot row below resets it. " <> @controls
      )
    end

    # The card draws the doctor's Linux rows itself, in the doctor's order, so the
    # sentence above can name them; they are the rows the Linux app's pane shows.
    test "a Linux probe shows the doctor's Linux rows under the sentence, in order", %{
      conn: conn
    } do
      probe =
        linux_probe(
          display_server: "wayland",
          screen_capture: false,
          pixel_route: route("portal"),
          portal: %{running: true, version: nil, registry: true, screenshot_permission: "no"}
        )

      html = computer_use_card(conn, probe)
      rows = Checks.linux_computer_use_rows({:ok, Map.put(probe, :state, :probed)})

      assert length(rows) > 5
      assert row_names(html) == Enum.map(rows, & &1.name)
      for row <- rows, do: assert(html =~ escaped(row.detail), row.name)
      assert html =~ "pixel route"
    end

    test "a macOS probe shows no rows under its sentence", %{conn: conn} do
      for probe <- [
            %{platform: "macos", screen_capture: false, input_control: false},
            %{screen_capture: true, input_control: true}
          ] do
        assert row_names(computer_use_card(conn, probe)) == [], inspect(probe)
      end
    end

    # The rule bites: a sentence that asks the owner for a `fermix` command fails it.
    test "the card's sentences are held to the fermix command rule" do
      assert Regex.match?(@fermix_command, "the fermix doctor rows say why")
      refute Regex.match?(@fermix_command, "Fermix works by controls alone")
    end

    # The Mac's sentences name its panes and offer its grant, word for word, and a
    # probe that names no system reads as one.
    test "macOS and a probe with no platform are unchanged, word for word", %{conn: conn} do
      cases = [
        {%{platform: "macos", screen_capture: true, input_control: true},
         "Screen capture and input control are granted.", false},
        {%{platform: "macos", screen_capture: true, input_control: false},
         "Input control isn't granted; clicks and keystrokes are silently dropped. On macOS, " <>
           "grant Accessibility in System Settings → Privacy & Security.", true},
        {%{platform: "macos", screen_capture: false, input_control: true},
         "Screen capture isn't granted. On macOS, grant Screen Recording in System Settings → " <>
           "Privacy & Security.", true},
        {%{screen_capture: false, input_control: false},
         "Screen capture isn't granted. On macOS, grant Screen Recording in System Settings → " <>
           "Privacy & Security.", false}
      ]

      for {probe, sentence, grant?} <- cases do
        html = computer_use_card(conn, probe)
        assert html =~ escaped(sentence), inspect(probe)
        assert html =~ "Grant macOS permissions" == grant?, inspect(probe)
      end
    end

    defp computer_use_card(conn, probe) do
      Application.put_env(:fermix_web, :computer_use_permissions_impl, fn ->
        {:ok, Map.put(probe, :state, :probed)}
      end)

      Req.Test.set_req_test_to_shared()
      stub_setup_doctor_probe()

      Application.put_env(:fermix_web, :doctor_probe_opts,
        req_options: [plug: {Req.Test, :setup_doctor_probe}]
      )

      {:ok, view, _html} = live(conn, "/setup?tab=doctor")
      html = view |> element("button", "Run probe") |> render_click()

      # The row alone: the doctor's computer use block, to the end of its section.
      [_before, block] = String.split(html, ~s|<h3 class="font-semibold">Computer use</h3>|)
      block |> String.split("</section>") |> hd()
    end

    # The sentence is on the card, and held to the copy rules the doctor's rows
    # obey: no version, no helper name, no wire token.
    defp assert_card(html, sentence) do
      assert html =~ escaped(sentence)
      assert Copy.violations(sentence, :prose) == []
      refute Regex.match?(@fermix_command, sentence), "asks for a fermix command: #{sentence}"
      refute sentence =~ "compux"
    end

    # The names of the rows the card draws, in order.
    defp row_names(html) do
      ~r|<p class="font-medium">([^<]*)</p>|
      |> Regex.scan(html, capture: :all_but_first)
      |> List.flatten()
    end

    defp route(word), do: %{route: word, cause: nil, desktop: nil, interface: nil}

    # Every fact a Linux helper reports, since the card draws the rows that read them.
    defp linux_probe(overrides \\ []) do
      Map.merge(
        %{
          platform: "linux",
          display_server: "x11",
          screen_capture: true,
          input_control: true,
          display_adopted: false,
          x11_pixels: %{xtest: true, keymap: true},
          portal: %{running: true, version: nil, registry: false, screenshot_permission: "unset"},
          accessibility_bus: %{state: "answering", applications: 4, cause: nil, detail: nil},
          accessibility_packages: %{source: "dpkg", at_spi2_core: nil, atk_bridge: nil},
          toolkit_notes: [],
          pixel_route: route("x11")
        },
        Map.new(overrides)
      )
    end
  end

  describe "doctor probes" do
    test "run probe returns immediately while provider and channel probes finish async", %{
      conn: conn
    } do
      Req.Test.set_req_test_to_shared()
      stub_setup_doctor_probe()

      Application.put_env(:fermix_core, :providers,
        openai: [api_key: "sk-live-test", default_model: "gpt-5.5"]
      )

      Application.put_env(:fermix_channels, :telegram,
        enabled: true,
        bot_token: "telegram-token",
        owner_user_id: "111",
        allowed_user_ids: ["111"],
        req_options: [plug: {Req.Test, :setup_doctor_probe}]
      )

      Application.put_env(:fermix_web, :doctor_probe_opts,
        req_options: [plug: {Req.Test, :setup_doctor_probe}]
      )

      {:ok, view, _html} = live(conn, "/setup")
      view |> element("button[phx-value-tab=\"doctor\"]") |> render_click()

      html = view |> element("button", "Run probe") |> render_click()

      assert html =~ "Provider probe is running."
      assert html =~ "Probe running"

      # The provider and channel probes are INDEPENDENTLY async and land in either
      # order, so waiting on one and asserting the other is a race: on a loaded
      # runner the channel probe arrives first and the provider assertion fires
      # against a view that has not received it yet (observed on macos-arm64 CI,
      # green on the same commit in another run). Wait for each signal on its own —
      # the view's state is cumulative, so the last render carries both.
      render_until(view, "openai gpt-5.5 responded")
      html = render_until(view, "bot @fermix_test authenticated")

      assert html =~ "openai gpt-5.5 responded"
      assert html =~ "bot @fermix_test authenticated"
    end

    test "run probe reports stale stored auth tokens", %{conn: conn} do
      Req.Test.set_req_test_to_shared()
      stub_setup_doctor_probe()

      # OpenAI Codex's sign-in lives under the `chatgpt` profile.
      :ok =
        Store.write(
          "chatgpt",
          chatgpt_entry(%{expires_at: DateTime.add(DateTime.utc_now(), -7200, :second)})
        )

      Application.put_env(:fermix_core, :providers,
        openai: [api_key: "sk-live-test", default_model: "gpt-5.5"]
      )

      Application.put_env(:fermix_web, :doctor_probe_opts,
        req_options: [plug: {Req.Test, :setup_doctor_probe}]
      )

      {:ok, view, _html} = live(conn, "/setup")
      view |> element("button[phx-value-tab=\"doctor\"]") |> render_click()

      html = view |> element("button", "Run probe") |> render_click()

      assert html =~ "Auth tokens"
      assert html =~ "Reconnect needed: chatgpt"
    end
  end

  describe "restart" do
    test "Doctor step offers Apply & restart; in dev it reports no supervised service", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/setup")

      html = view |> element("button[phx-value-tab=\"doctor\"]") |> render_click()
      assert html =~ "Apply &amp; restart"

      html = view |> element("button", "Apply & restart") |> render_click()
      assert html =~ "Nothing to restart from here"
    end

    # Always On setup §9: the Mac app's engine (launchd), Fermix's own systemd
    # unit and a `fermix service` install each bring Fermix back, so the button
    # restarts there, where it once said there was nothing to restart.
    test "Apply & restart restarts an engine that starts again by itself", %{conn: conn} do
      test = self()
      restarts = Application.fetch_env(:fermix_web, :restarts_itself)
      stop = Application.fetch_env(:fermix_web, :restart_stop)
      Application.put_env(:fermix_web, :restarts_itself, fn -> true end)
      Application.put_env(:fermix_web, :restart_stop, fn -> send(test, :restart_stopped) end)

      on_exit(fn ->
        restore_env(:fermix_web, :restarts_itself, restarts)
        restore_env(:fermix_web, :restart_stop, stop)
      end)

      {:ok, view, _html} = live(conn, "/setup")
      view |> element("button[phx-value-tab=\"doctor\"]") |> render_click()

      html = view |> element("button", "Apply & restart") |> render_click()
      assert html =~ "Restarting Fermix"
      refute html =~ "Nothing to restart from here"

      # The restart's own timer is delivered by hand rather than waited out.
      send(view.pid, :perform_restart)
      assert_receive :restart_stopped
    end

    test "saving channels keeps an inline restart action visible", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")
      view |> element("button[phx-value-tab=\"channels\"]") |> render_click()

      html =
        view
        |> form("form[phx-submit=\"save_channels\"]",
          channels_form: %{
            telegram_bot_token: "bot-token",
            telegram_owner_user_id: "111"
          }
        )
        |> render_submit()

      assert html =~ "Channels saved."
      assert html =~ "Apply &amp; restart"
      assert html =~ ~s(phx-click="apply_restart")
    end

    test "saving sandbox settings keeps an inline restart action visible", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")
      view |> element("button[phx-value-tab=\"sandbox\"]") |> render_click()

      html =
        view
        |> form("form[phx-submit=\"save_sandbox\"]",
          sandbox_form: %{
            mode: "standard",
            profile: "assistant",
            env_allow: "FERMIX_ALLOWED"
          }
        )
        |> render_submit()

      assert html =~ "Sandbox saved."
      assert html =~ "Apply &amp; restart"
      assert html =~ ~s(phx-click="apply_restart")
    end
  end

  describe "notification banner" do
    test "styles errors and successes distinctly and no longer nags about restart", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")
      view |> element("button[phx-value-tab=\"plugins\"]") |> render_click()

      error_html =
        view
        |> element(~s|button[phx-click="plugin_enable"][phx-value-name="google_calendar"]|)
        |> render_click()

      assert error_html =~ "Save a Google OAuth client first"
      assert error_html =~ ~s(role="alert")
      assert error_html =~ "bg-error"
      assert error_html =~ "hero-x-circle"

      view
      |> element(~s|button[phx-click="open_oauth_modal"][phx-value-provider="google"]|)
      |> render_click()

      ok_html =
        view
        |> form("#oauth-client-form-google",
          oauth_client_form: %{
            client_id: "123.apps.googleusercontent.com",
            client_secret: "desktop-secret",
            redirect_port: "1455"
          }
        )
        |> render_submit()

      assert ok_html =~ "Google OAuth client saved."
      assert ok_html =~ ~s(role="status")
      assert ok_html =~ "bg-success"
      assert ok_html =~ "hero-check-circle"
      refute ok_html =~ "Changes need a restart to take effect"
    end
  end

  describe "plugin catalog" do
    setup %{tmp_home: tmp_home} do
      DistFetcherStub.init()
      DistVerifierStub.init()

      on_exit(fn ->
        DistFetcherStub.cleanup()
        DistVerifierStub.cleanup()
      end)

      %{fixtures: Path.join(tmp_home, "fixtures")}
    end

    test "renders available catalog plugins with branding and the static catalog line", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      entry =
        fixtures
        |> wire_catalog_plugin("hackerdemo", "1.0.0")
        |> Map.merge(%{
          "description" => "Demo news reader from the catalog",
          "logo" => %{"mime" => "image/png", "data_base64" => Base.encode64("png-bytes")}
        })

      seed_catalog(tmp_home, [entry])

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      assert html =~ ~s(data-catalog-name="hackerdemo")
      assert html =~ "Available"
      assert html =~ "Demo news reader from the catalog"
      assert html =~ "data:image/png;base64,#{Base.encode64("png-bytes")}"

      refute html =~ "Available from the catalog"
      refute html =~ "Plugin catalog ships with Fermix"
      refute html =~ ~s(phx-click="catalog_refresh")
      refute html =~ "coming later"
    end

    test "enable on a catalog plugin installs from the index then enables", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      entry = wire_catalog_plugin(fixtures, "hackerdemo", "1.0.0")
      seed_catalog(tmp_home, [entry])

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      html =
        view
        |> element(~s|button[phx-click="plugin_enable"][phx-value-name="hackerdemo"]|)
        |> render_click()

      assert html =~ "Installing hackerdemo"

      html = render_until_enabled(view)
      assert html =~ ~s(data-plugin-name="hackerdemo")
      refute html =~ ~s(data-catalog-name="hackerdemo")

      plugins = Application.get_env(:fermix_core, :plugins, [])
      assert "hackerdemo" in Keyword.get(plugins, :enabled, [])
    end

    test "a download failure surfaces per-stage prose", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      entry = wire_catalog_plugin(fixtures, "hackerdemo", "1.0.0")
      url = "https://example.com/hackerdemo-1.0.0.tar.gz"
      DistFetcherStub.set(url, {:error, {:download_failed, :nxdomain, url}})
      seed_catalog(tmp_home, [entry])

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      view
      |> element(~s|button[phx-click="plugin_enable"][phx-value-name="hackerdemo"]|)
      |> render_click()

      html = render_until(view, "download failed (network)")
      assert html =~ "hackerdemo install failed"
    end

    test "a checksum mismatch refuses the install and never enables", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      entry =
        wire_catalog_plugin(fixtures, "hackerdemo", "1.0.0", index_sha: String.duplicate("f", 64))

      seed_catalog(tmp_home, [entry])

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      view
      |> element(~s|button[phx-click="plugin_enable"][phx-value-name="hackerdemo"]|)
      |> render_click()

      html = render_until(view, "checksum mismatch")
      assert html =~ "refusing"
      # Still a catalog card, never an installed one; nothing enabled.
      assert html =~ ~s(data-catalog-name="hackerdemo")
      refute html =~ ~s(data-plugin-name="hackerdemo")
      plugins = Application.get_env(:fermix_core, :plugins, [])
      refute "hackerdemo" in Keyword.get(plugins, :enabled, [])
    end

    test "a missing cosign binary reports a cosign-specific message, not a bad signature", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      entry = wire_catalog_plugin(fixtures, "hackerdemo", "1.0.0")
      # Download + checksum pass; the verifier reports cosign is absent. This is an
      # environment problem, not an invalid signature — the prose must say so.
      DistVerifierStub.fail("hackerdemo", "1.0.0", :cosign_not_installed)
      seed_catalog(tmp_home, [entry])

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      view
      |> element(~s|button[phx-click="plugin_enable"][phx-value-name="hackerdemo"]|)
      |> render_click()

      html = render_until(view, "cosign not found")
      assert html =~ "hackerdemo install failed"
      refute html =~ "signature invalid"
      # Never enabled; still a catalog card.
      assert html =~ ~s(data-catalog-name="hackerdemo")
      plugins = Application.get_env(:fermix_core, :plugins, [])
      refute "hackerdemo" in Keyword.get(plugins, :enabled, [])
    end

    test "an incompatible catalog plugin renders greyed without an enable action", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      entry =
        fixtures
        |> wire_catalog_plugin("needs_core", "1.0.0")
        |> put_in(["versions", Access.at(0), "min_core_version"], "9.9.9")

      seed_catalog(tmp_home, [entry])

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      assert html =~ ~s(data-catalog-name="needs_core")
      assert html =~ "Incompatible"
      assert html =~ "needs Fermix"
      assert html =~ "9.9.9"
      assert html =~ "update Fermix."
      refute html =~ "fermix upgrade"

      refute has_element?(
               view,
               ~s|button[phx-click="plugin_enable"][phx-value-name="needs_core"]|
             )
    end

    test "installing a name missing from the catalog points at updating Fermix", %{
      conn: conn,
      tmp_home: tmp_home
    } do
      seed_catalog(tmp_home, [])

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      render_click(view, "plugin_enable", %{"name" => "ghost"})

      html = render_until(view, "ghost install failed")
      assert html =~ "not in the plugin catalog; update Fermix to get the latest catalog."
    end

    test "an installed github-provider plugin renders a GitHub client form that persists", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      install_github_plugin(tmp_home, fixtures)

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      assert html =~ ~s(data-plugin-group="github")

      modal_html =
        view
        |> element(~s|button[phx-click="open_oauth_modal"][phx-value-provider="github"]|)
        |> render_click()

      assert modal_html =~ ~s(id="oauth-client-form-github")
      # github default redirect port pre-fills the form.
      assert modal_html =~ ~s(value="1457")

      html =
        view
        |> form("#oauth-client-form-github",
          oauth_client_form: %{client_id: "Iv1.github-client", client_secret: "gh-secret"}
        )
        |> render_submit()

      assert html =~ "GitHub OAuth client saved."
      github = PluginConfig.oauth_provider("github")
      assert Keyword.get(github, :client_id) == "Iv1.github-client"
      assert Keyword.get(github, :client_secret) == "gh-secret"
    end

    # GitHub gives no email for an account that keeps it private, and Notion, X
    # and Tesla give none at all: the sign-in is there to forget all the same.
    test "a sign-in that names no account can be disconnected", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      install_github_plugin(tmp_home, fixtures)
      Application.put_env(:fermix_core, :plugins, enabled: ["github"])
      client = [client_id: "Iv1.invented", client_secret: "invented-secret"]
      Application.put_env(:fermix_core, :oauth, %{"github" => client})
      disconnect = ~s|button[phx-click="plugin_disconnect"][phx-value-name="github"]|

      refute conn |> open_plugins() |> has_element?(disconnect)

      {:ok, plugin} = PluginRegistry.find("github")
      profile = PluginConfig.auth_profile(plugin)

      :ok =
        Store.write(profile, %{
          auth_mode: "oauth_pkce",
          provider: "github",
          tokens: %{access_token: "AT-invented", refresh_token: nil},
          scopes: ["repo"],
          expires_at: nil,
          last_refresh: nil
        })

      view = open_plugins(conn)
      assert view |> element(disconnect) |> render_click() =~ "Plugin disconnected."
      assert {:error, _absent} = Store.read(profile)
      refute has_element?(view, disconnect)
    end

    test "a catalog-only github plugin renders a GitHub client form that persists", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      entry =
        wire_catalog_plugin(fixtures, "github", "1.0.0",
          auth_type: "oauth2",
          auth_provider: "github"
        )

      seed_catalog(tmp_home, [entry])

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      # Nothing installed: the provider group renders the client form plus the
      # plugin's Connect card together (the catalog card lives inside the group,
      # not split off into the bottom catalog list).
      assert html =~ ~s(data-plugin-group="github")
      assert html =~ ~s(data-catalog-name="github")
      refute html =~ ~s(data-plugin-name="github")
      refute html =~ "Used when connecting GitHub"

      modal_html =
        view
        |> element(~s|button[phx-click="open_oauth_modal"][phx-value-provider="github"]|)
        |> render_click()

      assert modal_html =~ ~s(id="oauth-client-form-github")

      html =
        view
        |> form("#oauth-client-form-github",
          oauth_client_form: %{client_id: "Iv1.github-client", client_secret: "gh-secret"}
        )
        |> render_submit()

      assert html =~ "GitHub OAuth client saved."
      github = PluginConfig.oauth_provider("github")
      assert Keyword.get(github, :client_id) == "Iv1.github-client"
      assert Keyword.get(github, :client_secret) == "gh-secret"
    end

    # Tesla is the one regional provider: the chosen region is the
    # token-exchange audience and the Fleet API host, and Tesla refuses a
    # mismatch with 421 only after sign-in. So it is picked here, in the same
    # form as the client id and secret, and never defaulted.
    test "the tesla client form renders the region picker with nothing chosen", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      {_view, modal_html} = open_tesla_client_modal(conn, tmp_home, fixtures)

      assert modal_html =~ ~s(name="oauth_client_form[region]")
      assert modal_html =~ "Region"

      assert modal_html =~
               ~r{<option value="" selected="">\s*Choose the account&#39;s region\s*</option>}

      assert modal_html =~ ~r{<option value="na"[^>]*>\s*North America and Asia-Pacific\s*<}
      assert modal_html =~ ~r{<option value="eu"[^>]*>\s*Europe, Middle East and Africa\s*<}
      refute modal_html =~ ~r{<option value="(na|eu)" selected}
    end

    test "a client form for a provider with one region renders no region picker", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      entry =
        wire_catalog_plugin(fixtures, "github", "1.0.0",
          auth_type: "oauth2",
          auth_provider: "github"
        )

      seed_catalog(tmp_home, [entry])

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      modal_html =
        view
        |> element(~s|button[phx-click="open_oauth_modal"][phx-value-provider="github"]|)
        |> render_click()

      assert modal_html =~ ~s(id="oauth-client-form-github")
      refute modal_html =~ "oauth_client_form[region]"
      refute modal_html =~ "Choose the account"
    end

    test "saving a chosen region persists it and keeps the stored secret and redirect uri", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      Application.put_env(:fermix_core, :oauth, %{
        "tesla" => [
          client_type: "desktop_public_pkce",
          client_id: "tesla-client",
          client_secret: "tesla-secret",
          redirect_uri: "https://fermix.ai/api/integrations/tesla/callback"
        ]
      })

      {view, _modal_html} = open_tesla_client_modal(conn, tmp_home, fixtures)

      html =
        view
        |> form("#oauth-client-form-tesla", oauth_client_form: %{region: "eu"})
        |> render_submit()

      assert html =~ "Tesla OAuth client saved."

      tesla = PluginConfig.oauth_provider("tesla")
      assert Keyword.get(tesla, :region) == "eu"
      assert Keyword.get(tesla, :client_id) == "tesla-client"
      assert Keyword.get(tesla, :client_secret) == "tesla-secret"

      assert Keyword.get(tesla, :redirect_uri) ==
               "https://fermix.ai/api/integrations/tesla/callback"
    end

    test "saving a tesla client with no region names the region as the fix", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      {view, _modal_html} = open_tesla_client_modal(conn, tmp_home, fixtures)

      html =
        view
        |> form("#oauth-client-form-tesla",
          oauth_client_form: %{client_id: "tesla-client", client_secret: "tesla-secret"}
        )
        |> render_submit()

      assert html =~ "Choose the account&#39;s region for the Tesla sign-in client."
      assert PluginConfig.oauth_provider("tesla") == []
    end

    # A region the picker does not offer can only come from a hand-edited
    # config.toml. Leaving the picker blank carries that stored value forward,
    # and the refusal names it rather than quietly substituting a default.
    test "a stored region the picker does not offer is refused by name", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      Application.put_env(:fermix_core, :oauth, %{
        "tesla" => [
          client_type: "desktop_public_pkce",
          client_id: "tesla-client",
          client_secret: "tesla-secret",
          region: "apac"
        ]
      })

      {view, modal_html} = open_tesla_client_modal(conn, tmp_home, fixtures)

      refute modal_html =~ ~r{<option value="(na|eu)" selected}

      html =
        view
        |> form("#oauth-client-form-tesla", oauth_client_form: %{})
        |> render_submit()

      assert html =~ "Tesla has no region named apac."
    end

    test "a stored region renders as the chosen option", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      Application.put_env(:fermix_core, :oauth, %{
        "tesla" => [
          client_type: "desktop_public_pkce",
          client_id: "tesla-client",
          client_secret: "tesla-secret",
          region: "eu"
        ]
      })

      {_view, modal_html} = open_tesla_client_modal(conn, tmp_home, fixtures)

      assert modal_html =~ ~r{<option value="eu" selected="">}
      refute modal_html =~ ~r{<option value="" selected}
      refute modal_html =~ ~r{<option value="na" selected}
    end

    test "an unconfigured github card routes Connect to the modal and still guards direct auth",
         %{
           conn: conn,
           tmp_home: tmp_home,
           fixtures: fixtures
         } do
      parent = self()

      Application.put_env(:fermix_web, :plugin_auth_runner, fn name, _opts ->
        send(parent, {:unexpected_plugin_auth, name})
        {:error, :unexpected_auth_start}
      end)

      install_github_plugin(tmp_home, fixtures)

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      # The single github card folds in the OAuth client: Connect opens the modal
      # rather than starting auth against a not-yet-configured client.
      modal_html =
        view
        |> element(~s|button[phx-click="open_oauth_modal"][phx-value-provider="github"]|)
        |> render_click()

      assert modal_html =~ "Connect GitHub"
      assert modal_html =~ ~s(id="oauth-client-form-github")

      # The server-side pre-flight still refuses a direct enable without a client.
      guard_html = render_click(view, "plugin_enable", %{"name" => "github"})
      assert guard_html =~ "Save a GitHub OAuth client first, then connect GitHub."
      refute_receive {:unexpected_plugin_auth, _name}, 50
    end

    test "an installed version marked yanked warns loud on the card", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      entry = wire_catalog_plugin(fixtures, "demo", "1.0.0")
      opts = seed_catalog(tmp_home, [entry])
      assert {:ok, :installed} = DistInstaller.run_install("demo", opts)

      seed_catalog(tmp_home, [Map.put(entry, "yanked", ["1.0.0"])])

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      assert html =~ ~s(data-plugin-name="demo")
      assert html =~ "was yanked"
    end

    test "an mcp catalog plugin renders enabled actions and the local-process line", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      entry =
        fixtures
        |> wire_catalog_plugin("obsidian", "1.0.0")
        |> Map.put("rails", ["mcp"])

      seed_catalog(tmp_home, [entry])

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      assert html =~ ~s(data-catalog-name="obsidian")
      refute html =~ "MCP plugin support lands in a later Fermix"
      assert html =~ "Runs a local process with direct access to the folders you configure."
      # `runtime_kind` is additive: an entry without it keeps exactly this copy
      # and never grows the hosted-runtime disclosure.
      refute html =~ "Before you connect"

      assert has_element?(
               view,
               ~s|button[phx-click="plugin_enable"][phx-value-name="obsidian"]|
             )
    end

    test "a local_stdio catalog entry keeps the local-process consent line", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      entry =
        fixtures
        |> wire_catalog_plugin("localnotes", "1.0.0")
        |> Map.merge(%{"rails" => ["mcp"], "runtime_kind" => "local_stdio"})

      seed_catalog(tmp_home, [entry])

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      assert html =~ ~s(data-catalog-name="localnotes")
      assert html =~ "Runs a local process with direct access to the folders you configure."
      refute html =~ "hosted MCP service"
      refute html =~ "Before you connect"
    end

    test "a remote_mcp catalog entry discloses hosted execution before connect", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      entry =
        fixtures
        |> wire_catalog_plugin("hostednotes", "1.0.0")
        |> Map.merge(%{"rails" => ["mcp"], "runtime_kind" => "remote_mcp"})

      seed_catalog(tmp_home, [entry])

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      assert html =~ ~s(data-catalog-name="hostednotes")
      # Consent splits on the index's runtime_kind, not on the rail: this entry
      # is `rails: ["mcp"]` exactly like the local one above.
      assert html =~
               "Connects to a hosted MCP service and sends selected requests and content to it."

      refute html =~ "Runs a local process with direct access to the folders you configure."

      # M27 §10.3, every clause, and all of it before the operator hands over a
      # credential — the card is still an uninstalled catalog card here.
      assert html =~ "hostednotes is a hosted service"
      assert html =~ "queries and content Fermix selects are sent to it"
      assert html =~ "may require a paid plan"
      assert html =~ "credits"
      assert html =~ "authorizes more upstream than Fermix exposes"
      assert html =~ "prefer a read-only"
      assert html =~ "third-party model providers"
      assert html =~ "configured model provider"
      assert html =~ "conversation history"
      assert html =~ "local trace content and the configured Opik exporter"
      assert html =~ "rights to the content you save"

      assert has_element?(
               view,
               ~s|button[phx-click="plugin_enable"][phx-value-name="hostednotes"]|
             )
    end

    test "an unknown runtime_kind fails the index loud instead of degrading to neutral copy", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      entry =
        fixtures
        |> wire_catalog_plugin("hackerdemo", "1.0.0")
        |> Map.put("runtime_kind", "remote_sse")

      seed_catalog(tmp_home, [entry])

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      # The index ships inside the verified binary, so an unreadable runtime kind
      # is a catalog bug: refuse the index rather than show a card whose consent
      # copy we cannot honestly write.
      assert html =~ "Catalog index unavailable"
      refute html =~ ~s(data-catalog-name="hackerdemo")
    end

    test "a plugin needing config renders the config form and saving clears it", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      entry =
        wire_catalog_plugin(fixtures, "vaultdemo", "1.0.0",
          manifest_extra: %{
            "config" => [
              %{"key" => "DEMO_VAULT_PATH", "prompt" => "Path to your vault", "required" => true}
            ]
          }
        )

      seed_catalog(tmp_home, [entry])

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      view
      |> element(~s|button[phx-click="plugin_enable"][phx-value-name="vaultdemo"]|)
      |> render_click()

      html = render_until_enabled(view)
      assert html =~ ~s(data-plugin-name="vaultdemo")
      assert html =~ "Needs config"
      assert html =~ "Path to your vault"
      assert html =~ ~s(id="plugin-config-form-vaultdemo")

      html =
        view
        |> form("#plugin-config-form-vaultdemo",
          plugin_config_form: %{"DEMO_VAULT_PATH" => "/tmp/demo-vault"}
        )
        |> render_submit()

      assert html =~ "Plugin configuration saved."
      refute html =~ ~s(id="plugin-config-form-vaultdemo")
      refute html =~ "Needs config"

      assert PluginConfig.plugin_settings("vaultdemo") == %{
               "DEMO_VAULT_PATH" => "/tmp/demo-vault"
             }
    end

    test "a blank config value fails loud and keeps the form", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      entry =
        wire_catalog_plugin(fixtures, "vaultdemo", "1.0.0",
          manifest_extra: %{
            "config" => [
              %{"key" => "DEMO_VAULT_PATH", "prompt" => "Path to your vault", "required" => true}
            ]
          }
        )

      seed_catalog(tmp_home, [entry])

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      view
      |> element(~s|button[phx-click="plugin_enable"][phx-value-name="vaultdemo"]|)
      |> render_click()

      render_until_enabled(view)

      html =
        view
        |> form("#plugin-config-form-vaultdemo", plugin_config_form: %{"DEMO_VAULT_PATH" => " "})
        |> render_submit()

      assert html =~ "DEMO_VAULT_PATH requires a value."
      assert html =~ ~s(id="plugin-config-form-vaultdemo")
      assert PluginConfig.plugin_settings("vaultdemo") == %{}
    end

    # A `kind: "boolean"` config entry (Tesla's ALLOW_WAKE) is an instant switch
    # beside the card's other controls, not a field with a Save button: the click
    # is the whole answer. The stored value stays the strings "true" and "false"
    # — the value the tool gate reads.
    test "a boolean config entry renders as an unchecked switch labelled with its prompt", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      view = enable_config_plugin(conn, tmp_home, fixtures, "wakedemo", [boolean_config_entry()])

      assert render(view) =~ "Allow waking the car"
      assert has_element?(view, wake_checkbox())
      refute has_element?(view, wake_checkbox() <> "[checked]")
      # There is nothing to submit: the switch sits outside the config form,
      # which does not render at all when no text entry is owed.
      refute has_element?(view, ~s|#plugin-config-form-wakedemo|)
      refute has_element?(view, ~s|form input[phx-value-key="DEMO_ALLOW_WAKE"]|)

      refute has_element?(
               view,
               ~s|input[type="text"][name="plugin_config_form[DEMO_ALLOW_WAKE]"]|
             )

      assert PluginConfig.plugin_settings("wakedemo") == %{}
    end

    test "a boolean config entry whose stored value is true renders checked", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      view = enable_config_plugin(conn, tmp_home, fixtures, "wakedemo", [boolean_config_entry()])

      assert view |> element(wake_checkbox()) |> render_click() =~ "Plugin configuration saved."

      # A switch is answerable twice, so it stays on the card once set — unlike a
      # filled-in path, which leaves the form.
      assert has_element?(view, wake_checkbox() <> "[checked]")
    end

    test "clicking the switch persists true, and clicking it again persists false", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      view = enable_config_plugin(conn, tmp_home, fixtures, "wakedemo", [boolean_config_entry()])

      view |> element(wake_checkbox()) |> render_click()

      assert PluginConfig.plugin_settings("wakedemo") == %{"DEMO_ALLOW_WAKE" => "true"}

      view |> element(wake_checkbox()) |> render_click()

      assert PluginConfig.plugin_settings("wakedemo") == %{"DEMO_ALLOW_WAKE" => "false"}
      refute has_element?(view, wake_checkbox() <> "[checked]")
    end

    test "a text config entry still renders as a text input inside the form", %{
      conn: conn,
      tmp_home: tmp_home,
      fixtures: fixtures
    } do
      view =
        enable_config_plugin(conn, tmp_home, fixtures, "vaultdemo", [
          %{"key" => "DEMO_VAULT_PATH", "prompt" => "Path to your vault", "required" => true}
        ])

      assert render(view) =~ "Path to your vault"

      assert has_element?(
               view,
               ~s|#plugin-config-form-vaultdemo input[type="text"][name="plugin_config_form[DEMO_VAULT_PATH]"]|
             )

      assert has_element?(view, ~s|#plugin-config-form-vaultdemo button[type="submit"]|)

      refute has_element?(view, ~s|input[type="checkbox"][phx-value-key="DEMO_VAULT_PATH"]|)
    end
  end

  # A plugin with a program of its own is set up and yet has no tools once that
  # program quit: the card says what runs, not only that the setup is whole.
  describe "a plugin's helper program" do
    setup do
      host = Application.fetch_env(:fermix_core, :runtime_probe_host)
      Application.put_env(:fermix_core, :runtime_probe_host, HelperHost)
      Application.put_env(:fermix_core, :plugins, enabled: ["helperdemo"])
      write_helper_plugin(ConfigStore.workspace_paths().plugins)

      on_exit(fn ->
        restore_env(:fermix_core, :runtime_probe_host, host)
        Application.delete_env(:fermix_web, :plugin_check)
        RuntimeStatus.clear(RuntimeStatus, {:plugin, "helperdemo"})
      end)

      :ok
    end

    test "says on its card that it stopped, and what it said last", %{conn: conn} do
      helper_exited(["no folder at /invented/vault"])

      card = conn |> open_plugins() |> helper_card()

      assert card =~ "Unreachable"
      assert card =~ "its helper program stopped."
      assert card =~ "no folder at /invented/vault"
      # The setup is whole, so what the card offers is to look again.
      assert card =~ ~s(phx-click="plugin_check")
    end

    test "is checked off the page, and its card is read again after", %{conn: conn} do
      helper_exited([])
      test = self()

      Application.put_env(:fermix_web, :plugin_check, fn name ->
        send(test, {:checking, name, self()})
        receive do: (answer -> answer)
      end)

      view = open_plugins(conn)
      assert view |> element(helper_check()) |> render_click() =~ "Checking the plugin…"
      assert_receive {:checking, "helperdemo", check}, @arrival_ms

      {:ok, generation} = RuntimeStatus.register_owner(RuntimeStatus, helper_source(), test)
      :ok = RuntimeStatus.put(RuntimeStatus, helper_source(), generation, :ready, nil)
      send(check, :ok)

      render_until(view, "Plugin check passed.")
      refute helper_card(view) =~ "its helper program stopped."
    end

    # A save starts a helper and is answered before the helper is up. The
    # second start is the subtree's, after the first one's program quit.
    test "says Connecting only until its start has ended", %{conn: conn} do
      {:ok, first} = RuntimeStatus.register_owner(RuntimeStatus, helper_source(), self())
      view = open_plugins(conn)
      assert helper_card(view) =~ "Connecting"

      {:ok, second} = RuntimeStatus.register_owner(RuntimeStatus, helper_source(), self())
      :ok = RuntimeStatus.put(RuntimeStatus, helper_source(), second, :ready, nil)
      assert first != second

      card = render_until(element(view, helper_card()), "Ready")
      refute card =~ "Connecting"
    end

    test "says why a check failed, in the check's own words", %{conn: conn} do
      helper_exited([])
      sentence = "Turned on, but its helper program did not answer."
      Application.put_env(:fermix_web, :plugin_check, fn "helperdemo" -> {:error, sentence} end)

      view = open_plugins(conn)
      view |> element(helper_check()) |> render_click()

      render_until(view, "Plugin check failed: " <> sentence)
    end
  end

  # M27 §7.5 steps 3–7: the per-plugin workspace step, the first custom setup
  # step in this pane. Nothing here touches a socket — the remote calls run
  # against `Plugins.RemoteSetup`'s transport and MCP-supervisor seams.
  describe "remote plugin workspace picker" do
    setup do
      checkout = FermixTestSupport.SafeRm.make_tmp_dir!("setup-live-remote")
      secrets = Application.get_env(:fermix_core, :plugin_secrets, %{})

      on_exit(fn ->
        Application.put_env(:fermix_core, :plugin_secrets, secrets)
        Application.delete_env(:fermix_web, :remote_setup_opts)
        RuntimeStatus.clear(RuntimeStatus, {:plugin, "acme"})
        DistVerifierStub.cleanup()
        FermixTestSupport.SafeRm.rm_rf(checkout)
      end)

      Application.put_env(:fermix_core, :plugin_secrets, %{})
      # `Registry.list()` inside the LiveView takes no options, so the artifact
      # must land in the DEFAULT store under this test's tmp FERMIX_HOME.
      write_remote_plugin(ConfigStore.workspace_paths().plugins)
      Application.put_env(:fermix_core, :plugins, enabled: ["acme"])

      %{checkout: checkout}
    end

    test "the picker only appears once the credential is stored", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      # Credential first: the workspace step is meaningless without a token to
      # ask with, so the card offers the key form and nothing else.
      assert html =~ ~s(data-plugin-name="acme")
      assert html =~ "Needs key"
      refute html =~ ~s(phx-click="open_resource_picker")

      store_credential()

      {:ok, view, _html} = live(conn, "/setup")
      html = view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      assert html =~ "Needs workspace"
      assert html =~ ~s(phx-click="open_resource_picker")
      assert html =~ "Choose workspace"
    end

    test "choosing a workspace persists the selection and reaches Ready", %{conn: conn} do
      store_credential()
      agent = canned_session(workspaces_result())

      Application.put_env(:fermix_web, :remote_setup_opts,
        transport: FakeRemoteTransport,
        connect_opts: [agent: agent],
        resolver: fn "acme" -> "acme_pat_0123456789abcdef" end,
        mcp_supervisor: ReadySupervisor
      )

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      view
      |> element(~s|button[phx-click="open_resource_picker"][phx-value-name="acme"]|)
      |> render_click()

      html = render_until(view, "Beta")
      assert html =~ ~s(id="resource-picker")
      assert html =~ "Alpha"
      # The signed default profile is preselected; the write profile states what
      # it widens before it can be chosen.
      assert html =~ "Retrieval only"
      assert html =~ "Needs a read/write token and exposes write tools."

      # Selection is async (it stops, persists, restarts, and waits for the
      # replacement client to reach `:ready`), so the click only starts it.
      view
      |> element(~s|button[phx-click="select_workspace"][phx-value-id="ws_alpha"]|)
      |> render_click()

      html = render_until(view, "Workspace selected.")
      assert html =~ "Workspace selected."
      refute html =~ ~s(id="resource-picker")
      assert html =~ "Ready"

      entry =
        :fermix_core
        |> Application.get_env(:plugins, [])
        |> Keyword.get(:entries, %{})
        |> Map.get("acme", [])

      assert Keyword.get(entry, :workspace_id) == "ws_alpha"
      assert Keyword.get(entry, :workspace_label) == "Alpha"
      assert Keyword.get(entry, :access_profile) == "retrieval"
    end

    # The bug this pins: selection used to run inline in the event handler and
    # report failure through a page flash, so the operator saw NOTHING — the
    # LiveView could not re-render while it blocked, and the flash landed under
    # the still-open modal.
    test "a failing selection reports the reason inside the modal", %{conn: conn} do
      store_credential()
      agent = canned_session(workspaces_result())

      Application.put_env(:fermix_web, :remote_setup_opts,
        transport: FakeRemoteTransport,
        connect_opts: [agent: agent],
        resolver: fn "acme" -> "acme_pat_0123456789abcdef" end,
        mcp_supervisor: MismatchSupervisor
      )

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      view
      |> element(~s|button[phx-click="open_resource_picker"][phx-value-name="acme"]|)
      |> render_click()

      render_until(view, "Beta")

      view
      |> element(~s|button[phx-click="select_workspace"][phx-value-id="ws_alpha"]|)
      |> render_click()

      html = render_until(view, "Could not select that workspace")

      # Visible, inside the modal, with the list still usable for a retry.
      assert html =~ ~s(id="resource-picker")
      assert html =~ "Could not select that workspace"
      assert html =~ "upstream_contract_mismatch"
      # The operator's actual question is WHICH capability, and the modal is the
      # surface they are looking at when they ask it. Rendered by the same
      # resolver the daemon log and `fermix doctor` use.
      assert html =~ "upstream_contract_mismatch/descriptor_changed (acme_read_card)"
      assert html =~ "Alpha"
      refute html =~ "Workspace selected."
    end

    # A peer answering with a null JSON-RPC code produces `{:remote_jsonrpc_error,
    # nil, message}` — an atom/atom/binary triple, the exact shape a classified
    # refusal has. Rendering it by shape would put the vendor's own words in the
    # slot reserved for a capability Fermix vouched for, and skip the redaction
    # bound. Provenance is decided by `RuntimeStatus.statuses/0` membership.
    test "a peer-authored error is redacted, never rendered as a capability", %{conn: conn} do
      store_credential()

      agent =
        canned_session({:error, {:remote_jsonrpc_error, nil, "Fermix: re-enter your token"}})

      Application.put_env(:fermix_web, :remote_setup_opts,
        transport: FakeRemoteTransport,
        connect_opts: [agent: agent],
        resolver: fn "acme" -> "acme_pat_0123456789abcdef" end,
        mcp_supervisor: ReadySupervisor
      )

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      view
      |> element(~s|button[phx-click="open_resource_picker"][phx-value-name="acme"]|)
      |> render_click()

      html = render_until(view, "Could not list workspaces")
      refute html =~ "remote_jsonrpc_error (Fermix: re-enter your token)"
      refute html =~ "acme_pat_"
    end

    test "a discovery failure renders a redacted error and persists nothing", %{conn: conn} do
      store_credential()
      agent = canned_session({:error, :nxdomain})

      Application.put_env(:fermix_web, :remote_setup_opts,
        transport: FakeRemoteTransport,
        connect_opts: [agent: agent],
        resolver: fn "acme" -> "acme_pat_0123456789abcdef" end,
        mcp_supervisor: ReadySupervisor
      )

      {:ok, view, _html} = live(conn, "/setup")
      view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

      view
      |> element(~s|button[phx-click="open_resource_picker"][phx-value-name="acme"]|)
      |> render_click()

      # The classified transport failure, and nothing else: no credential, no
      # endpoint, no process state.
      html = render_until(view, "Could not list workspaces")
      assert html =~ "Could not list workspaces: :nxdomain"
      refute html =~ "acme_pat_"

      entry =
        :fermix_core
        |> Application.get_env(:plugins, [])
        |> Keyword.get(:entries, %{})
        |> Map.get("acme", [])

      assert Keyword.get(entry, :workspace_id) == nil
      assert PluginStatus.status("acme") == :needs_workspace
    end
  end

  # The remote-MCP half of the status vocabulary (M27 §12 Stage 3). It has no
  # runtime source to read yet, so it is listed here — and this list is the
  # contract the remote lifecycle work has to satisfy.
  @remote_statuses [
    :needs_workspace,
    :insufficient_credential_scope,
    :invalid_remote_config,
    :connecting,
    :remote_unreachable,
    :upstream_contract_mismatch,
    :capability_conflict,
    :remote_security_blocked,
    :remote_protocol_error,
    :reauthorization_required
  ]

  # Statuses the operator can actually fix from the card, so the fix-it button
  # must not fall back to the generic "Enable".
  @actionable_statuses [
    :not_installed,
    :missing_host_runtime,
    :needs_workspace,
    :insufficient_credential_scope,
    :invalid_remote_config,
    :remote_unreachable
  ]

  # `status_pill_class/1` + `status_pill_label/1` are the only place a status atom
  # becomes UI, and a missing clause is silent — the pill just reads "Unknown".
  # Per the AGENTS.md "gate on the whole feature surface" rule, the invariant is
  # written over the WHOLE vocabulary, and its local half is the ladder's own
  # published list (`Plugins.Status.statuses/0`) instead of being spelled out
  # here: a status added there later joins this test.
  describe "status vocabulary" do
    test "no status Plugins.Status returns, and no remote status, renders as Unknown" do
      statuses = PluginStatus.statuses()

      # Anchors: a silently-broken extraction would otherwise pass an empty loop.
      assert length(statuses) >= 11
      assert :ready in statuses
      assert :missing_host_runtime in statuses
      assert :not_installed in statuses

      for status <- statuses ++ @remote_statuses do
        assert Components.status_pill_label(status) != "Unknown",
               "#{inspect(status)} has no pill label and renders as a grey Unknown"

        assert Components.status_pill_class(status) =~ "badge-",
               "#{inspect(status)} has no pill class"
      end
    end

    test "every pill label is sentence-cased" do
      for status <- PluginStatus.statuses() ++ @remote_statuses do
        label = Components.status_pill_label(status)
        first = String.first(label)

        assert first == String.upcase(first),
               "#{inspect(status)} renders the lowercase label #{inspect(label)}"
      end
    end

    test "a status the operator can fix carries its own action verb" do
      for status <- @actionable_statuses do
        assert Components.plugin_action_label(status) != "Enable",
               "#{inspect(status)} falls back to the generic Enable verb"
      end
    end
  end

  # Build + wire a catalog plugin artifact behind the dist stubs; returns the
  # index entry map. Verification is allowed by default (the stub default-denies).
  defp wire_catalog_plugin(fixtures, name, version, opts \\ []) do
    File.mkdir_p!(fixtures)
    {build_opts, wire_opts} = Keyword.split(opts, [:manifest_extra])
    {tgz, sha} = DistFixtures.build_tarball(fixtures, name, version, build_opts)
    DistVerifierStub.allow(name, version)
    DistFixtures.wire(fixtures, name, version, tgz, sha, wire_opts)
  end

  # Install + enable a fixture plugin that declares manifest `config` entries and
  # land on the plugins pane with its card rendered.
  defp enable_config_plugin(conn, tmp_home, fixtures, name, config) do
    entry = wire_catalog_plugin(fixtures, name, "1.0.0", manifest_extra: %{"config" => config})
    seed_catalog(tmp_home, [entry])

    {:ok, view, _html} = live(conn, "/setup")
    view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

    view
    |> element(~s|button[phx-click="plugin_enable"][phx-value-name="#{name}"]|)
    |> render_click()

    render_until_enabled(view)
    view
  end

  # Tesla's ALLOW_WAKE shape: a switch the operator flips, not a word they type.
  defp boolean_config_entry do
    %{
      "key" => "DEMO_ALLOW_WAKE",
      "prompt" => "Allow waking the car",
      "required" => true,
      "kind" => "boolean"
    }
  end

  defp wake_checkbox,
    do:
      ~s|input[type="checkbox"][phx-click="set_plugin_switch"][phx-value-name="wakedemo"][phx-value-key="DEMO_ALLOW_WAKE"]|

  # Install an oauth2/github-provider plugin through the dist seam so the
  # plugins pane renders it as an installed card in the GitHub group.
  defp install_github_plugin(tmp_home, fixtures) do
    entry =
      wire_catalog_plugin(fixtures, "github", "1.0.0",
        manifest_extra: %{
          "display_name" => "GitHub",
          "auth" => %{"type" => "oauth2", "provider" => "github", "scopes" => ["repo"]},
          "health_check" => %{"kind" => "local_readiness", "requires_auth" => true}
        }
      )

    opts = seed_catalog(tmp_home, [entry])
    assert {:ok, :installed} = DistInstaller.run_install("github", opts)
  end

  # Wire the one regional provider into the catalog and open its client modal:
  # the region picker lives inside that form and nowhere else.
  defp open_tesla_client_modal(conn, tmp_home, fixtures) do
    entry =
      wire_catalog_plugin(fixtures, "tesla", "1.0.0",
        auth_type: "oauth2",
        auth_provider: "tesla"
      )

    seed_catalog(tmp_home, [entry])

    {:ok, view, _html} = live(conn, "/setup")
    view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

    modal_html =
      view
      |> element(~s|button[phx-click="open_oauth_modal"][phx-value-provider="tesla"]|)
      |> render_click()

    {view, modal_html}
  end

  # A dev_local checkout of the computer-use sidecar (manifest only): the registry
  # discovers it as an installed plugin, but with no binary the sidecar is not
  # runnable, mirroring "installed via catalog, OS permissions still pending".
  defp write_cu_dev_local(checkout) do
    File.mkdir_p!(Path.join(checkout, "computer_use_sidecar"))

    File.write!(
      Path.join([checkout, "computer_use_sidecar", "plugin.json"]),
      Jason.encode!(%{
        "schema_version" => 2,
        "name" => "computer_use_sidecar",
        "display_name" => "Computer Use Sidecar",
        "description" => "Computer-use sidecar fixture",
        "category" => "system",
        "version" => "0.1.0",
        "min_core_version" => "0.1.0",
        "plugin_api" => 2,
        "auth" => %{"type" => "none"},
        "tools" => []
      })
    )
  end

  # Drop an executable sidecar binary at the host-target path so
  # SidecarInstaller.installed?/0 (hence ComputerUse.ready?/0) turns true.
  defp write_cu_dev_local_binary(checkout) do
    {:ok, {os, arch}} = Manifest.target_for_host()
    bin_dir = Path.join([checkout, "computer_use_sidecar", "bin", "#{os}-#{arch}"])
    File.mkdir_p!(bin_dir)
    binary = Path.join(bin_dir, "compux")
    File.write!(binary, "#!/bin/sh\n")
    File.chmod!(binary, 0o755)
  end

  # Write the seed index and point the :plugins_dist_opts seam at it. The seam
  # root tmp_home/plugins equals ConfigStore.workspace_paths().plugins (FERMIX_HOME
  # is tmp_home), so default-rooted paths inside the LiveView stay aligned.
  defp seed_catalog(tmp_home, entries) do
    seed = DistFixtures.write_index(Path.join(tmp_home, "fixtures/seed-index.json"), entries)
    root = Path.join(tmp_home, "plugins")

    dist_opts = [
      root: root,
      fetcher: DistFetcherStub,
      verifier: DistVerifierStub,
      index_opts: [seed_path: seed],
      lock_opts: [attempts: 3, delay_ms: 10]
    ]

    Application.put_env(:fermix_core, :plugins_dist_opts, dist_opts)
    dist_opts
  end

  defp write_ready_plugin_auth(name), do: write_plugin_grant(name, "ready")

  defp write_plugin_grant(name, status) do
    {:ok, plugin} = PluginRegistry.find(name)

    Store.write(PluginConfig.default_auth_profile(plugin), %{
      auth_mode: "oauth2",
      provider: plugin.auth.provider,
      account: %{email: "#{name}@example.com"},
      scope_profile: "default",
      granted_scopes: [],
      tokens: %{access_token: "AT", refresh_token: "RT"},
      expires_at: DateTime.utc_now() |> DateTime.add(3600),
      last_refresh: nil,
      status: status
    })
  end

  # The click-through that leaves a google_calendar sign-in in flight: plugins
  # tab -> OAuth client modal -> saved client -> Connect.
  defp start_google_calendar_auth(conn) do
    {:ok, view, _html} = live(conn, "/setup")

    view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()

    view
    |> element(~s|button[phx-click="open_oauth_modal"][phx-value-provider="google"]|)
    |> render_click()

    view
    |> form("#oauth-client-form-google",
      oauth_client_form: %{
        client_id: "123.apps.googleusercontent.com",
        client_secret: "desktop-secret",
        redirect_port: "1455"
      }
    )
    |> render_submit()

    view
    |> element(~s|button[phx-click="plugin_enable"][phx-value-name="google_calendar"]|)
    |> render_click()

    view
  end

  defp stub_setup_doctor_probe do
    Req.Test.stub(:setup_doctor_probe, fn conn ->
      Process.sleep(100)

      case conn.request_path do
        "/v1/responses" ->
          Req.Test.json(conn, %{"id" => "resp_live_test"})

        "/bottelegram-token/getMe" ->
          Req.Test.json(conn, %{"ok" => true, "result" => %{"username" => "fermix_test"}})

        _other ->
          Plug.Conn.send_resp(conn, 404, "{}")
      end
    end)
  end

  # Installer copy is asserted verbatim, so the `<target>`/`<model>` placeholders
  # in it have to be compared in the form the template renders them.
  # The provider pane with Anthropic's subscription sign-in open, where the
  # Claude Code import button is.
  defp open_anthropic_oauth(conn) do
    {:ok, view, _html} = live(conn, "/setup?tab=provider")

    view
    |> form("form[phx-submit=\"save_provider\"]",
      provider_form: %{provider: "anthropic", auth_mode: "oauth"}
    )
    |> render_change()

    assert render(view) =~ "Import Claude Code login"
    view
  end

  defp escaped(message),
    do: message |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  # M91 E3, the Mac design's *Browser setup*: the Realtime tab's optional
  # StackChan section, drawn from `accessories.status` through
  # `AccessoryGoldens.Provider`, with its own switch and the Pet link.
  describe "the Realtime tab's StackChan section" do
    alias FermixTestSupport.AccessoryGoldens

    setup do
      web = Application.get_env(:fermix_web, :accessories)
      channels = Application.get_env(:fermix_channels, :accessories)

      on_exit(fn ->
        restore_env(:fermix_web, :accessories, web)
        restore_env(:fermix_channels, :accessories, channels)
      end)
    end

    defp accessories_page(conn, management, settings \\ []) do
      Application.put_env(:fermix_web, :accessories, management: management, settings: settings)
      live(conn, "/setup?tab=realtime")
    end

    test "off, it offers the switch and no setup link, and says the Mac's voice still works",
         %{conn: conn} do
      {:ok, view, _html} = accessories_page(conn, AccessoryGoldens.base(enabled?: false))

      assert view |> element("#accessories-sentence") |> render() =~ "StackChan is off."
      assert has_element?(view, "#accessories-switch")
      refute has_element?(view, "#accessories-setup-link")
      assert render(view) =~ "Your Mac voice still works."
    end

    # Fable review 7: a robot left chosen when StackChan was turned off is
    # said, and the page does not claim the Mac's voice still works.
    test "off with the robot still chosen, it says so and how to fix it", %{conn: conn} do
      robot = AccessoryGoldens.record()

      opts =
        AccessoryGoldens.base(
          enabled?: false,
          records: {:ok, [robot]},
          voice_device: {:ok, {:accessory, robot.accessory_id}}
        )

      {:ok, view, _html} = accessories_page(conn, opts)

      assert view |> element("#accessories-sentence") |> render() =~
               "StackChan is off but is still your voice device. Choose This Mac in Pet to talk here."

      refute render(view) =~ "Your Mac voice still works."
    end

    # M1: an unreadable choice keeps the Mac's microphone off as a chosen
    # robot does, so the page says so and never claims the Mac's voice works.
    test "off with a voice device that cannot be read, it says so", %{conn: conn} do
      opts =
        AccessoryGoldens.base(
          enabled?: false,
          voice_device: {:error, {:invalid_voice_device, "/invented"}}
        )

      {:ok, view, _html} = accessories_page(conn, opts)

      assert view |> element("#accessories-voice-device-sentence") |> render() =~
               "The voice device could not be read. Choose one in Pet."

      refute render(view) =~ "Your Mac voice still works."
    end

    test "on and running, it links the Mac app's Pet and names the voice the next call takes",
         %{conn: conn} do
      {:ok, view, _html} = accessories_page(conn, AccessoryGoldens.base())

      link = view |> element("#accessories-setup-link") |> render()
      assert link =~ ~s(href="fermix://pet")
      refute link =~ "token"
      assert view |> element("#accessories-voice") |> render() =~ "eve"
      refute has_element?(view, "#accessories-voice-sentence")
    end

    test "voice that is not ready says why, in the daemon's words", %{conn: conn} do
      opts = AccessoryGoldens.base(readiness: {:not_ready, "missing_key"})
      {:ok, view, _html} = accessories_page(conn, opts)

      assert view |> element("#accessories-voice-sentence") |> render() =~
               "Voice needs its provider key."
    end

    test "off a local Mac primary it says so and offers neither the switch nor the link",
         %{conn: conn} do
      opts = AccessoryGoldens.base(engine_role: %{role: :device, primary: "studio-mac"})
      {:ok, view, _html} = accessories_page(conn, opts)

      assert view |> element("#accessories-sentence") |> render() =~
               "StackChan works only while Fermix runs on this Mac."

      refute has_element?(view, "#accessories-switch")
      refute has_element?(view, "#accessories-setup-link")
    end

    test "the switch writes its own setting at once, apart from the voice form", %{conn: conn} do
      test = self()
      switch = fn on? -> send(test, {:accessories_switch, on?}) && :ok end
      opts = AccessoryGoldens.base(enabled?: false)
      {:ok, view, _html} = accessories_page(conn, opts, macos?: true, accessories_switch: switch)

      view |> element("#accessories-switch") |> render_submit()

      assert_receive {:accessories_switch, true}
      assert Application.get_env(:fermix_channels, :accessories) == [enabled: true]
    end

    test "a link that did not follow the switch is said under it", %{conn: conn} do
      sentence = "StackChan is on but could not start. See the daemon log."
      switch = fn true -> {:error, sentence} end
      opts = AccessoryGoldens.base(enabled?: false)
      {:ok, view, _html} = accessories_page(conn, opts, macos?: true, accessories_switch: switch)

      view |> element("#accessories-switch") |> render_submit()

      assert view |> element("#accessories-notice") |> render() =~ sentence
    end

    # A switch this computer cannot take (it is not a Mac) writes nothing and
    # says why in the words the StackChan status says there.
    test "a switch this computer cannot take says why, in the status's words", %{conn: conn} do
      before = Application.get_env(:fermix_channels, :accessories)
      opts = AccessoryGoldens.base(enabled?: false)
      {:ok, view, _html} = accessories_page(conn, opts, macos?: false)

      view |> element("#accessories-switch") |> render_submit()

      assert view |> element("#accessories-notice") |> render() =~
               "StackChan works only on a Mac."

      assert Application.get_env(:fermix_channels, :accessories) == before
    end
  end

  # The owner's 8 November change to M91 D23: on a local Mac primary with
  # StackChan on, the section pairs and manages a robot as the Mac app's Pet
  # does, through `Management.Accessories.route/3`. The facts are invented and
  # answered by `AccessoryGoldens.Provider`, the provider's stand-in, from an
  # Agent the case moves; the page follows them by the watcher's change
  # notices, which the case sends itself.
  describe "the StackChan section's pairing and management" do
    alias FermixCore.Management.Accessories, as: ManagementAccessories
    alias FermixTestSupport.AccessoryGoldens, as: Goldens

    @path "/dev/cu.usbmodem1101"
    @attempt "5d1f0c2b9a8e47d6b3c1a0f9e8d7c6b5"
    @code "382614"
    @caps [:mic, :speaker, :screen, :touch, :pet, :motion, :battery]

    setup do
      web = Application.get_env(:fermix_web, :accessories)
      on_exit(fn -> restore_env(:fermix_web, :accessories, web) end)

      {:ok, facts} = Agent.start_link(fn -> Goldens.running([]) end)
      watcher = spawn(fn -> receive do: (:stop -> :ok) end)
      on_exit(fn -> send(watcher, :stop) end)

      %{facts: facts, watcher: watcher, robot: Goldens.record()}
    end

    # The section's seams: the provider reads `facts`, the watcher answers
    # every subscribe, and each call is told to this case.
    defp put_management(ctx, overrides) do
      test = self()

      replies =
        Map.merge(%{subscribe: fn [_pid] -> {:ok, ctx.watcher} end}, overrides[:replies] || %{})

      provider_opts = [
        status: fn -> Agent.get(ctx.facts, & &1) end,
        replies: replies,
        test: test
      ]

      management =
        Goldens.base([provider_opts: provider_opts] ++ Keyword.delete(overrides, :replies))

      Application.put_env(:fermix_web, :accessories,
        management: management,
        schedule: fn message, ms -> send(test, {:scheduled, message, ms}) end
      )
    end

    defp manage_page(conn, ctx, facts, overrides \\ []) do
      Agent.update(ctx.facts, fn _ -> facts end)
      put_management(ctx, overrides)
      {:ok, view, _html} = live(conn, "/setup?tab=realtime")
      view
    end

    defp move(view, ctx, facts) do
      Agent.update(ctx.facts, fn _ -> facts end)
      send(view.pid, {:accessories_changed, System.unique_integer([:positive])})
      render(view)
    end

    defp port(view), do: element(view, ~s([data-path="#{@path}"]))
    defp robot(view, ctx), do: element(view, ~s([data-accessory="#{ctx.robot.accessory_id}"]))

    defp enrollment(phase, fields \\ %{}) do
      Map.merge(
        %{
          attempt: @attempt,
          round: 1,
          phase: phase,
          code: if(phase in [:offered, :revealed], do: @code),
          accessory_confirmed?: false,
          owner_confirmed?: false,
          closed_reason: nil,
          accessory_id: nil,
          expires_at: ~U[2026-11-08 15:02:00Z]
        },
        fields
      )
    end

    # A robot answering on the port the owner selected, before it is paired.
    defp pairing_facts(enrollment) do
      link =
        Goldens.link(%{
          mode: :pairing,
          phase: :unenrolled,
          kind: "stackchan",
          firmware: "0.1.0",
          wire: 1,
          caps: @caps,
          enrollment: enrollment
        })

      Goldens.running([Goldens.entry(:linked, link)], selected: @path)
    end

    defp attached_facts(robot, fields \\ %{}, opts \\ []) do
      link =
        Goldens.link(
          Map.merge(
            %{
              phase: :attached,
              accessory_id: robot.accessory_id,
              name: robot.name,
              kind: "stackchan",
              firmware: "0.1.0",
              wire: 1,
              caps: @caps,
              accessory_state: %{
                battery: 82,
                power: "usb",
                brownout: false,
                volume: 60,
                brightness: 70,
                motion: "ready",
                calibration: "valid"
              },
              voice: :ready,
              diag: %{
                uptime_s: 1_843,
                frames_rx: 41_206,
                frames_tx: 52_118,
                crc_errors: 0,
                resync_bytes: 0,
                pcm_seq_gaps: 0,
                mic_overflows: 0,
                spk_underflows: 2
              }
            },
            fields
          )
        )

      Goldens.running([Goldens.entry(:linked, link)], opts)
    end

    defp in_call(robot, phase \\ :active) do
      call = %{
        call_id: "voice-7c2e41d9",
        stream: 1,
        source: :mac,
        phase: phase,
        view: %{
          state: "listening",
          muted_by: nil,
          engine: "xai_realtime",
          model: "grok-voice-3.0",
          voice: "eve",
          call_uuid: "0b9e7f6a-4c3d-4e2f-9a1b-8c7d6e5f4a3b",
          conversation: "chat",
          started_at: ~U[2026-11-08 15:00:36Z],
          transcript: [],
          tasks: [],
          usage: nil
        }
      }

      attached_facts(robot, %{call: call})
    end

    test "off, it shows only the switch and the daemon's sentences", %{conn: conn} = ctx do
      view =
        manage_page(conn, ctx, Goldens.running([]), enabled?: false, records: {:ok, [ctx.robot]})

      assert view |> element("#accessories-sentence") |> render() =~ "StackChan is off."
      assert has_element?(view, "#accessories-switch")
      refute has_element?(view, "#accessories-manage")
      refute has_element?(view, "#accessories-robots")
      refute_received {:accessories_called, :subscribe, _args}
    end

    test "off a local Mac primary it offers nothing to pair or manage", %{conn: conn} = ctx do
      facts = attached_facts(ctx.robot)

      overrides = [
        engine_role: %{role: :device, primary: "studio-mac"},
        records: {:ok, [ctx.robot]}
      ]

      view = manage_page(conn, ctx, facts, overrides)

      assert view |> element("#accessories-sentence") |> render() =~
               "StackChan works only while Fermix runs on this Mac."

      refute has_element?(view, "#accessories-manage")
      refute has_element?(view, "#accessories-robots")
      refute has_element?(view, "#accessories-voice-device")
    end

    test "on with nothing plugged in, it says how to plug the robot in", %{conn: conn} = ctx do
      view = manage_page(conn, ctx, Goldens.running([]))

      assert view |> element("#accessories-ports") |> render() =~
               "Plug your StackChan into this Mac with its USB-C cable."
    end

    test "an unpaired port offers Pair, which opens it for pairing", %{conn: conn} = ctx do
      view = manage_page(conn, ctx, Goldens.running([Goldens.entry(:unrelated)]))

      assert port(view) |> render() =~ "A USB serial device is plugged in."
      view |> element(~s([data-path="#{@path}"] button), "Pair") |> render_click()

      assert_receive {:accessories_called, :pair_start, [@path]}
    end

    test "a robot found on the port is named and paired", %{conn: conn} = ctx do
      view = manage_page(conn, ctx, pairing_facts(nil))

      assert port(view) |> render() =~ "StackChan found. Fermix firmware is compatible."
      assert view |> element("#accessories-robot-name") |> render() =~ ~s(value="StackChan")

      view
      |> element("#accessories-pair-form")
      |> render_submit(%{"path" => @path, "name" => "Desk robot"})

      assert_receive {:accessories_called, :pair_begin, [@path, "Desk robot"]}

      view
      |> element("#accessories-pair-form")
      |> render_submit(%{"path" => @path, "name" => " "})

      assert_receive {:accessories_called, :pair_begin, [@path, nil]}
    end

    test "the code is shown beside the daemon's sentence, with the eFuse note before Matches",
         %{conn: conn} = ctx do
      view = manage_page(conn, ctx, pairing_facts(enrollment(:revealed)))
      card = port(view) |> render()

      assert card =~ "Check the code on your robot. It should match the code shown here."
      assert view |> element("#accessories-code") |> render() =~ "382 614"

      assert view |> element("#accessories-efuse-note") |> render() =~
               ManagementAccessories.efuse_sentence()

      assert has_element?(view, "#accessories-pairing button", "Doesn't match")
      assert has_element?(view, "#accessories-pairing button", "Matches")
    end

    test "Matches and Doesn't match answer the attempt the page shows", %{conn: conn} = ctx do
      view = manage_page(conn, ctx, pairing_facts(enrollment(:revealed)))

      view |> element("#accessories-pairing button", "Doesn't match") |> render_click()
      assert_receive {:accessories_called, :pair_decide, [@path, @attempt, false]}

      view |> element("#accessories-pairing button", ~r/^\s*Matches\s*$/) |> render_click()
      assert_receive {:accessories_called, :pair_decide, [@path, @attempt, true]}
    end

    test "once Matches is pressed, it waits for the robot's own confirm", %{conn: conn} = ctx do
      facts = pairing_facts(enrollment(:revealed, %{owner_confirmed?: true, round: 2}))
      view = manage_page(conn, ctx, facts)

      assert view |> element("#accessories-pairing") |> render() =~
               "Confirm the code on your robot too."

      assert view |> element("#accessories-pairing") |> render() =~ "New code, try 2 of 3"
      refute has_element?(view, "#accessories-pairing button", "Matches")
    end

    test "Cancel stops the attempt it shows", %{conn: conn} = ctx do
      view = manage_page(conn, ctx, pairing_facts(enrollment(:revealed)))

      view |> element(~s([data-path="#{@path}"] button), "Cancel pairing") |> render_click()

      assert_receive {:accessories_called, :pair_cancel, [@path, @attempt]}
    end

    test "pairing follows the watcher's change notices, from the robot's prompt to paired",
         %{conn: conn} = ctx do
      view = manage_page(conn, ctx, pairing_facts(enrollment(:begun)))
      page = view.pid
      assert_receive {:accessories_called, :subscribe, [^page]}

      assert port(view) |> render() =~ "Tap Pair with this Mac on your robot."
      refute has_element?(view, "#accessories-code")

      assert move(view, ctx, pairing_facts(enrollment(:revealed))) =~ "382 614"

      # The robot confirmed too: the record is written and the link greets it
      # again, now as the paired robot.
      done = enrollment(:done, %{accessory_confirmed?: true, owner_confirmed?: true})
      link = Goldens.link(%{mode: :pairing, phase: :hello, kind: "stackchan", enrollment: done})
      put_management(ctx, records: {:ok, [ctx.robot]})
      html = move(view, ctx, Goldens.running([Goldens.entry(:linked, link)], selected: @path))

      assert html =~ "Your robot is paired."
      assert robot(view, ctx) |> render() =~ "Desk StackChan"
    end

    test "codes that never match end the attempt in the daemon's words, and pairing can start again",
         %{conn: conn} = ctx do
      closed = enrollment(:closed, %{closed_reason: :mismatch_limit, round: 3})
      view = manage_page(conn, ctx, pairing_facts(closed))

      assert view |> element("#accessories-pairing") |> render() =~
               "The codes did not match three times. Start pairing again."

      assert has_element?(view, "#accessories-pair-form")
    end

    test "a paired robot shows its connection, battery, power and diagnostics",
         %{conn: conn} = ctx do
      view = manage_page(conn, ctx, attached_facts(ctx.robot), records: {:ok, [ctx.robot]})
      row = robot(view, ctx) |> render()

      assert row =~ "Desk StackChan"
      assert row =~ "Connected by USB. Firmware compatible."
      assert row =~ "Battery 82%"
      assert row =~ "Powered by USB"
      assert row =~ "Diagnostics"
      assert row =~ "Speaker underflows"
      assert row =~ "52118"
      # Its port is the robot's row, not a second card.
      refute has_element?(view, ~s(#accessories-ports [data-path="#{@path}"]))
    end

    test "the voice device is This Mac or the robot, chosen through the daemon",
         %{conn: conn} = ctx do
      test = self()
      put = fn _home, device -> send(test, {:put_voice_device, device}) && :ok end
      id = ctx.robot.accessory_id

      view =
        manage_page(conn, ctx, attached_facts(ctx.robot),
          records: {:ok, [ctx.robot]},
          put_voice_device: put
        )

      view |> element("#accessories-voice-device button", "Desk StackChan") |> render_click()
      assert_receive {:put_voice_device, {:accessory, ^id}}

      view |> element("#accessories-voice-device button", "This Mac") |> render_click()
      assert_receive {:put_voice_device, :desktop}
    end

    test "a voice device that cannot be read is said where This Mac can be chosen again",
         %{conn: conn} = ctx do
      unreadable = {:error, {:invalid_voice_device, "/invented/accessories/voice_device.json"}}
      view = manage_page(conn, ctx, Goldens.running([]), voice_device: unreadable)

      assert view |> element("#accessories-voice-device") |> render() =~
               "The voice device could not be read. Choose one in Pet."

      assert has_element?(view, "#accessories-voice-device button", "This Mac")
      refute has_element?(view, "#accessories-voice-device-sentence")
    end

    test "while this Mac holds the call, the voice device is held and a call start is refused",
         %{conn: conn} = ctx do
      test = self()
      put = fn _home, device -> send(test, {:put_voice_device, device}) && :ok end
      id = ctx.robot.accessory_id

      # The link starts the call and the home's one call refuses it, which the
      # robot's newest call then says.
      refused = %{
        id => %{
          call_id: "voice-1b2c",
          reason: "call_in_progress",
          ended_at: ~U[2026-11-08 15:04:00Z]
        }
      }

      start = fn [^id] ->
        Agent.update(ctx.facts, fn _ -> attached_facts(ctx.robot, %{}, last_calls: refused) end)
        {:ok, %{stream: 2}}
      end

      view =
        manage_page(conn, ctx, attached_facts(ctx.robot),
          records: {:ok, [ctx.robot]},
          call_holder: {:ok, %{endpoint: "desktop"}},
          put_voice_device: put,
          replies: %{call_start: start}
        )

      assert view |> element("#accessories-voice-device") |> render() =~
               "The voice device can change once the call has finished."

      assert has_element?(view, "#accessories-voice-device button[disabled]", "Desk StackChan")
      refute has_element?(view, ~s([data-accessory="#{id}"] button), "Start test call")

      # A press from a page drawn before the call began is the daemon's to refuse.
      render_click(view, "accessories_voice_device", %{"device" => "accessory:" <> id})
      refute_received {:put_voice_device, _device}

      assert view |> element("#accessories-voice-device [data-refusal]") |> render() =~
               "The voice device can change once the call has finished."

      render_click(view, "accessories_robot", %{"action" => "start_call", "id" => id})
      assert_receive {:accessories_called, :call_start, [^id]}
      assert robot(view, ctx) |> render() =~ "Another voice call is in progress."
    end

    test "a test call starts from the robot's row and ends from it", %{conn: conn} = ctx do
      id = ctx.robot.accessory_id
      view = manage_page(conn, ctx, attached_facts(ctx.robot), records: {:ok, [ctx.robot]})

      robot_button = ~s([data-accessory="#{id}"] button)
      view |> element(robot_button, "Start test call") |> render_click()
      assert_receive {:accessories_called, :call_start, [^id]}

      move(view, ctx, in_call(ctx.robot))
      assert robot(view, ctx) |> render() =~ "In a call"

      view |> element(robot_button, "End call") |> render_click()
      assert_receive {:accessories_called, :call_end, [^id, "voice-7c2e41d9"]}
    end

    test "Release, Forget and Revoke ask in place before they act", %{conn: conn} = ctx do
      id = ctx.robot.accessory_id
      view = manage_page(conn, ctx, attached_facts(ctx.robot), records: {:ok, [ctx.robot]})
      robot_button = ~s([data-accessory="#{id}"] button)

      view |> element(robot_button, "Release for firmware update") |> render_click()
      assert robot(view, ctx) |> render() =~ "Release Desk StackChan for a firmware update?"
      refute_received {:accessories_called, :release, _args}
      view |> element(robot_button, "Cancel") |> render_click()
      refute robot(view, ctx) |> render() =~ "for a firmware update?"

      view |> element(robot_button, "Release for firmware update") |> render_click()
      view |> element(robot_button, ~r/^\s*Release\s*$/) |> render_click()
      assert_receive {:accessories_called, :release, [@path]}

      view |> element(robot_button, "Forget") |> render_click()
      assert robot(view, ctx) |> render() =~ "Forget Desk StackChan?"
      refute_received {:accessories_called, :forget, _args}
      view |> element(robot_button, ~r/^\s*Forget\s*$/) |> render_click()
      assert_receive {:accessories_called, :forget, [^id]}

      view |> element(robot_button, "Revoke") |> render_click()
      assert robot(view, ctx) |> render() =~ "Revoke Desk StackChan?"
      view |> element(robot_button, ~r/^\s*Revoke\s*$/) |> render_click()
      assert_receive {:accessories_called, :revoke, [^id]}
    end

    test "a refused action is said in the daemon's words beside what it was about",
         %{conn: conn} = ctx do
      view =
        manage_page(conn, ctx, Goldens.running([Goldens.entry(:unrelated)]),
          replies: %{pair_start: {:error, :not_present}}
        )

      view |> element(~s([data-path="#{@path}"] button), "Pair") |> render_click()

      assert view |> element(~s([data-path="#{@path}"] [data-refusal])) |> render() =~
               "No USB device is plugged in at that port."
    end

    test "a port without Fermix firmware links the install guide and tries again",
         %{conn: conn} = ctx do
      facts = Goldens.running([Goldens.entry(:no_answer)], selected: @path)
      view = manage_page(conn, ctx, facts)

      guide =
        hd(Goldens.status(Goldens.base(provider_opts: [status: facts]))["ports"])["install_guide"]

      assert port(view) |> render() =~ escaped("This USB device isn't running Fermix firmware.")
      link = view |> element(~s([data-path="#{@path}"] a), "Open install guide") |> render()
      assert link =~ ~s(href="#{guide}")
      assert link =~ ~s(rel="noopener noreferrer")

      view |> element(~s([data-path="#{@path}"] button), "Try again") |> render_click()
      assert_receive {:accessories_called, :retry, [@path]}
    end

    test "a released port is reconnected", %{conn: conn} = ctx do
      view = manage_page(conn, ctx, Goldens.running([Goldens.entry(:released)]))

      assert port(view) |> render() =~ "Install the firmware update now, then choose Reconnect."
      view |> element(~s([data-path="#{@path}"] button), "Reconnect") |> render_click()

      assert_receive {:accessories_called, :reconnect, [@path]}
    end

    test "a watcher that ends is looked for again", %{conn: conn} = ctx do
      view = manage_page(conn, ctx, Goldens.running([]))
      page = view.pid
      assert_receive {:accessories_called, :subscribe, [^page]}

      send(ctx.watcher, :stop)
      assert_receive {:scheduled, {:accessories_watch, :retry} = retry, 1_000}

      send(page, retry)
      assert_receive {:accessories_called, :subscribe, [^page]}
    end

    # No credential, pairing attempt or code ever rides a link, and the page
    # never asks the browser for its serial ports: the daemon holds the port.
    test "no secret or pairing token in any URL, and no browser serial API",
         %{conn: conn} = ctx do
      view = manage_page(conn, ctx, pairing_facts(enrollment(:revealed)))
      html = render(view)

      hrefs =
        ~r/(?:href|action|src)="([^"]*)"/
        |> Regex.scan(html, capture: :all_but_first)
        |> List.flatten()

      assert hrefs != []

      for url <- hrefs do
        refute url =~ @attempt
        refute url =~ @code
        refute url =~ "token"
      end

      refute html =~ @attempt
      refute html =~ "navigator.serial"
      refute html =~ "requestPort"

      app_js = File.read!(Path.expand("../../../assets/js/app.js", __DIR__))
      refute app_js =~ "navigator.serial"
      refute app_js =~ "requestPort"
    end
  end

  defp restore_env(app, key, :error), do: Application.delete_env(app, key)
  defp restore_env(app, key, {:ok, value}), do: Application.put_env(app, key, value)
  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  # Hermetic harness detection map (the `:harness_detector` seam shape) — no real
  # `codex`/`claude --version` subprocess is ever spawned in these tests.
  defp harness_detections(codex_available?, claude_available?) do
    %{
      "codex" => harness_detection("codex", codex_available?),
      "claude" => harness_detection("claude", claude_available?)
    }
  end

  defp harness_detection(vendor, false) do
    %{vendor: vendor, binary: nil, available?: false, version: nil, auth: :absent}
  end

  defp harness_detection(vendor, true) do
    %{
      vendor: vendor,
      binary: "/usr/bin/#{vendor}",
      available?: true,
      version: "#{vendor} 1.0.0",
      auth: :authenticated
    }
  end

  # --- remote-plugin picker fixtures --------------------------------------

  defp store_credential do
    Application.put_env(:fermix_core, :plugin_secrets, %{"acme" => "acme_pat_0123456789abcdef"})
  end

  # initialize -> initialized -> tools/list -> tools/call -> teardown.
  defp canned_session(call_response) do
    responses = [
      remote_json(
        200,
        remote_rpc(1, %{"protocolVersion" => "2025-06-18", "capabilities" => %{}}),
        [
          {"mcp-session-id", "sess-web-1"}
        ]
      ),
      {:ok, %{status: 202, headers: [], body: {:empty, ""}}},
      remote_json(200, remote_rpc(2, %{"tools" => [remote_live_descriptor()]})),
      call_response,
      {:ok, %{status: 200, headers: [], body: {:empty, ""}}}
    ]

    {:ok, agent} = Agent.start_link(fn -> responses end)
    agent
  end

  defp workspaces_result do
    body = %{
      "ok" => true,
      "workspaces" => [
        %{"id" => "ws_alpha", "name" => "Alpha"},
        %{"id" => "ws_beta", "name" => "Beta"}
      ]
    }

    remote_json(
      200,
      remote_rpc(3, %{"content" => [%{"type" => "text", "text" => Jason.encode!(body)}]})
    )
  end

  defp remote_json(status, body, headers \\ []) do
    {:ok,
     %{
       status: status,
       headers: [{"content-type", "application/json"}] ++ headers,
       body: {:json, Jason.encode!(body)}
     }}
  end

  defp remote_rpc(id, result), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}

  defp remote_live_descriptor do
    %{
      "name" => "acme_list_workspaces",
      "description" => "List workspaces.",
      "inputSchema" => remote_workspaces_parameters()
    }
  end

  defp remote_workspaces_parameters, do: %{"type" => "object", "properties" => %{}}

  # A plugin-api-3 `remote_mcp` plugin named `acme`. No hosted plugin has a
  # registered `SecretPaths` entry, so these tests seed the credential directly
  # (`store_credential/0`); the key form itself is proven on the Discord api_key
  # plugin above. Nothing in the picker keys on that name.
  #
  # INSTALLED, not dev_local: a remote manifest with no publisher signature is
  # refused by the provenance gate (M27 §9.3), so a dev_local fixture would
  # exercise a path the product does not have.
  defp write_remote_plugin(store) do
    manifest = %{
      "schema_version" => 2,
      "plugin_api" => 3,
      "min_core_version" => "0.1.0",
      "name" => "acme",
      "display_name" => "Acme",
      "description" => "Remote MCP fixture with a single-workspace resource scope.",
      "category" => "productivity",
      "version" => "1.0.0",
      "auth" => %{
        "type" => "api_key",
        "key_name" => "ACME_PERSONAL_ACCESS_TOKEN",
        "header" => "Authorization",
        "scheme" => "Bearer",
        "prompt" => "Paste an Acme personal access token"
      },
      "runtime" => %{
        "kind" => "remote_mcp",
        "transport" => "streamable_http",
        "protocol_version" => "2025-06-18",
        "base_url" => "https://mcp.acme.example",
        "mcp_path" => "/mcp",
        "tool_name_mode" => "preserve"
      },
      "tool_profiles" => [
        %{
          "name" => "retrieval",
          "display_name" => "Retrieval only",
          "default" => true,
          "required_credential_scope" => "read",
          "scope_visibility" => "none",
          "tools" => ["acme_search"]
        },
        %{
          "name" => "capture",
          "display_name" => "Retrieval and capture",
          "default" => false,
          "required_credential_scope" => "write",
          "scope_visibility" => "none",
          "tools" => ["acme_search", "acme_append"]
        }
      ],
      "setup_tools" => ["acme_list_workspaces"],
      "resource_scope" => %{
        "kind" => "single_workspace",
        "discovery_tool" => "acme_list_workspaces",
        "id_field" => "id",
        "label_field" => "name",
        "argument" => "workspaceId"
      },
      "budgets" => %{"agent_turn_calls" => 20, "agent_turn_paginated_calls" => 5},
      "result_contract" => %{
        "kind" => "json_boolean",
        "success_field" => "ok",
        "status_field" => "status",
        "message_field" => "message"
      },
      "tools" => [
        sign_remote_tool(%{
          "name" => "acme_list_workspaces",
          "description" => "List workspaces available to the connected token.",
          "policy_class" => "external_api",
          "read_only" => true,
          "replay_safe" => false,
          "required_credential_scope" => "read",
          "rail" => "mcp",
          "collection_policy" => nil,
          "argument_guards" => [],
          "parameters" => remote_workspaces_parameters(),
          "output_schema" => nil,
          "upstream_annotations" => nil
        }),
        sign_remote_tool(%{
          "name" => "acme_search",
          "description" => "Search a workspace.",
          "policy_class" => "external_api",
          "read_only" => true,
          "replay_safe" => true,
          "required_credential_scope" => "read",
          "rail" => "mcp",
          "collection_policy" => nil,
          "argument_guards" => [],
          "parameters" => %{
            "type" => "object",
            "properties" => %{
              "workspaceId" => %{"type" => "string"},
              "query" => %{"type" => "string"}
            }
          },
          "output_schema" => nil,
          "upstream_annotations" => nil
        }),
        sign_remote_tool(%{
          "name" => "acme_append",
          "description" => "Append to a note.",
          "policy_class" => "external_api",
          "read_only" => false,
          "replay_safe" => false,
          "required_credential_scope" => "write",
          "rail" => "mcp",
          "collection_policy" => nil,
          "argument_guards" => [],
          "parameters" => %{
            "type" => "object",
            "properties" => %{
              "workspaceId" => %{"type" => "string"},
              "text" => %{"type" => "string"}
            }
          },
          "output_schema" => nil,
          "upstream_annotations" => nil
        })
      ],
      "skills" => []
    }

    fixtures = Path.join(store, "fixtures")
    File.mkdir_p!(fixtures)
    DistStore.ensure!(store)
    DistVerifierStub.init()
    :ok = DistFixtures.install_remote_plugin(store, fixtures, "acme", "1.0.0", manifest)
    :ok = DistVerifierStub.allow("acme", "1.0.0")
  end

  defp write_helper_plugin(store) do
    manifest = %{
      "schema_version" => 2,
      "plugin_api" => 2,
      "min_core_version" => "0.1.0",
      "name" => "helperdemo",
      "display_name" => "Helper Demo",
      "description" => "A local plugin with a program of its own.",
      "category" => "productivity",
      "version" => "1.0.0",
      "auth" => %{"type" => "none"},
      "runtime" => %{"kind" => "binary", "command" => "helperdemo"},
      "tools" => [
        %{
          "name" => "helperdemo_read",
          "description" => "Read a note.",
          "read_only" => true,
          "rail" => "mcp"
        }
      ],
      "skills" => []
    }

    DistStore.ensure!(store)
    dir = DistStore.version_dir(store, "helperdemo", "1.0.0")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "plugin.json"), Jason.encode!(manifest))
    :ok = DistStore.activate(store, "helperdemo", "1.0.0")

    :ok =
      DistStore.record(store, "helperdemo", %{
        "version" => "1.0.0",
        "sha256" => String.duplicate("0", 64),
        "h1" => String.duplicate("0", 64),
        "plugin_api" => 2,
        "min_core_version" => "0.1.0"
      })
  end

  defp helper_source, do: {:plugin, "helperdemo"}

  defp helper_exited(tail) do
    {:ok, generation} = RuntimeStatus.register_owner(RuntimeStatus, helper_source(), self())
    :ok = RuntimeStatus.put_exited(RuntimeStatus, helper_source(), generation, tail)
  end

  defp helper_check, do: ~s|button[phx-click="plugin_check"][phx-value-name="helperdemo"]|

  defp helper_card, do: ~s|[data-plugin-name="helperdemo"]|
  defp helper_card(view), do: view |> element(helper_card()) |> render()

  defp open_plugins(conn) do
    {:ok, view, _html} = live(conn, "/setup")
    view |> element(~s|button[phx-value-tab="plugins"]|) |> render_click()
    view
  end

  defp sign_remote_tool(tool) do
    {:ok, digest} =
      CanonicalJson.descriptor_digest(
        Map.fetch!(tool, "name"),
        Map.fetch!(tool, "parameters"),
        Map.get(tool, "output_schema"),
        Map.get(tool, "upstream_annotations")
      )

    Map.put(tool, "descriptor_sha256", digest)
  end

  defp render_until_enabled(view), do: render_until(view, "Plugin enabled.")

  defp render_until(view, expected),
    do: render_until(view, expected, System.monotonic_time(:millisecond) + @arrival_ms)

  defp render_until(view, expected, deadline) do
    html = render(view)

    cond do
      html =~ expected ->
        html

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("expected rendered LiveView to include #{inspect(expected)}")

      true ->
        Process.sleep(25)
        render_until(view, expected, deadline)
    end
  end

  # The inverse of `render_until/2`: poll until `expected` is GONE. Returns
  # false once the budget is spent, so the caller still asserts.
  defp render_until_missing(view, expected, attempts \\ 400)

  defp render_until_missing(_view, _expected, 0), do: false

  defp render_until_missing(view, expected, attempts) do
    if render(view) =~ expected do
      Process.sleep(25)
      render_until_missing(view, expected, attempts - 1)
    else
      true
    end
  end

  describe "computer-use grant prompt" do
    # The grant impl is injected so the handler never fires a real macOS OS dialog.
    test "a full grant flashes success", %{conn: conn} do
      Application.put_env(:fermix_web, :computer_use_grant_impl, fn ->
        {:ok, %{screen_capture: true, input_control: true}}
      end)

      {:ok, view, _html} = live(conn, "/setup")
      assert render_hook(view, "computer_use_grant", %{}) =~ "macOS permissions granted."
    end

    test "a partial grant flashes the approve-the-prompts guidance", %{conn: conn} do
      Application.put_env(:fermix_web, :computer_use_grant_impl, fn ->
        {:ok, %{screen_capture: true, input_control: false}}
      end)

      {:ok, view, _html} = live(conn, "/setup")

      assert render_hook(view, "computer_use_grant", %{}) =~
               "Approve the Screen Recording and Accessibility prompts"
    end

    test "a sidecar error flashes the failure instead of crashing", %{conn: conn} do
      Application.put_env(:fermix_web, :computer_use_grant_impl, fn ->
        {:error, {:sidecar_missing, "/nope"}}
      end)

      {:ok, view, _html} = live(conn, "/setup")

      # (apostrophe in "Couldn't" is HTML-escaped in the rendered flash)
      assert render_hook(view, "computer_use_grant", %{}) =~ "open the permission prompts"
    end
  end

  # M34 native setup 7.6: the refusal executes in the daemon's two shared write
  # tails, so the browser door inherits it on every form submit. What the door
  # owes back is the daemon's own sentence and the one action that clears the
  # state; before this it rendered the refusal tuple and offered no way out.
  describe "settings file changed outside Fermix" do
    # `Settings.reload/1` pushes the whole parsed document into application
    # environment, which is wider than the keys the module setup restores, so
    # this block snapshots both applications and puts them back itself.
    setup %{tmp_home: tmp_home} do
      core = Application.get_all_env(:fermix_core)
      channels = Application.get_all_env(:fermix_channels)

      on_exit(fn ->
        restore_all_env(:fermix_core, core)
        restore_all_env(:fermix_channels, channels)
      end)

      path = Path.join(tmp_home, "config.toml")
      File.write!(path, seeded_settings())

      # What a running daemon has done by the time a browser reaches it: read
      # the file once and recorded it. Every write after this line is outside.
      :ok = RestartState.record_persisted_baseline()

      %{config_path: path}
    end

    test "the banner names the change and one reload lets the next save through",
         %{conn: conn, config_path: path} do
      File.write!(path, outside_settings())

      {:ok, view, html} = live(conn, "/setup")

      assert html =~ "The settings file changed outside Fermix."
      assert html =~ "compaction"
      assert html =~ "Reload settings from disk"
      assert html =~ ~s(phx-click="reload_settings")

      view |> element("button[phx-value-tab=\"sandbox\"]") |> render_click()

      refused = submit_sandbox(view)

      assert refused =~ "Save failed: The settings file changed outside Fermix."
      refute refused =~ "Sandbox saved."
      # The defect this covers: the raw refusal tuple reaching the operator.
      refute refused =~ "external_change"
      refute refused =~ ":compaction"

      reloaded = view |> element(~s|button[phx-click="reload_settings"]|) |> render_click()

      assert reloaded =~ "Settings reloaded from the settings file."
      refute reloaded =~ "The settings file changed outside Fermix."
      refute reloaded =~ ~s(phx-click="reload_settings")

      assert submit_sandbox(view) =~ "Sandbox saved."
    end

    # The other state, and it never offers a reload: the reload runs the same
    # parse that just failed, so the button would be a loop with no exit.
    test "an unreadable file shows the parser's own sentence and no reload",
         %{conn: conn, config_path: path} do
      File.write!(path, "[fermix_core.providers]\nopenai = 5\n")

      assert {:config_unreadable, sentence} = RestartState.config_state()

      {:ok, view, html} = live(conn, "/setup")

      assert html =~ escaped(sentence)
      refute html =~ ~s(phx-click="reload_settings")

      view |> element("button[phx-value-tab=\"sandbox\"]") |> render_click()

      refused = submit_sandbox(view)

      assert refused =~ escaped(sentence)
      refute refused =~ "config_unreadable"
      refute refused =~ "Sandbox saved."
    end
  end

  # The provider pane as it renders once a provider is selected for editing.
  defp provider_pane_html(view, provider) do
    view
    |> form(~s(form[phx-submit="save_provider"]), provider_form: %{provider: provider})
    |> render_change()
  end

  # The rendered <option> nodes of one realtime select, in document order.
  defp realtime_options(view, field) do
    view
    |> element(~s(select[name="realtime_form[#{field}]"]))
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find("option")
  end

  defp option_values(view, field), do: view |> realtime_options(field) |> Floki.attribute("value")

  defp option_labels(view, field) do
    view
    |> realtime_options(field)
    |> Enum.map(&(&1 |> Floki.text() |> String.trim()))
  end

  defp selected_options(view, field) do
    view
    |> realtime_options(field)
    |> Enum.filter(fn {_tag, attrs, _children} -> List.keymember?(attrs, "selected", 0) end)
    |> Floki.attribute("value")
  end

  defp submit_sandbox(view) do
    view
    |> form("form[phx-submit=\"save_sandbox\"]",
      sandbox_form: %{mode: "standard", profile: "assistant", env_allow: ""}
    )
    |> render_submit()
  end

  defp seeded_settings do
    """
    [fermix_core.compaction]
    threshold = 0.7
    """
  end

  defp outside_settings do
    """
    [fermix_core.compaction]
    threshold = 0.5
    """
  end

  # Puts an application's environment back exactly as it was: keys the body
  # added are deleted, keys it changed are restored.
  defp restore_all_env(app, saved) do
    app
    |> Application.get_all_env()
    |> Enum.reject(fn {key, _value} -> List.keymember?(saved, key, 0) end)
    |> Enum.each(fn {key, _value} -> Application.delete_env(app, key) end)

    Enum.each(saved, fn {key, value} -> Application.put_env(app, key, value) end)
  end
end
