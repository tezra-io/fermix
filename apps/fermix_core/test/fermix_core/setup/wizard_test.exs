defmodule FermixCore.Setup.WizardTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Auth.Store, as: AuthStore
  alias FermixCore.Computers.Switches
  alias FermixCore.Memory.Repo, as: MemoryRepo
  alias FermixCore.Realtime.Config, as: RealtimeConfig
  alias FermixCore.Sandbox.Config, as: SandboxConfig
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.SecretWriter
  alias FermixCore.Setup.Wizard

  # Reports every keychain read to the pid in `:wizard_test_reporter`, so a test
  # can assert a code path resolves ZERO `@keyring` secrets from the OS keychain.
  defmodule ReadRecordingWriter do
    @behaviour FermixCore.Setup.SecretWriter

    @impl true
    def available?(_opts \\ []), do: true

    # A probe reads nothing; these doubles stand in for a store that answers.
    @impl true
    def probe(opts \\ []),
      do: %{store: Keyword.get(opts, :store, :keyring), state: :available, sentence: "double"}

    @impl true
    def get(key, _opts \\ []) do
      send(Application.get_env(:fermix_core, :wizard_test_reporter), {:secret_read, key})
      {:ok, "resolved-" <> to_string(key)}
    end

    @impl true
    def put(_key, _value, _opts \\ []), do: :ok

    @impl true
    def delete(_key, _opts \\ []), do: raise("the wizard must never delete a secret")

    @impl true
    def command_source(key, _opts \\ []) do
      %{source: :command, command: "recording", args: [to_string(key)]}
    end
  end

  # Sections of this computer's machine.toml that a save here applies to app env.
  # A save takes each one it did not change from that file
  # (`ConfigStore.save_changes/3`), so an answer that only repeats what an
  # earlier test left in app env is no change, and the empty home's default is
  # saved in its place. Every test starts from the empty home's own.
  @machine_sections [:computer_use, :computer_history, :computer, :harness, :browser]

  setup do
    machine_sections =
      Enum.map(@machine_sections, &{&1, Application.fetch_env(:fermix_core, &1)})

    providers = Application.fetch_env(:fermix_core, :providers)
    # Every save applies its sandbox to app env, and a provider key answer adds
    # a keyring-backed `[sandbox.env]` allow entry under the stub writer.
    sandbox = Application.fetch_env(:fermix_core, :sandbox)
    # A tool key answer (the Gemini image key) lands in `:tools` resolved, and
    # every save re-secures whatever plaintext the live snapshot carries, so a
    # key one test saved is written again by the next test's save.
    tools = Application.fetch_env(:fermix_core, :tools)
    telegram = Application.fetch_env(:fermix_channels, :telegram)
    whatsapp = Application.fetch_env(:fermix_channels, :whatsapp)
    discord = Application.fetch_env(:fermix_channels, :discord)
    slack = Application.fetch_env(:fermix_channels, :slack)
    signal = Application.fetch_env(:fermix_channels, :signal)
    imessage = Application.fetch_env(:fermix_channels, :imessage)
    acp = Application.fetch_env(:fermix_channels, :acp)
    mobile = Application.fetch_env(:fermix_channels, :mobile)
    personalization = Application.get_env(:fermix_core, :personalization, [])
    agent = Application.get_env(:fermix_core, :agent, [])
    realtime = Application.get_env(:fermix_core, :realtime, [])
    open_loops = Application.fetch_env(:fermix_core, :open_loops)
    trace_retention = Application.fetch_env(:fermix_core, :trace_retention)
    secret_writer = Application.get_env(:fermix_core, :secret_writer)
    fermix_home = System.get_env("FERMIX_HOME")
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-wizard")

    System.put_env("FERMIX_HOME", tmp_home)
    FermixTestSupport.SecretWriterStub.reset()
    Application.put_env(:fermix_core, :secret_writer, FermixTestSupport.SecretWriterStub)
    Enum.each(@machine_sections, &Application.put_env(:fermix_core, &1, []))
    Application.put_env(:fermix_core, :providers, [])
    Application.put_env(:fermix_core, :tools, [])
    Application.delete_env(:fermix_channels, :telegram)
    Application.put_env(:fermix_channels, :whatsapp, [])
    Application.put_env(:fermix_channels, :discord, [])
    Application.put_env(:fermix_channels, :slack, [])
    Application.put_env(:fermix_channels, :signal, [])
    Application.put_env(:fermix_channels, :imessage, enabled: false)
    # These tests assert which channels come back enabled, so every channel must
    # start from its production baseline rather than whatever an earlier module
    # left in the global app env.
    Application.put_env(:fermix_channels, :acp, enabled: false, mode: :gateway)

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

    Application.put_env(:fermix_core, :personalization,
      user_name: "Test User",
      timezone: "UTC",
      communication_style: "neutral and direct"
    )

    Application.put_env(:fermix_core, :agent, name: "fermix")

    on_exit(fn ->
      Enum.each(machine_sections, fn {key, value} -> restore_env(:fermix_core, key, value) end)
      restore_env(:fermix_core, :providers, providers)
      restore_env(:fermix_core, :sandbox, sandbox)
      restore_env(:fermix_core, :tools, tools)
      restore_env(:fermix_channels, :telegram, telegram)
      restore_env(:fermix_channels, :whatsapp, whatsapp)
      restore_env(:fermix_channels, :discord, discord)
      restore_env(:fermix_channels, :slack, slack)
      restore_env(:fermix_channels, :signal, signal)
      restore_env(:fermix_channels, :imessage, imessage)
      restore_env(:fermix_channels, :acp, acp)
      restore_env(:fermix_channels, :mobile, mobile)
      Application.put_env(:fermix_core, :personalization, personalization)
      Application.put_env(:fermix_core, :agent, agent)
      Application.put_env(:fermix_core, :realtime, realtime)
      restore_env(:fermix_core, :open_loops, open_loops)
      restore_env(:fermix_core, :trace_retention, trace_retention)
      restore_secret_writer(secret_writer)
      FermixTestSupport.SecretWriterStub.reset()

      case fermix_home do
        nil -> System.delete_env("FERMIX_HOME")
        value -> System.put_env("FERMIX_HOME", value)
      end

      FermixTestSupport.SafeRm.rm_rf!(tmp_home)
    end)

    :ok
  end

  # The mobile channel has no setup prompt: setup never asks, and a hand-written
  # section survives a save that knows nothing about it. Since M51 the
  # management `channels.mobile` section writes its five rows through this
  # pipeline, so those five answers land and every other mobile answer (the
  # push credentials above all) is still ignored.
  describe "mobile has no wizard surface" do
    test "no setup or reconfigure prompt mentions mobile, on a fresh or enabled install" do
      assert_no_mobile_prompts(Wizard.report().wizard)

      # A hand-enabled channel must not resurrect the step either: the flag is
      # the whole UI, so an enabled install is asked exactly as much as a
      # dormant one — nothing.
      Application.put_env(:fermix_channels, :mobile,
        enabled: true,
        mode: :listener,
        port: 4_040,
        push: [enabled: true, team_id: "ABCDE12345", environment: "production"]
      )

      assert_no_mobile_prompts(Wizard.report().wizard)
    end

    test "injected push answers are ignored and never reach config.toml" do
      assert {:ok, _report} =
               Wizard.save_answers(Wizard.report().wizard,
                 mobile_push_enabled: "true",
                 mobile_push_team_id: "ABCDE12345",
                 mobile_push_key_id: "KEY987",
                 mobile_push_key: "private-key-must-not-persist",
                 mobile_push_topic: "io.tezra.fermix.app",
                 mobile_push_environment: "development"
               )

      contents = File.read!(ConfigStore.path())
      refute contents =~ "private-key-must-not-persist"
      refute contents =~ "ABCDE12345"
      refute contents =~ "KEY987"
      refute contents =~ "io.tezra.fermix.app"

      assert {:ok, snapshot} = ConfigStore.load_runtime_config()
      mobile = snapshot.fermix_channels |> Keyword.fetch!(:mobile)
      assert Keyword.get(mobile, :enabled) == false
      assert Keyword.get(mobile, :port) == 4031
      assert Keyword.get(mobile, :push) |> Keyword.get(:team_id) == nil
    end

    test "the five channels.mobile answers are written, merged into the block" do
      assert {:ok, _report} =
               Wizard.save_answers(Wizard.report().wizard,
                 mobile_enabled: "true",
                 mobile_iroh: false,
                 mobile_port: 4040,
                 mobile_bind: "127.0.0.1",
                 mobile_advertise_mdns: false,
                 mobile_push_team_id: "ABCDE12345"
               )

      contents = File.read!(ConfigStore.path())
      refute contents =~ "ABCDE12345"

      assert {:ok, snapshot} = ConfigStore.load_runtime_config()
      mobile = snapshot.fermix_channels |> Keyword.fetch!(:mobile)
      assert Keyword.get(mobile, :enabled) == true
      assert Keyword.get(mobile, :iroh) == false
      assert Keyword.get(mobile, :port) == 4040
      assert Keyword.get(mobile, :bind) == "127.0.0.1"
      assert Keyword.get(mobile, :advertise_mdns) == false
      assert Keyword.get(mobile, :mode) == :listener
      assert Keyword.get(mobile, :push) |> Keyword.get(:team_id) == nil
    end

    test "a mobile port given as text is refused rather than guessed at" do
      assert_raise ArgumentError, "Port must be a whole number between 1024 and 65535.", fn ->
        Wizard.save_answers(Wizard.report().wizard, mobile_port: "4040")
      end
    end

    # Web setup round-trips the live config to disk on every save, so a section
    # the form does not own is only safe if the save pipeline preserves it. A
    # hand-enabled mobile block that a telegram save silently reverted would
    # un-enable the channel behind the operator's back.
    test "a hand-written enabled mobile section survives an unrelated wizard save" do
      File.write!(ConfigStore.path(), """
      [fermix_channels.mobile]
      enabled = true
      mode = "listener"
      port = 4040
      bind = "127.0.0.1"
      advertise_mdns = false

      [fermix_channels.mobile.push]
      enabled = true
      team_id = "ABCDE12345"
      key_id = "KEY987"
      topic = "io.tezra.fermix.app"
      environment = "development"
      """)

      # Boot hydrates app env from the persisted document; the wizard snapshot
      # reads app env, so this is the state a running daemon saves from.
      assert {:ok, persisted} = ConfigStore.load_runtime_config()

      Application.put_env(
        :fermix_channels,
        :mobile,
        Keyword.fetch!(persisted.fermix_channels, :mobile)
      )

      assert {:ok, _report} =
               Wizard.save_answers(Wizard.report().wizard, telegram_owner_user_id: "owner-1")

      assert {:ok, saved} = ConfigStore.load_runtime_config()
      mobile = saved.fermix_channels |> Keyword.fetch!(:mobile)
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
  end

  defp assert_no_mobile_prompts(state) do
    Enum.each([Wizard.prompts(state), Wizard.reconfigure_prompts(state)], fn prompts ->
      Enum.each(prompts, fn prompt ->
        refute to_string(prompt.key) =~ "mobile"
        refute String.downcase(Map.get(prompt, :label, "")) =~ "mobile"
        refute String.downcase(Map.get(prompt, :label, "")) =~ "apns"
      end)
    end)
  end

  test "report returns deterministic wizard state for incomplete config" do
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)

    report = Wizard.report()

    assert report.status == :setup_required
    assert report.wizard.step == :provider
    assert report.wizard.config_snapshot == ConfigStore.current_snapshot()

    assert Enum.any?(report.wizard.validation_errors, fn failure ->
             failure.component == "provider:openai"
           end)
  end

  test "report treats telegram channel as enabled when enabled flag is unset" do
    Application.put_env(:fermix_core, :providers,
      openai: [auth_mode: :api_key, api_key: "sk-test-123"]
    )

    Application.put_env(:fermix_channels, :telegram, bot_token: "bot-token")

    report = Wizard.report()

    assert report.status == :ready
    assert report.wizard.enabled_channels == [:telegram]
  end

  test "report treats disabled telegram channel as optional and hidden" do
    Application.put_env(:fermix_core, :providers,
      openai: [auth_mode: :api_key, api_key: "sk-test-123"]
    )

    Application.put_env(:fermix_channels, :telegram, enabled: false)

    report = Wizard.report()

    assert report.status == :ready
    assert report.wizard.enabled_channels == []

    refute Enum.any?(report.failures, fn failure ->
             failure.component == "channel:telegram"
           end)
  end

  test "report marks restart required when persisted config cannot be read" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(Path.join(tmp_home, "config.toml"))

    Application.put_env(:fermix_core, :providers,
      openai: [auth_mode: :api_key, api_key: "sk-test-123"]
    )

    Application.put_env(:fermix_channels, :telegram, enabled: false)

    assert Wizard.report().restart_required?
  end

  test "report computes restart_required? without resolving keyring secrets" do
    # apply_snapshot/1 hydrates more env keys than the shared setup restores.
    extra_keys = [
      :jobs,
      :routing,
      :compaction,
      :memory,
      :computer_use,
      :tools,
      :plugins,
      :oauth,
      :plugin_secrets,
      :profile,
      :sandbox
    ]

    saved = Enum.map(extra_keys, fn key -> {key, Application.fetch_env(:fermix_core, key)} end)

    on_exit(fn ->
      Enum.each(saved, fn {key, value} -> restore_env(:fermix_core, key, value) end)
    end)

    start_memory_repo!()
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)

    assert {:ok, _report} =
             Wizard.report().wizard
             |> Wizard.save_answers(openai_api_key: "sk-boot-resolved")

    # Simulate boot: hydrate app env from disk while the stub can resolve.
    {:ok, snapshot} = ConfigStore.load_runtime_config(resolve_secrets: false)
    :ok = ConfigStore.apply_snapshot(snapshot)

    before = Wizard.report().restart_required?

    # Disk stores `@keyring`; app env holds the boot-resolved value. The answer
    # must not depend on reading the OS keychain, so an unavailable backend must
    # not flip it in either direction — which is the property this guards, and
    # it is asserted as "unchanged" rather than as a fixed boolean because the
    # answer now compares live application environment against what this VM
    # booted with, not against the document on disk.
    Application.put_env(:fermix_core, :secret_writer, FermixTestSupport.UnavailableSecretWriter)

    {report, _log} = with_log(fn -> Wizard.report() end)

    assert report.restart_required? == before
  end

  test "building reconfigure prompts does not resolve @keyring secrets from the keychain" do
    # Setup-latency regression: prompt building calls persisted_snapshot/0, which
    # resolved every @keyring sentinel through the OS keychain (one `security`
    # subprocess per secret) on every setup-page load — even though the prompt
    # logic only tests PRESENCE, and an @keyring sentinel is already non-blank.
    start_memory_repo!()

    {:ok, _} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        openai_api_key: "sk-test-123",
        telegram_bot_token: "bot-token",
        telegram_owner_user_id: "111"
      )

    state = Wizard.report().wizard

    on_exit(fn -> Application.delete_env(:fermix_core, :wizard_test_reporter) end)
    Application.put_env(:fermix_core, :wizard_test_reporter, self())
    Application.put_env(:fermix_core, :secret_writer, ReadRecordingWriter)

    _prompts = Wizard.reconfigure_prompts(state)

    refute_received {:secret_read, _},
                    "prompt building resolved an @keyring secret via the keychain"
  end

  test "report surfaces enabled whatsapp, discord, slack, and signal channel failures" do
    Application.put_env(:fermix_core, :providers,
      openai: [auth_mode: :api_key, api_key: "sk-test-123"]
    )

    Application.put_env(:fermix_channels, :telegram, enabled: false)
    Application.put_env(:fermix_channels, :whatsapp, enabled: true, mode: :webhook)
    Application.put_env(:fermix_channels, :discord, enabled: true, mode: :gateway)
    Application.put_env(:fermix_channels, :slack, enabled: true, mode: :webhook)
    Application.put_env(:fermix_channels, :signal, enabled: true, mode: :subprocess)

    report = Wizard.report()

    # Channel failures are advisory: they stay in the list so every surface can
    # render them, and they are not a reason to call setup unfinished. A
    # personalization or provider failure is what gates.
    assert report.status == :ready
    assert Enum.all?(report.failures, &(&1.gating == false))
    assert :whatsapp in report.wizard.enabled_channels
    assert :discord in report.wizard.enabled_channels
    assert :slack in report.wizard.enabled_channels
    assert :signal in report.wizard.enabled_channels

    assert Enum.any?(report.failures, &(&1.component == "channel:whatsapp"))
    assert Enum.any?(report.failures, &(&1.component == "channel:discord"))
    assert Enum.any?(report.failures, &(&1.component == "channel:slack"))
    assert Enum.any?(report.failures, &(&1.component == "channel:signal"))
  end

  test "report surfaces an enabled iMessage channel and its failure" do
    Application.put_env(:fermix_core, :providers,
      openai: [auth_mode: :api_key, api_key: "sk-test-123"]
    )

    Application.put_env(:fermix_channels, :telegram, enabled: false)
    Application.put_env(:fermix_channels, :imessage, enabled: true)

    report = Wizard.report()

    assert report.status == :ready
    assert :imessage in report.wizard.enabled_channels
    assert Enum.any?(report.failures, &(&1.component == "channel:imessage" and not &1.gating))
  end

  # M54 §10.2 and M53 APP-5 from this channel's first release: saving the
  # owner or the guests never switches iMessage on, and the transport is the
  # registry's, so no `mode` is written either. The account is the helper's to
  # derive when the recipients are confirmed, so no `posture` is written.
  test "save_answers persists the iMessage owner and guests without switching it on" do
    Application.put_env(:fermix_core, :providers,
      openai: [auth_mode: :api_key, api_key: "sk-test-123"]
    )

    Application.put_env(:fermix_channels, :telegram, enabled: false)
    start_memory_repo!()

    assert {:ok, _report} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               imessage_owner_user_id: "+1 555 123 4567",
               imessage_allowed_sender_ids: "Friend@Example.com, +15550001111"
             )

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    imessage = Keyword.fetch!(persisted.fermix_channels, :imessage)

    refute Keyword.get(imessage, :enabled) == true
    refute Keyword.has_key?(imessage, :mode)
    refute Keyword.has_key?(imessage, :posture)
    assert Keyword.get(imessage, :owner_user_id) == "+15551234567"
    assert Keyword.get(imessage, :allowed_sender_ids) == ["friend@example.com", "+15550001111"]
  end

  test "an empty guests answer clears the iMessage guest list" do
    Application.put_env(:fermix_core, :providers,
      openai: [auth_mode: :api_key, api_key: "sk-test-123"]
    )

    Application.put_env(:fermix_channels, :telegram, enabled: false)

    Application.put_env(:fermix_channels, :imessage, allowed_sender_ids: ["friend@example.com"])

    start_memory_repo!()

    assert {:ok, _report} =
             Wizard.report().wizard |> Wizard.save_answers(imessage_allowed_sender_ids: "")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    assert Keyword.fetch!(persisted.fermix_channels, :imessage)[:allowed_sender_ids] == []
  end

  # The ACP surface is one boolean with no secret and no interactive step, so the
  # whole wizard contract is: the answer flips `enabled`, and it shows up as an
  # enabled channel (M29 §9 item 3).
  test "save_answers persists the acp toggle both ways and lists it as enabled" do
    acp = Application.fetch_env(:fermix_channels, :acp)
    on_exit(fn -> restore_env(:fermix_channels, :acp, acp) end)
    Application.put_env(:fermix_channels, :acp, enabled: false)
    start_memory_repo!()

    assert {:ok, report} =
             Wizard.report().wizard
             |> Wizard.save_answers(openai_api_key: "sk-test-123", acp_enabled: "true")

    assert :acp in report.wizard.enabled_channels
    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    assert Keyword.fetch!(persisted.fermix_channels, :acp) == [enabled: true]

    assert {:ok, report} = Wizard.save_answers(report.wizard, acp_enabled: false)

    refute :acp in report.wizard.enabled_channels
    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    assert Keyword.fetch!(persisted.fermix_channels, :acp) == [enabled: false]
  end

  # The outbound proxy (`[fermix_core.network]`): an answer sets it, a blank
  # answer removes it, an absent answer leaves it, and a value the section would
  # refuse at boot is refused here, with the same sentence and without the value.
  test "save_answers persists, keeps and clears the outbound proxy" do
    network = Application.fetch_env(:fermix_core, :network)
    on_exit(fn -> restore_env(:fermix_core, :network, network) end)
    Application.put_env(:fermix_core, :network, [])
    start_memory_repo!()

    assert {:ok, report} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               openai_api_key: "sk-test-123",
               proxy: "http://proxy.corp.test:3128",
               proxy_bypass: "ollama.internal, .corp.test"
             )

    assert {:ok, persisted} = ConfigStore.load_runtime_config()

    assert Keyword.fetch!(persisted.fermix_core, :network) == [
             proxy: "http://proxy.corp.test:3128",
             proxy_bypass: ["ollama.internal", ".corp.test"]
           ]

    # An unrelated save leaves the section alone.
    assert {:ok, report} = Wizard.save_answers(report.wizard, default_model: "gpt-6-astra")
    assert {:ok, persisted} = ConfigStore.load_runtime_config()

    assert Keyword.fetch!(persisted.fermix_core, :network)[:proxy] ==
             "http://proxy.corp.test:3128"

    # A blank answer removes the proxy; the bypass list stays, inert.
    assert {:ok, _report} = Wizard.save_answers(report.wizard, proxy: "")
    assert {:ok, persisted} = ConfigStore.load_runtime_config()

    assert Keyword.fetch!(persisted.fermix_core, :network) == [
             proxy_bypass: ["ollama.internal", ".corp.test"]
           ]
  end

  test "save_answers refuses a proxy the daemon could not use, without printing it" do
    network = Application.fetch_env(:fermix_core, :network)
    on_exit(fn -> restore_env(:fermix_core, :network, network) end)
    Application.put_env(:fermix_core, :network, [])
    start_memory_repo!()

    error =
      assert_raise ArgumentError, fn ->
        Wizard.report().wizard
        |> Wizard.save_answers(proxy: "http://user:hunter2@proxy.corp.test:3128")
      end

    assert error.message =~ "[fermix_core.network] proxy"
    refute error.message =~ "hunter2"
    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    assert Keyword.get(persisted.fermix_core, :network, []) == []
  end

  test "save_answers persists config, creates workspace directories, and updates readiness" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    {:ok, report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        openai_api_key: "sk-test-123",
        telegram_bot_token: "bot-token",
        telegram_owner_user_id: "111",
        compaction_threshold: "0.8",
        review_interval_hours: "48"
      )

    assert report.status == :ready
    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.providers.openai]"
    assert contents =~ ~s(api_key = "@keyring")
    assert contents =~ ~s(bot_token = "@keyring")
    refute contents =~ "sk-test-123"
    refute contents =~ "bot-token"

    assert Enum.all?(["skills", "journals", "traces", "logs"], fn dir ->
             File.dir?(Path.join(tmp_home, dir))
           end)

    assert {:ok, persisted} = ConfigStore.load_runtime_config()

    openai = persisted.fermix_core |> Keyword.get(:providers, []) |> Keyword.get(:openai, [])
    compaction = Keyword.get(persisted.fermix_core, :compaction, [])
    memory = Keyword.get(persisted.fermix_core, :memory, [])
    telegram = Keyword.get(persisted.fermix_channels, :telegram, [])

    refute Keyword.has_key?(openai, :auth_mode)
    assert Keyword.get(openai, :api_key) == "sk-test-123"
    assert Keyword.get(telegram, :enabled) == true
    assert Keyword.get(telegram, :mode) == :webhook
    assert Keyword.get(telegram, :bot_token) == "bot-token"
    assert Keyword.get(telegram, :owner_user_id) == "111"
    refute Keyword.has_key?(telegram, :allowed_user_ids)
    assert Keyword.get(compaction, :threshold) == 0.8
    assert Keyword.get(memory, :review_interval_hours) == 48
  end

  test "save_answers persists a bot name to [fermix_core.agent].name, not personalization" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-botname")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    start_memory_repo!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(openai_api_key: "sk-test-123", bot_name: "Aria")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()

    agent = Keyword.get(persisted.fermix_core, :agent, [])
    personalization = Keyword.get(persisted.fermix_core, :personalization, [])

    # Identity lives in the agent block (source of truth for IDENTITY.md), and is
    # never mixed into the user-scoped personalization block.
    assert Keyword.get(agent, :name) == "Aria"
    refute Keyword.has_key?(personalization, :bot_name)
  end

  test "save_answers leaves the bot name untouched when bot_name is blank" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-botname-blank")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    start_memory_repo!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(openai_api_key: "sk-test-123", bot_name: "")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    agent = Keyword.get(persisted.fermix_core, :agent, [])
    # Blank input writes no name of its own; the config default ("fermix") stands.
    assert Keyword.get(agent, :name) == "fermix"
  end

  test "save_answers persists xai provider, model, and reasoning effort" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-xai")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _report} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "xai",
               xai_api_key: "xai-key",
               default_model: "grok-4.3",
               reasoning_effort: "high"
             )

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    agent = Keyword.get(persisted.fermix_core, :agent, [])
    xai = persisted.fermix_core |> Keyword.get(:providers, []) |> Keyword.get(:xai, [])

    # save_answers writes the primary flag, never [fermix_core.agent].provider.
    refute Keyword.has_key?(agent, :provider)
    assert Keyword.get(xai, :primary) == true
    assert Keyword.get(xai, :api_key) == "xai-key"
    assert Keyword.get(xai, :default_model) == "grok-4.3"
    assert Keyword.get(xai, :reasoning_effort) == :high
  end

  test "save_answers persists a distinct subagent_model to [fermix_core.routing]" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-subagent-model")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _report} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "openai",
               openai_api_key: "sk-x",
               default_model: "gpt-5.5",
               subagent_model: "gpt-5.4-mini"
             )

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    routing = Keyword.get(persisted.fermix_core, :routing, [])
    assert Keyword.get(routing, :subagent_model) == "gpt-5.4-mini"
  end

  test "save_answers omits subagent_model when it equals the main model (inherit)" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-subagent-same")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _report} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "openai",
               openai_api_key: "sk-x",
               default_model: "gpt-5.5",
               subagent_model: "gpt-5.5"
             )

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    routing = Keyword.get(persisted.fermix_core, :routing, [])
    refute Keyword.has_key?(routing, :subagent_model)
  end

  test "a save that carries no subagent_model answer preserves the existing value" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-subagent-preserve")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "openai",
               openai_api_key: "sk-x",
               default_model: "gpt-5.5",
               subagent_model: "gpt-5.4-mini"
             )

    # A later save with NO subagent_model answer (another tab/provider) must NOT wipe it.
    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(anthropic_api_key: "sk-ant")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    routing = Keyword.get(persisted.fermix_core, :routing, [])
    assert Keyword.get(routing, :subagent_model) == "gpt-5.4-mini"
  end

  test "save_answers persists a harness default_vendor to [fermix_core.harness]" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-harness-vendor")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _report} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "openai",
               openai_api_key: "sk-x",
               harness_default_vendor: "codex"
             )

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    harness = Keyword.get(persisted.fermix_core, :harness, [])
    assert Keyword.get(harness, :default_vendor) == "codex"
  end

  test "save_answers grants and revokes harness consent via [fermix_core.harness] approved" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-harness-approved")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "openai",
               openai_api_key: "sk-x",
               harness_approved: true
             )

    assert {:ok, granted} = ConfigStore.load_runtime_config()
    assert granted.fermix_core |> Keyword.get(:harness, []) |> Keyword.get(:approved) == true

    # `false` clears the key back to the default, which this computer's
    # machine.toml writes as it is (M98 D5: the table always says it).
    assert {:ok, _} = Wizard.report().wizard |> Wizard.save_answers(harness_approved: false)

    assert {:ok, revoked} = ConfigStore.load_runtime_config()
    assert revoked.fermix_core |> Keyword.get(:harness, []) |> Keyword.get(:approved) == false

    assert tmp_home |> Path.join("machine.toml") |> File.read!() =~
             "[fermix_core.harness]\napproved = false"

    refute tmp_home |> Path.join("config.toml") |> File.read!() =~ "approved"
  end

  test "save_answers writes skill_curation enabled only on decline" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-skill-curation")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    # Declining writes the explicit disable.
    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "openai",
               openai_api_key: "sk-x",
               skill_curation_enabled: "no"
             )

    assert {:ok, declined} = ConfigStore.load_runtime_config()

    assert declined.fermix_core |> Keyword.get(:skill_curation, []) |> Keyword.get(:enabled) ==
             false

    # Accepting writes NOTHING — the default is already true.
    assert {:ok, _} =
             Wizard.report().wizard |> Wizard.save_answers(skill_curation_enabled: "yes")

    assert {:ok, accepted} = ConfigStore.load_runtime_config()

    refute accepted.fermix_core
           |> Keyword.get(:skill_curation, [])
           |> Keyword.has_key?(:enabled)
  end

  test "a save with no skill_curation answer preserves an explicit disable" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-skill-curation-preserve")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "openai",
               openai_api_key: "sk-x",
               skill_curation_enabled: false
             )

    assert {:ok, _} = Wizard.report().wizard |> Wizard.save_answers(anthropic_api_key: "sk-ant")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()

    assert persisted.fermix_core |> Keyword.get(:skill_curation, []) |> Keyword.get(:enabled) ==
             false
  end

  # `[fermix_core.open_loops] enabled` defaults ON, as skill curation does, so
  # the answers write as its do. Each case starts from the production posture
  # (no app-env pin), since config/test.exs pins it off.
  test "save_answers writes open_loops enabled only on decline" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-open-loops")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.put_env(:fermix_core, :open_loops, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    # Declining writes the explicit disable.
    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "openai",
               openai_api_key: "sk-x",
               open_loops_enabled: "no"
             )

    assert {:ok, declined} = ConfigStore.load_runtime_config()
    assert Keyword.get(declined.fermix_core, :open_loops) == [enabled: false]

    assert File.read!(Path.join(tmp_home, "config.toml")) =~
             "[fermix_core.open_loops]\nenabled = false"

    # Accepting writes NOTHING: the default is already on.
    assert {:ok, _} = Wizard.report().wizard |> Wizard.save_answers(open_loops_enabled: "yes")

    assert {:ok, accepted} = ConfigStore.load_runtime_config()
    assert Keyword.get(accepted.fermix_core, :open_loops) == []
    refute File.read!(Path.join(tmp_home, "config.toml")) =~ "[fermix_core.open_loops]"
  end

  test "a blank or absent open_loops answer writes nothing and keeps the current state" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-open-loops-preserve")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.put_env(:fermix_core, :open_loops, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "openai",
               openai_api_key: "sk-x",
               open_loops_enabled: ""
             )

    refute File.read!(Path.join(tmp_home, "config.toml")) =~ "[fermix_core.open_loops]"

    assert {:ok, _} = Wizard.report().wizard |> Wizard.save_answers(open_loops_enabled: false)
    assert {:ok, _} = Wizard.report().wizard |> Wizard.save_answers(open_loops_enabled: "")
    assert {:ok, _} = Wizard.report().wizard |> Wizard.save_answers(anthropic_api_key: "sk-ant")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    assert Keyword.get(persisted.fermix_core, :open_loops) == [enabled: false]
  end

  # `[fermix_core.trace_retention] keep_all` is off unless the file says so, so
  # turning it on writes the key and turning it off removes it; the settings
  # door is the one writer, and setup asks nothing about it.
  test "save_answers writes trace_retention keep_all on true and removes it on false" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-trace-retention")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.put_env(:fermix_core, :trace_retention, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "openai",
               openai_api_key: "sk-x",
               trace_retention_keep_all: true
             )

    assert {:ok, kept} = ConfigStore.load_runtime_config()
    assert Keyword.get(kept.fermix_core, :trace_retention) == [keep_all: true]

    assert File.read!(Path.join(tmp_home, "config.toml")) =~
             "[fermix_core.trace_retention]\nkeep_all = true"

    assert {:ok, _} =
             Wizard.report().wizard |> Wizard.save_answers(trace_retention_keep_all: false)

    assert {:ok, bounded} = ConfigStore.load_runtime_config()
    assert Keyword.get(bounded.fermix_core, :trace_retention) == []
    refute File.read!(Path.join(tmp_home, "config.toml")) =~ "[fermix_core.trace_retention]"
  end

  test "a blank or absent trace_retention answer writes nothing and keeps the current state" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-trace-retention-preserve")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.put_env(:fermix_core, :trace_retention, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "openai",
               openai_api_key: "sk-x",
               trace_retention_keep_all: ""
             )

    refute File.read!(Path.join(tmp_home, "config.toml")) =~ "[fermix_core.trace_retention]"

    assert {:ok, _} =
             Wizard.report().wizard |> Wizard.save_answers(trace_retention_keep_all: true)

    assert {:ok, _} = Wizard.report().wizard |> Wizard.save_answers(trace_retention_keep_all: "")
    assert {:ok, _} = Wizard.report().wizard |> Wizard.save_answers(anthropic_api_key: "sk-ant")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    assert Keyword.get(persisted.fermix_core, :trace_retention) == [keep_all: true]
  end

  test "a trace_retention answer that is no switch's is refused" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-trace-retention-refused")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    start_memory_repo!()

    assert_raise ArgumentError, ~r/trace_retention_keep_all/, fn ->
      Wizard.report().wizard |> Wizard.save_answers(trace_retention_keep_all: "forever")
    end

    refute File.exists?(Path.join(tmp_home, "config.toml"))
  end

  # M106 §8: the skill-curation question names where proposals arrive: the
  # Fermix app as a place, every other inbox by its platform's word as before.
  test "the skill-curation question names the Fermix app as a place, a DM as it always did" do
    jobs = Application.fetch_env(:fermix_core, :jobs)
    on_exit(fn -> restore_env(:fermix_core, :jobs, jobs) end)

    Application.put_env(:fermix_core, :jobs,
      delivery_channels: FermixTestSupport.AppInbox.channels()
    )

    assert Wizard.skill_curation_label() =~ "Proposals will arrive in the Fermix app."

    Application.put_env(:fermix_core, :jobs, delivery_channels: %{})
    Application.put_env(:fermix_channels, :telegram, owner_user_id: "40017")

    assert Wizard.skill_curation_label() =~ "Proposals will arrive in telegram."
  end

  test "the open_loops question says a check-in arrives where the owner mentioned it" do
    label = Wizard.open_loops_label()

    assert label =~ "A check-in arrives in the chat where you mentioned it."
    assert label =~ "blank = yes"
  end

  test "save_answers clears the harness default_vendor when the answer is blank" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-harness-vendor-clear")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "openai",
               openai_api_key: "sk-x",
               harness_default_vendor: "claude"
             )

    # A blank answer ("no preference") must DELETE the key, never write "" —
    # the config validator rejects an empty default_vendor.
    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(harness_default_vendor: "")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    harness = Keyword.get(persisted.fermix_core, :harness, [])
    refute Keyword.has_key?(harness, :default_vendor)
  end

  test "a save that carries no harness_default_vendor answer preserves the existing value" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-harness-vendor-preserve")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "openai",
               openai_api_key: "sk-x",
               harness_default_vendor: "codex"
             )

    # A later save with NO harness_default_vendor answer (another tab) must NOT wipe it.
    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(anthropic_api_key: "sk-ant")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    harness = Keyword.get(persisted.fermix_core, :harness, [])
    assert Keyword.get(harness, :default_vendor) == "codex"
  end

  test "M12 provider fields persist: openrouter secret + ollama base_url (keyless)" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-m12-fields")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "openrouter",
               openrouter_api_key: "sk-or-key",
               default_model: "z-ai/glm-5.1"
             )

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               edit_provider: "ollama",
               ollama_base_url: "http://tail.example:11434/v1"
             )

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    providers = Keyword.get(persisted.fermix_core, :providers, [])

    # Secret routes through the writer stub; the snapshot stores a sentinel.
    assert Keyword.get(providers[:openrouter], :api_key) == "sk-or-key"
    assert Keyword.get(providers[:openrouter], :primary) == true
    assert Keyword.get(providers[:openrouter], :default_model) == "z-ai/glm-5.1"

    assert {:ok, "sk-or-key"} = FermixTestSupport.SecretWriterStub.get(:openrouter_api_key)

    # Plain field persists as-is; configuring ollama does not steal primary.
    assert Keyword.get(providers[:ollama], :base_url) == "http://tail.example:11434/v1"
    refute Keyword.get(providers[:ollama], :primary) == true

    contents = File.read!(ConfigStore.path())
    assert contents =~ "[fermix_core.providers.openrouter]"
    assert contents =~ ~s(api_key = "@keyring")
    assert contents =~ "[fermix_core.providers.ollama]"
    assert contents =~ ~s(base_url = "http://tail.example:11434/v1")
  end

  # `fermix setup --openai-base-url` and its two siblings: answers with no
  # descriptor setup field, so the wizard never asks for them, each written into
  # its own provider's block whichever provider is primary.
  test "save_answers writes each hosted provider's base URL answer into its own block" do
    start_memory_repo!()

    assert {:ok, _report} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "anthropic",
               anthropic_api_key: "sk-ant-test",
               openai_base_url: "http://127.0.0.1:18081/v1",
               anthropic_base_url: " http://127.0.0.1:18080/v1 ",
               xai_base_url: "https://xai-relay.example/v1"
             )

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    providers = Keyword.fetch!(persisted.fermix_core, :providers)

    assert providers[:openai][:base_url] == "http://127.0.0.1:18081/v1"
    assert providers[:anthropic][:base_url] == "http://127.0.0.1:18080/v1"
    assert providers[:xai][:base_url] == "https://xai-relay.example/v1"
    assert providers[:anthropic][:primary] == true
    refute providers[:openai][:primary] == true
    refute providers[:xai][:primary] == true
  end

  test "save_answers refuses a base URL that is not an absolute http(s) URL with a host" do
    start_memory_repo!()

    for value <- [
          "",
          "ftp://relay.example/v1",
          "localhost:18080/v1",
          "127.0.0.1:18080/v1",
          "http://",
          "http:relay.example",
          "/v1"
        ] do
      error =
        assert_raise ArgumentError, fn ->
          Wizard.save_answers(Wizard.report().wizard, anthropic_base_url: value)
        end

      assert error.message =~
               "--anthropic-base-url must be an absolute http:// or https:// URL with a host"
    end

    refute File.exists?(ConfigStore.path())
  end

  test "no setup or reconfigure question asks for a hosted provider's base URL" do
    keys = [:openai_base_url, :anthropic_base_url, :xai_base_url]
    state = Wizard.report().wizard

    asked =
      for provider <- ["openai", "anthropic", "xai"],
          prompt <-
            Wizard.prompts(state, provider: provider) ++
              Wizard.reconfigure_prompts(state, provider: provider),
          prompt.key in keys,
          do: prompt.key

    assert asked == []
  end

  test "M15 image fields persist: generate_image backend + model + google key (sentinel)" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-m15-image")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               image_backend: "google",
               image_model: "gemini-2.5-flash-image",
               google_api_key: "gm-secret"
             )

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    tools = Keyword.get(persisted.fermix_core, :tools, [])
    generate_image = Keyword.get(tools, :generate_image, [])

    assert Keyword.get(generate_image, :backend) == "google"
    assert Keyword.get(generate_image, :model) == "gemini-2.5-flash-image"
    # Secret routes through the writer stub; the snapshot stores a sentinel and
    # load resolves it back to plaintext.
    assert Keyword.get(generate_image, :google_api_key) == "gm-secret"
    assert {:ok, "gm-secret"} = FermixTestSupport.SecretWriterStub.get(:google_api_key)

    contents = File.read!(ConfigStore.path())
    assert contents =~ "[fermix_core.tools.generate_image]"
    assert contents =~ ~s(backend = "google")
    assert contents =~ ~s(google_api_key = "@keyring")
    refute contents =~ "gm-secret"
  end

  test "M15 image save rejects an unknown backend" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-m15-bad-backend")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert_raise ArgumentError, ~r/invalid image_backend/, fn ->
      Wizard.report().wizard
      |> Wizard.save_answers(image_backend: "midjourney")
    end
  end

  test "a newly configured provider stays a fallback when a primary already exists" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-fallback")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "anthropic",
               anthropic_api_key: "sk-ant",
               default_model: "claude-sonnet-4-6"
             )

    # Configure xai while anthropic is already primary: xai is a FALLBACK, NOT
    # auto-promoted — promotion is now an explicit "Set primary" action.
    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(xai_api_key: "xai-key")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    providers = Keyword.get(persisted.fermix_core, :providers, [])

    assert Keyword.get(providers[:anthropic], :primary) == true
    refute Keyword.get(providers[:xai], :primary) == true
    assert Keyword.get(providers[:xai], :api_key) == "xai-key"
    # The old primary keeps its settings.
    assert Keyword.get(providers[:anthropic], :api_key) == "sk-ant"
    assert Keyword.get(providers[:anthropic], :default_model) == "claude-sonnet-4-6"
  end

  test "editing a fallback provider's model writes to its block without stealing primary" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-edit-fallback")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    # openai primary, anthropic configured as a fallback.
    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(provider: "openai", openai_api_key: "sk-x")

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(anthropic_api_key: "sk-ant")

    # Edit the fallback's model (the web pane sends :edit_provider, not :provider).
    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(edit_provider: "anthropic", default_model: "claude-opus-4-8")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    providers = Keyword.get(persisted.fermix_core, :providers, [])

    # Model landed on anthropic's block; primary did NOT move.
    assert Keyword.get(providers[:anthropic], :default_model) == "claude-opus-4-8"
    assert Keyword.get(providers[:openai], :primary) == true
    refute Keyword.get(providers[:anthropic], :primary) == true
    refute Keyword.has_key?(providers[:openai], :default_model)
  end

  # Fast mode lands on the provider being edited, and only a provider whose
  # requests can carry it takes it: OpenAI Codex's plan route ignores the tier.
  test "fast mode lands on the edited provider and is refused where no route carries it" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-fast-mode")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(provider: "openai", openai_api_key: "sk-x")

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               edit_provider: "anthropic",
               anthropic_api_key: "sk-ant",
               fast: true
             )

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    providers = Keyword.get(persisted.fermix_core, :providers, [])
    assert Keyword.get(providers[:anthropic], :fast) == true
    refute Keyword.has_key?(providers[:openai], :fast)

    for provider <- ["openai_codex", "xai"] do
      error =
        assert_raise ArgumentError, fn ->
          Wizard.save_answers(Wizard.report().wizard, edit_provider: provider, fast: true)
        end

      assert error.message =~ "fast mode"
    end
  end

  test "an auto-promoted provider receives the same save's model/effort fields" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-promote-fields")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    # No explicit :provider answer — anthropic is newly configured, gets
    # auto-promoted, and the model/effort from the SAME save must land on
    # its block (promotion runs before the field writers, §4).
    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               anthropic_api_key: "sk-ant",
               default_model: "claude-opus-4-8",
               reasoning_effort: "high"
             )

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    providers = Keyword.get(persisted.fermix_core, :providers, [])

    assert Keyword.get(providers[:anthropic], :primary) == true
    assert Keyword.get(providers[:anthropic], :default_model) == "claude-opus-4-8"
    assert Keyword.get(providers[:anthropic], :reasoning_effort) == :high
    refute Keyword.has_key?(providers[:openai] || [], :default_model)
  end

  test "re-saving credentials for an already configured provider does not steal primary" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-no-steal")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(provider: "anthropic", anthropic_api_key: "sk-ant")

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(anthropic_api_key: "sk-ant-2")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    providers = Keyword.get(persisted.fermix_core, :providers, [])

    assert Keyword.get(providers[:anthropic], :primary) == true
  end

  test "explicitly checking another provider as primary clears only the old primary flag" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-switch")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               provider: "openai",
               openai_api_key: "sk-x",
               anthropic_api_key: "sk-ant"
             )

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(provider: "anthropic")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    providers = Keyword.get(persisted.fermix_core, :providers, [])

    assert Keyword.get(providers[:anthropic], :primary) == true
    assert Keyword.get(providers[:openai], :primary) == false
    assert Keyword.get(providers[:openai], :api_key) == "sk-x"
  end

  test "set_provider_auth_mode (CLI login path) never promotes a provider to primary" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-cli-no-promote")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(provider: "openai", openai_api_key: "sk-x")

    assert :ok =
             AuthStore.write("xai_oauth", %{
               auth_mode: "oauth_pkce",
               provider: "xai",
               tokens: %{access_token: "xai-at", refresh_token: nil},
               expires_at: nil,
               last_refresh: nil
             })

    assert {:ok, _} = Wizard.set_provider_auth_mode(:xai, :oauth)

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    providers = Keyword.get(persisted.fermix_core, :providers, [])

    assert Keyword.get(providers[:openai], :primary) == true
    refute Keyword.get(providers[:xai], :primary) == true
  end

  test "saving a Realtime API key does not demote the explicitly chosen primary" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-realtime-no-steal")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    # Operator explicitly chooses Codex as primary on the provider tab.
    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(provider: "openai_codex", default_model: "gpt-5.5")

    # Then sets a Realtime API key (which shares the OpenAI provider slot) with
    # NO :provider answer. This must not steal primary from Codex.
    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(realtime_api_key: "sk-realtime", realtime_enabled: "true")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    providers = Keyword.get(persisted.fermix_core, :providers, [])

    assert Keyword.get(providers[:openai_codex], :primary) == true
    refute Keyword.get(providers[:openai], :primary) == true
    # The Realtime key still lands in the shared OpenAI slot (behavior preserved).
    assert Keyword.get(providers[:openai], :api_key) == "sk-realtime"
  end

  # M70: the voice key is the key of the provider the voice model dials, so with
  # Grok it fills SpaceXAI's slot, and like every voice key it promotes no one.
  test "a voice key saved with the Grok model fills the SpaceXAI slot and promotes no one" do
    realtime_engine_home!()

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(
               realtime_enabled: "true",
               realtime_model: "grok-voice-3.0",
               realtime_api_key: "xai-voice-key"
             )

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    providers = Keyword.get(persisted.fermix_core, :providers, [])

    assert Keyword.get(providers[:xai], :api_key) == "xai-voice-key"
    refute Keyword.get(providers[:xai], :primary) == true
    assert providers |> Keyword.get(:openai, []) |> Keyword.get(:api_key) == nil
  end

  test "the voice-key prompt asks for the key of the voice model's own provider" do
    realtime_engine_home!()

    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(realtime_enabled: "true", realtime_model: "grok-voice-3.0")

    prompt =
      Wizard.report().wizard
      |> Wizard.reconfigure_prompts(realtime_enabled: true)
      |> Enum.find(&(&1.key == :realtime_api_key))

    assert %{provider: :xai, label: "SpaceXAI API key for Grok voice"} = prompt
  end

  test "a genuine OpenAI API-key save still auto-promotes openai" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-openai-promote")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    # A real OpenAI credential answer (not a Realtime side-write) still promotes
    # openai when nothing else is primary — §2/§4 first-time auto-promotion.
    assert {:ok, _} =
             Wizard.report().wizard
             |> Wizard.save_answers(openai_api_key: "sk-x")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    providers = Keyword.get(persisted.fermix_core, :providers, [])

    assert Keyword.get(providers[:openai], :primary) == true
  end

  test "save_answers writes all setup secrets through SecretWriter" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-secrets")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        openai_api_key: "sk-all-secrets",
        telegram_bot_token: "telegram-secret",
        telegram_owner_user_id: "111",
        whatsapp_access_token: "whatsapp-access-secret",
        whatsapp_phone_number_id: "phone-123",
        whatsapp_verify_token: "whatsapp-verify-secret",
        whatsapp_app_secret: "whatsapp-app-secret",
        whatsapp_owner_user_id: "222",
        discord_bot_token: "discord-secret",
        discord_bot_user_id: "333",
        discord_owner_user_id: "444",
        slack_bot_token: "slack-secret",
        slack_signing_secret: "slack-signing-secret",
        slack_owner_user_id: "555"
      )

    contents = File.read!(Path.join(tmp_home, "config.toml"))

    Enum.each(secret_bytes(), fn secret ->
      refute contents =~ secret
    end)

    assert contents =~ ~s(api_key = "@keyring")
    assert String.split(contents, ~s("@keyring")) |> length() == 9

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    openai = persisted.fermix_core |> Keyword.get(:providers, []) |> Keyword.get(:openai, [])
    channels = persisted.fermix_channels
    whatsapp = Keyword.get(channels, :whatsapp, [])
    discord = Keyword.get(channels, :discord, [])
    slack = Keyword.get(channels, :slack, [])

    assert Keyword.get(openai, :api_key) == "sk-all-secrets"
    assert Keyword.get(whatsapp, :access_token) == "whatsapp-access-secret"
    assert Keyword.get(whatsapp, :verify_token) == "whatsapp-verify-secret"
    assert Keyword.get(whatsapp, :app_secret) == "whatsapp-app-secret"
    assert Keyword.get(discord, :bot_token) == "discord-secret"
    assert Keyword.get(slack, :bot_token) == "slack-secret"
    assert Keyword.get(slack, :signing_secret) == "slack-signing-secret"
  end

  test "save_answers populates [sandbox.env.OPENAI_API_KEY] for the openai api key" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-sandbox-env")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.delete_env(:fermix_core, :sandbox)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        openai_api_key: "sk-sandbox-env",
        telegram_bot_token: "telegram-secret",
        telegram_owner_user_id: "111"
      )

    # The sandbox is this computer's own (M97 §4).
    contents = File.read!(Path.join(tmp_home, "machine.toml"))

    assert contents =~ ~s([sandbox.env.OPENAI_API_KEY])
    assert contents =~ ~s(source = "command")
    assert contents =~ ~s(command = "stub-keyring")

    assert contents =~
             ~s(args = ["openai_api_key"])

    refute contents =~ ~s([sandbox.env.TELEGRAM_BOT_TOKEN])
  end

  # Design §7.4 drop one. A secret answer is persisted as the `@keyring`
  # sentinel, which means nothing unless the value reached the OS keyring; with
  # no writer the value used to be dropped with a log line while the save
  # reported SUCCESS, so the operator saw a stored key and the runtime had none.
  test "save_answers refuses rather than reporting success it cannot deliver" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-no-secret-writer")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.delete_env(:fermix_core, :sandbox)
    Application.put_env(:fermix_core, :secret_writer, FermixTestSupport.UnavailableSecretWriter)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:error, {:secret_store_failed, :openai_api_key, sentence}} =
             Wizard.report().wizard
             |> Wizard.save_answers(openai_api_key: "sk-no-helper")

    # The refusal carries the store's own verdict, names the secret, and names
    # the other declared store, since the keyring is what refused.
    assert sentence =~ "OPENAI_API_KEY could not be saved: this machine has no keyring client"
    assert sentence =~ "run: fermix setup --secret-store file"
    refute sentence =~ ".."

    # Nothing at all is written: a save either stores every secret in it or
    # stores none of them, so a half-applied document cannot be left behind.
    refute File.exists?(Path.join(tmp_home, "config.toml"))
  end

  # The refusal is about a secret it was asked to store, not about the host: a
  # save with no secret in it goes through on the same writer-less machine.
  test "save_answers with no secret answer is unaffected by a missing writer" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-no-writer-no-secret")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :secret_writer, FermixTestSupport.UnavailableSecretWriter)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    assert {:ok, _report} =
             Wizard.report().wizard
             |> Wizard.save_answers(user_name: "Sujeeth")

    assert File.read!(Path.join(tmp_home, "config.toml")) =~ "Sujeeth"
  end

  test "save_answers persists realtime voice setup answers" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-realtime-setup-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        openai_api_key: "sk-test-123",
        telegram_bot_token: "bot-token",
        realtime_enabled: "yes",
        realtime_voice: "marin",
        realtime_max_session_minutes: "20",
        realtime_max_cost_cents: "35",
        realtime_persist_transcripts: "true"
      )

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    realtime = Keyword.get(persisted.fermix_core, :realtime, [])

    assert Keyword.get(realtime, :enabled) == true
    assert Keyword.get(realtime, :model) == "gpt-realtime-2"
    assert Keyword.get(realtime, :voice) == "marin"
    refute Keyword.has_key?(realtime, :activation)
    refute Keyword.has_key?(realtime, :turn_detection)
    assert Keyword.get(realtime, :max_session_minutes) == 20
    assert Keyword.get(realtime, :max_estimated_cost_cents_per_session) == 35
    assert Keyword.get(realtime, :persist_transcripts) == true
  end

  # The engine is the first axis of the voice section, and it owns which model,
  # which voices and which Realtime-only settings are legal. A switch that
  # persisted the operator's word and left the old model behind would write a
  # config.toml the very next boot refuses.
  test "save_answers switching the voice engine to Live carries the model and drops the effort" do
    tmp_home = realtime_engine_home!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        realtime_enabled: "yes",
        realtime_voice: "marin",
        realtime_reasoning_effort: "high"
      )

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(realtime_engine: "openai_live")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    realtime = Keyword.get(persisted.fermix_core, :realtime, [])

    assert Keyword.get(realtime, :engine) == "openai_live"
    assert Keyword.get(realtime, :model) == "gpt-live-1"
    assert Keyword.get(realtime, :voice) == "marin"
    refute Keyword.has_key?(realtime, :reasoning_effort)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ ~s(engine = "openai_live")
    assert contents =~ ~s(model = "gpt-live-1")
    refute contents =~ "reasoning_effort"

    # The live application environment is the half that poisons a daemon: a
    # merged apply would leave the dropped key behind and raise on the next read.
    assert %{engine: "openai_live", model: "gpt-live-1", reasoning_effort: nil} =
             RealtimeConfig.current()
  end

  test "save_answers switching the voice engine back to Realtime restores a model and effort" do
    realtime_engine_home!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(realtime_enabled: "yes", realtime_engine: "openai_live")

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(realtime_engine: "openai_realtime")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    realtime = Keyword.get(persisted.fermix_core, :realtime, [])

    assert Keyword.get(realtime, :engine) == "openai_realtime"
    assert Keyword.get(realtime, :model) == RealtimeConfig.default_model("openai_realtime")
    assert Keyword.get(realtime, :reasoning_effort) == "low"
  end

  test "save_answers takes an explicit engine and model together" do
    realtime_engine_home!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        realtime_enabled: "yes",
        realtime_engine: "openai_live",
        realtime_model: "gpt-live-1"
      )

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    realtime = Keyword.get(persisted.fermix_core, :realtime, [])

    assert Keyword.get(realtime, :engine) == "openai_live"
    assert Keyword.get(realtime, :model) == "gpt-live-1"
  end

  # The model selects the engine, so a pair that disagrees is not a preference to
  # resolve: it is two answers that cannot both be honoured, and both are named.
  test "save_answers refuses a model and an engine that disagree, naming both" do
    realtime_engine_home!()

    assert_raise ArgumentError,
                 ~r/gpt-realtime-2 requires engine "openai_realtime", got "openai_live"/,
                 fn ->
                   Wizard.report().wizard
                   |> Wizard.save_answers(
                     realtime_enabled: "yes",
                     realtime_engine: "openai_live",
                     realtime_model: "gpt-realtime-2"
                   )
                 end
  end

  # The one answer the panes now send: the model, on its own. The engine it
  # implies is what reaches config.toml and the live application environment,
  # and the Realtime-only settings move with it.
  test "save_answers derives the engine from the model alone" do
    tmp_home = realtime_engine_home!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        realtime_enabled: "yes",
        realtime_voice: "marin",
        realtime_reasoning_effort: "high"
      )

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(realtime_model: "gpt-live-1")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    realtime = Keyword.get(persisted.fermix_core, :realtime, [])

    assert Keyword.get(realtime, :engine) == "openai_live"
    assert Keyword.get(realtime, :model) == "gpt-live-1"
    refute Keyword.has_key?(realtime, :reasoning_effort)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ ~s(engine = "openai_live")
    refute contents =~ "reasoning_effort"

    assert %{engine: "openai_live", model: "gpt-live-1", reasoning_effort: nil} =
             RealtimeConfig.current()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(realtime_model: "gpt-realtime-2.1")

    assert {:ok, back} = ConfigStore.load_runtime_config()
    returned = Keyword.get(back.fermix_core, :realtime, [])

    assert Keyword.get(returned, :engine) == "openai_realtime"
    assert Keyword.get(returned, :model) == "gpt-realtime-2.1"
    assert Keyword.get(returned, :reasoning_effort) == "low"
  end

  # An unknown slug derives no engine, so the engine is left alone and the model
  # is refused by the one validator that owns the catalog.
  test "save_answers refuses a model no engine ships with the configuration sentence" do
    realtime_engine_home!()

    assert_raise ArgumentError, ~r/realtime.model must be one of/, fn ->
      Wizard.report().wizard
      |> Wizard.save_answers(realtime_enabled: "yes", realtime_model: "gpt-realtime-9")
    end
  end

  test "save_answers refuses an engine no release ships" do
    realtime_engine_home!()

    assert_raise ArgumentError, ~r/realtime.engine must be one of/, fn ->
      Wizard.report().wizard
      |> Wizard.save_answers(realtime_engine: "gpt_live")
    end
  end

  # Live ships every Realtime voice plus twelve of its own, so the return journey
  # is the one that can strand a voice. Snapping it at the same seam is what
  # keeps an engine switch from answering with a validation error about a value
  # the operator never chose on this pane.
  test "save_answers switching to Realtime snaps a Live-only voice onto one both engines ship" do
    realtime_engine_home!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        realtime_enabled: "yes",
        realtime_engine: "openai_live",
        realtime_voice: "beacon"
      )

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(realtime_engine: "openai_realtime")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    realtime = Keyword.get(persisted.fermix_core, :realtime, [])

    assert Keyword.get(realtime, :engine) == "openai_realtime"
    assert Keyword.get(realtime, :voice) == "marin"
    assert Keyword.get(realtime, :voice) in RealtimeConfig.valid_voices("openai_realtime")
    assert Keyword.get(realtime, :voice) in RealtimeConfig.valid_voices("openai_live")
  end

  test "save_answers leaves a voice both engines ship untouched across a switch" do
    realtime_engine_home!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        realtime_enabled: "yes",
        realtime_engine: "openai_realtime",
        realtime_voice: "cedar"
      )

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(realtime_engine: "openai_live")

    assert {:ok, forward} = ConfigStore.load_runtime_config()
    assert forward.fermix_core |> Keyword.get(:realtime, []) |> Keyword.get(:voice) == "cedar"

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(realtime_engine: "openai_realtime")

    assert {:ok, back} = ConfigStore.load_runtime_config()
    assert back.fermix_core |> Keyword.get(:realtime, []) |> Keyword.get(:voice) == "cedar"
  end

  # The snap only fills what the operator did not say. A voice named in the same
  # save is merged on top of it, and is still held to the target engine catalog.
  test "save_answers takes an explicit voice while switching the engine" do
    realtime_engine_home!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        realtime_enabled: "yes",
        realtime_engine: "openai_live",
        realtime_voice: "beacon"
      )

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(realtime_engine: "openai_realtime", realtime_voice: "sage")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    assert persisted.fermix_core |> Keyword.get(:realtime, []) |> Keyword.get(:voice) == "sage"

    assert_raise ArgumentError, ~r/realtime.voice must be one of/, fn ->
      Wizard.report().wizard
      |> Wizard.save_answers(realtime_engine: "openai_realtime", realtime_voice: "beacon")
    end
  end

  # M70 §06: Grok is on SpaceXAI, so the journey onto it moves the provider with
  # the engine, drops what only the Realtime engine takes, lands on Grok's own
  # model and default voice, and turns off the screen sharing Grok cannot do.
  # Budget and transcript choices are the owner's and survive every move.
  test "save_answers moving to Grok carries the provider, model, voice and screen sharing" do
    tmp_home = realtime_engine_home!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        realtime_enabled: "yes",
        realtime_voice: "cedar",
        realtime_reasoning_effort: "high",
        realtime_max_session_minutes: "20",
        realtime_max_cost_cents: "250",
        realtime_persist_transcripts: "true"
      )

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(realtime_model: "grok-voice-3.0")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    realtime = Keyword.get(persisted.fermix_core, :realtime, [])

    assert Keyword.get(realtime, :provider) == "xai"
    assert Keyword.get(realtime, :engine) == "xai_realtime"
    assert Keyword.get(realtime, :model) == "grok-voice-3.0"
    assert Keyword.get(realtime, :voice) == "eve"
    # M117: Grok takes the Mac's screen as GPT Live does; the move keeps it on.
    assert Keyword.get(realtime, :screen_share) == true
    refute Keyword.has_key?(realtime, :reasoning_effort)
    assert Keyword.get(realtime, :max_session_minutes) == 20
    assert Keyword.get(realtime, :max_estimated_cost_cents_per_session) == 250
    assert Keyword.get(realtime, :persist_transcripts) == true

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ ~s(provider = "xai")
    assert contents =~ "screen_share = true"
    refute contents =~ "reasoning_effort"

    assert RealtimeConfig.normalize(realtime) == RealtimeConfig.current()
    assert %{provider: "xai", engine: "xai_realtime", voice: "eve"} = RealtimeConfig.current()
  end

  test "save_answers takes an explicit Grok voice while moving onto Grok" do
    realtime_engine_home!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(realtime_enabled: "yes", realtime_engine: "openai_live")

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(realtime_model: "grok-voice-3.0", realtime_voice: "rex")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    assert persisted.fermix_core |> Keyword.get(:realtime, []) |> Keyword.get(:voice) == "rex"
  end

  test "save_answers moving from Grok to Live puts OpenAI back and keeps the owner's switches" do
    realtime_engine_home!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        realtime_enabled: "yes",
        realtime_model: "grok-voice-3.0",
        realtime_conversation: "private",
        realtime_screen_share: "false"
      )

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(realtime_model: "gpt-live-1")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    realtime = Keyword.get(persisted.fermix_core, :realtime, [])

    assert Keyword.get(realtime, :provider) == "openai"
    assert Keyword.get(realtime, :engine) == "openai_live"
    assert Keyword.get(realtime, :voice) == "marin"
    assert Keyword.get(realtime, :conversation) == "private"
    # Screen sharing is the owner's on every engine: no move changes it.
    assert Keyword.get(realtime, :screen_share) == false
  end

  test "save_answers moving from Grok to Realtime drops the conversation and restores effort" do
    realtime_engine_home!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        realtime_enabled: "yes",
        realtime_model: "grok-voice-3.0",
        realtime_conversation: "chat"
      )

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(realtime_engine: "openai_realtime")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    realtime = Keyword.get(persisted.fermix_core, :realtime, [])

    assert Keyword.get(realtime, :provider) == "openai"
    assert Keyword.get(realtime, :engine) == "openai_realtime"
    assert Keyword.get(realtime, :model) == RealtimeConfig.default_model("openai_realtime")
    assert Keyword.get(realtime, :voice) == "marin"
    assert Keyword.get(realtime, :reasoning_effort) == "low"
    refute Keyword.has_key?(realtime, :conversation)
  end

  test "save_answers refuses Grok's model with an OpenAI engine, naming both" do
    realtime_engine_home!()

    assert_raise ArgumentError,
                 ~r/grok-voice-3.0 requires engine "xai_realtime", got "openai_live"/,
                 fn ->
                   Wizard.report().wizard
                   |> Wizard.save_answers(
                     realtime_engine: "openai_live",
                     realtime_model: "grok-voice-3.0"
                   )
                 end
  end

  defp realtime_engine_home! do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-realtime-engine-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.put_env(:fermix_core, :realtime, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    tmp_home
  end

  test "save_answers persists the computer_use enable flag" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-cu-setup-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(computer_use_enabled: "yes")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    computer_use = Keyword.get(persisted.fermix_core, :computer_use, [])
    assert Keyword.get(computer_use, :enabled) == true

    # Toggling off round-trips to a disabled flag (the enable cascade's master switch).
    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(computer_use_enabled: "no")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()

    assert persisted.fermix_core |> Keyword.get(:computer_use, []) |> Keyword.get(:enabled) ==
             false
  end

  # M119 S6b: the planner model choice is saved on its own, leaves the switch
  # it sits beside alone, and None (empty) removes the key.
  test "save_answers persists the planner model choice, and None removes it" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-cu-planner-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(computer_use_enabled: "yes")

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(computer_use_window_planner: "openrouter_haiku_5_5")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    computer_use = Keyword.get(persisted.fermix_core, :computer_use, [])
    assert Keyword.get(computer_use, :window_planner) == "openrouter_haiku_5_5"
    assert Keyword.get(computer_use, :enabled) == true

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(computer_use_window_planner: "")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    computer_use = Keyword.get(persisted.fermix_core, :computer_use, [])
    refute Keyword.has_key?(computer_use, :window_planner)
    assert Keyword.get(computer_use, :enabled) == true
  end

  test "save_answers persists the computer_history enable flag + app allowlist (§22.3)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-ch-setup-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)
    Application.put_env(:fermix_core, :providers, [])
    Application.delete_env(:fermix_channels, :telegram)
    start_memory_repo!()

    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        computer_history_enabled: "yes",
        computer_history_apps: "com.apple.Safari, com.apple.mail"
      )

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    ch = Keyword.get(persisted.fermix_core, :computer_history, [])
    assert Keyword.get(ch, :enabled) == true
    # The comma-separated string round-trips to a normalized bundle-id list.
    assert Keyword.get(ch, :apps) == ["com.apple.Safari", "com.apple.mail"]

    # Toggling enable alone leaves the allowlist untouched (absent answer).
    {:ok, _report} =
      Wizard.report().wizard
      |> Wizard.save_answers(computer_history_enabled: "no")

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    ch = Keyword.get(persisted.fermix_core, :computer_history, [])
    assert Keyword.get(ch, :enabled) == false
    assert Keyword.get(ch, :apps) == ["com.apple.Safari", "com.apple.mail"]
  end

  test "fresh setup asks for realtime opt-in before realtime details" do
    tmp_home =
      Path.join(
        System.tmp_dir!(),
        "fermix-realtime-prompts-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    report = Wizard.report()
    prompts = Wizard.prompts(report.wizard)

    assert Enum.any?(prompts, &(&1.key == :realtime_enabled and &1.required?))
    refute Enum.any?(prompts, &(&1.key == :realtime_voice))

    opt_in_prompts = Wizard.prompts(report.wizard, realtime_enabled: true)

    assert Enum.any?(opt_in_prompts, &(&1.key == :realtime_voice))
    assert Enum.any?(opt_in_prompts, &(&1.key == :realtime_max_session_minutes))
    assert Enum.any?(opt_in_prompts, &(&1.key == :realtime_max_cost_cents))
    refute Enum.any?(opt_in_prompts, &(&1.key == :realtime_persist_transcripts))
  end

  test "reconfigure realtime prompts short-circuit unless voice is enabled" do
    tmp_home =
      Path.join(
        System.tmp_dir!(),
        "fermix-realtime-reconfigure-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    :ok =
      ConfigStore.save_snapshot(%{
        fermix_core: [
          providers: [
            openai: [api_key: "sk-test-123", default_model: "gpt-5.5", reasoning_effort: :high]
          ],
          agent: [name: "fermix", provider: :openai],
          personalization: [user_name: "Op", timezone: "UTC", communication_style: "concise"],
          realtime: [enabled: false]
        ],
        fermix_channels: [telegram: [enabled: true, mode: :webhook, bot_token: "bot-token"]]
      })

    {:ok, snapshot} = ConfigStore.load_runtime_config()
    :ok = ConfigStore.apply_snapshot(snapshot)

    state = Wizard.report().wizard

    disabled_keys =
      state
      |> Wizard.reconfigure_prompts(realtime_enabled: false)
      |> Enum.map(& &1.key)

    assert :realtime_enabled in disabled_keys
    refute :realtime_voice in disabled_keys
    refute :realtime_max_session_minutes in disabled_keys
    refute :realtime_max_cost_cents in disabled_keys

    enabled_keys =
      state
      |> Wizard.reconfigure_prompts(realtime_enabled: true)
      |> Enum.map(& &1.key)

    assert :realtime_voice in enabled_keys
    assert :realtime_max_session_minutes in enabled_keys
    assert :realtime_max_cost_cents in enabled_keys
    refute :realtime_persist_transcripts in enabled_keys
  end

  test "reconfigure surfaces owner_user_id only for channels enabled in persisted config" do
    tmp_home =
      Path.join(
        System.tmp_dir!(),
        "fermix-channel-reconfigure-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    :ok =
      ConfigStore.save_snapshot(%{
        fermix_core: [
          providers: [
            openai: [api_key: "sk-test-123", default_model: "gpt-5.5", reasoning_effort: :high]
          ],
          agent: [name: "fermix", provider: :openai],
          personalization: [user_name: "Op", timezone: "UTC", communication_style: "concise"]
        ],
        fermix_channels: [
          telegram: [enabled: true, mode: :webhook, bot_token: "bot-token"],
          discord: [enabled: false]
        ]
      })

    {:ok, snapshot} = ConfigStore.load_runtime_config()
    :ok = ConfigStore.apply_snapshot(snapshot)

    keys =
      Wizard.report().wizard
      |> Wizard.reconfigure_prompts([])
      |> Enum.map(& &1.key)

    assert :telegram_owner_user_id in keys
    refute :discord_owner_user_id in keys
    refute :slack_owner_user_id in keys
    refute :whatsapp_owner_user_id in keys
    refute :signal_owner_user_id in keys
    # OpenAI is wired for effort, so reconfigure offers reasoning_effort.
    assert :reasoning_effort in keys
  end

  test "reconfigure offers reasoning_effort for Anthropic (now wired)" do
    tmp_home =
      Path.join(
        System.tmp_dir!(),
        "fermix-effort-reconfigure-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    :ok =
      ConfigStore.save_snapshot(%{
        fermix_core: [
          providers: [anthropic: [api_key: "sk-ant", default_model: "claude-opus-4-8"]],
          agent: [name: "fermix", provider: :anthropic],
          personalization: [user_name: "Op", timezone: "UTC", communication_style: "concise"]
        ],
        fermix_channels: []
      })

    {:ok, snapshot} = ConfigStore.load_runtime_config()
    :ok = ConfigStore.apply_snapshot(snapshot)

    keys =
      Wizard.report().wizard
      |> Wizard.reconfigure_prompts([])
      |> Enum.map(& &1.key)

    assert :reasoning_effort in keys
  end

  test "prompts include provider/default_model/reasoning_effort when agent.provider is unset" do
    Application.put_env(:fermix_core, :providers,
      openai: [auth_mode: :api_key, api_key: "sk-test-123"]
    )

    Application.delete_env(:fermix_core, :agent)
    Application.put_env(:fermix_channels, :telegram, bot_token: "bot-token")

    Application.put_env(:fermix_core, :personalization,
      user_name: "Op",
      timezone: "UTC",
      communication_style: "concise"
    )

    report = Wizard.report()
    assert report.wizard.step == :model

    prompts = Wizard.prompts(report.wizard)
    assert Enum.any?(prompts, &(&1.key == :provider and &1.required?))
    assert Enum.any?(prompts, &(&1.key == :default_model and &1.required?))
    assert Enum.any?(prompts, &(&1.key == :reasoning_effort and &1.required?))
    # Fast mode is retired with the private Codex backend that served it.
    refute Enum.any?(prompts, &(&1.key == :fast))
  end

  test "provider prompt defaults to configured provider when TOML has not persisted it yet" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-wizard-provider-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    :ok =
      ConfigStore.save_snapshot(%{
        fermix_core: [
          providers: [openai_codex: [default_model: "gpt-5.5", reasoning_effort: :high]],
          agent: [name: "fermix"],
          personalization: [user_name: "Op", timezone: "UTC", communication_style: "concise"]
        ],
        fermix_channels: [telegram: [enabled: true, mode: :webhook, bot_token: "bot-token"]]
      })

    Application.put_env(:fermix_core, :agent, name: "fermix", provider: :openai_codex)

    prompt = Wizard.report().wizard |> Wizard.prompts() |> Enum.find(&(&1.key == :provider))

    assert prompt.default == :openai_codex
    assert prompt.label =~ "blank = openai_codex"
  end

  test "provider prompt can default to configured xai provider before TOML persists it" do
    tmp_home =
      Path.join(
        System.tmp_dir!(),
        "fermix-wizard-provider-xai-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    :ok =
      ConfigStore.save_snapshot(%{
        fermix_core: [
          providers: [xai: [default_model: "grok-4.3", reasoning_effort: :high]],
          agent: [name: "fermix"],
          personalization: [user_name: "Op", timezone: "UTC", communication_style: "concise"]
        ],
        fermix_channels: [telegram: [enabled: true, mode: :webhook, bot_token: "bot-token"]]
      })

    Application.put_env(:fermix_core, :agent, name: "fermix", provider: :xai)

    prompt = Wizard.report().wizard |> Wizard.prompts() |> Enum.find(&(&1.key == :provider))

    assert prompt.default == :xai
    assert prompt.label =~ "blank = xai"
  end

  test "prompts omit provider/model/effort once provider settings are persisted to TOML" do
    tmp_home = Path.join(System.tmp_dir!(), "fermix-wizard-#{System.unique_integer([:positive])}")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    :ok =
      ConfigStore.save_snapshot(%{
        fermix_core: [
          providers: [
            openai: [
              auth_mode: :api_key,
              api_key: "sk-test-123",
              default_model: "gpt-5.5",
              reasoning_effort: :high
            ]
          ],
          agent: [name: "fermix", provider: :openai],
          personalization: [user_name: "Op", timezone: "UTC", communication_style: "concise"]
        ],
        fermix_channels: [telegram: [enabled: true, mode: :webhook, bot_token: "bot-token"]]
      })

    {:ok, snapshot} = ConfigStore.load_runtime_config()
    :ok = ConfigStore.apply_snapshot(snapshot)

    report = Wizard.report()
    prompts = Wizard.prompts(report.wizard)
    refute Enum.any?(prompts, &(&1.key == :provider))
    refute Enum.any?(prompts, &(&1.key == :default_model))
    refute Enum.any?(prompts, &(&1.key == :reasoning_effort))
  end

  test "prompts for missing model and effort when only agent.provider is persisted" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-wizard-model-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    :ok =
      ConfigStore.save_snapshot(%{
        fermix_core: [
          providers: [openai: [api_key: "sk-test-123"]],
          agent: [name: "fermix", provider: :openai],
          personalization: [user_name: "Op", timezone: "UTC", communication_style: "concise"]
        ],
        fermix_channels: [telegram: [enabled: true, mode: :webhook, bot_token: "bot-token"]]
      })

    {:ok, snapshot} = ConfigStore.load_runtime_config()
    :ok = ConfigStore.apply_snapshot(snapshot)

    prompts = Wizard.report().wizard |> Wizard.prompts()

    refute Enum.any?(prompts, &(&1.key == :provider))
    assert Enum.any?(prompts, &(&1.key == :default_model and &1.required?))
    assert Enum.any?(prompts, &(&1.key == :reasoning_effort and &1.required?))

    # CLI offers the canonical OpenAI/Codex levels, no `minimal`.
    effort_prompt = Enum.find(prompts, &(&1.key == :reasoning_effort))
    assert effort_prompt.label =~ "none/low/medium/high/xhigh"
    refute effort_prompt.label =~ "minimal"
  end

  test "prompts for missing OpenAI API key when env-only auth makes readiness pass" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-wizard-auth-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    :ok =
      ConfigStore.save_snapshot(%{
        fermix_core: [
          providers: [openai: [default_model: "gpt-5.5", reasoning_effort: :high]],
          agent: [name: "fermix", provider: :openai],
          personalization: [user_name: "Op", timezone: "UTC", communication_style: "concise"]
        ],
        fermix_channels: [telegram: [enabled: true, mode: :webhook, bot_token: "bot-token"]]
      })

    Application.put_env(:fermix_core, :providers,
      openai: [api_key: "sk-env-only", default_model: "gpt-5.5", reasoning_effort: :high]
    )

    Application.put_env(:fermix_core, :agent, name: "fermix", provider: :openai)
    Application.put_env(:fermix_channels, :telegram, bot_token: "bot-token")

    report = Wizard.report()

    assert report.status == :ready
    assert Enum.any?(Wizard.prompts(report.wizard), &(&1.key == :openai_api_key and &1.required?))
  end

  test "report routes to :personalization step when only personalization is missing" do
    Application.put_env(:fermix_core, :providers,
      openai: [auth_mode: :api_key, api_key: "sk-test-123"]
    )

    Application.put_env(:fermix_core, :agent, name: "fermix", provider: :openai)
    Application.put_env(:fermix_channels, :telegram, bot_token: "bot-token")
    Application.put_env(:fermix_core, :personalization, [])

    report = Wizard.report()

    assert report.status == :ready
    assert report.wizard.step == :personalization

    prompts = Wizard.prompts(report.wizard)
    assert Enum.any?(prompts, &(&1.key == :user_name and &1.required?))
    assert Enum.any?(prompts, &(&1.key == :timezone and &1.required?))
    assert Enum.any?(prompts, &(&1.key == :communication_style and &1.required?))
  end

  test "save_answers seeds prompt files when readiness becomes :ready" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-wizard-seed-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    Application.put_env(:fermix_core, :providers,
      openai: [auth_mode: :api_key, api_key: "sk-test-123"]
    )

    Application.put_env(:fermix_channels, :telegram, bot_token: "bot-token")
    Application.put_env(:fermix_core, :personalization, [])
    start_memory_repo!()

    {:ok, report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        user_name: "Sujeeth",
        timezone: "Asia/Singapore",
        communication_style: "blunt"
      )

    assert report.status == :ready

    assert Enum.map(report.seeding_results, & &1.name) == [
             :identity,
             :fermix,
             :soul,
             :realtime,
             :live,
             :grok,
             :user,
             :memory
           ]

    assert Enum.all?(report.seeding_results, &(&1.outcome == :seeded))

    bootstrap_dir = Application.get_env(:fermix_core, :prompt_bootstrap)[:bootstrap_dir]
    assert File.exists?(Path.join([bootstrap_dir, "main", "IDENTITY.md"]))
    assert File.exists?(Path.join([bootstrap_dir, "main", "FERMIX.md"]))
    assert File.exists?(Path.join([bootstrap_dir, "main", "SOUL.md"]))
    assert File.exists?(Path.join([bootstrap_dir, "main", "LIVE.md"]))
    assert File.exists?(Path.join([bootstrap_dir, "main", "GROK.md"]))
  end

  # The prompt files depend on the personalization alone, and the first boot
  # seeds them before any provider exists: a save never waits for the provider.
  test "save_answers seeds the prompt files while a provider is still missing" do
    Application.put_env(:fermix_core, :providers, [])
    Application.put_env(:fermix_core, :personalization, [])
    start_memory_repo!()

    {:ok, report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        user_name: "Sujeeth",
        timezone: "Asia/Singapore",
        communication_style: "blunt"
      )

    assert report.status == :setup_required
    assert [_ | _] = report.seeding_results
    assert Enum.all?(report.seeding_results, &(&1.outcome in [:seeded, :seeded_uncommitted]))
  end

  test "seed_now restores files deleted from disk when readiness is :ready" do
    Application.put_env(:fermix_core, :providers,
      openai: [auth_mode: :api_key, api_key: "sk-test-123"]
    )

    Application.put_env(:fermix_channels, :telegram, bot_token: "bot-token")
    start_memory_repo!()

    assert {:ok, first_results} = Wizard.seed_now()
    assert Enum.all?(first_results, &(&1.outcome == :seeded))

    bootstrap_dir = Application.get_env(:fermix_core, :prompt_bootstrap)[:bootstrap_dir]
    soul_path = Path.join([bootstrap_dir, "main", "SOUL.md"])
    FermixTestSupport.SafeRm.rm!(soul_path)

    assert {:ok, second_results} = Wizard.seed_now()

    by_name = Map.new(second_results, &{&1.name, &1.outcome})
    assert by_name[:soul] == :seeded
    assert by_name[:identity] == :skipped_exists
    assert by_name[:fermix] == :skipped_exists
    assert by_name[:user] == :skipped_exists
    assert by_name[:memory] == :skipped_exists
    assert File.exists?(soul_path)
  end

  test "seed_now seeds whatever readiness says" do
    Application.put_env(:fermix_core, :providers, [])
    start_memory_repo!()

    assert {:ok, [_ | _] = results} = Wizard.seed_now()
    assert Enum.all?(results, &(&1.outcome in [:seeded, :seeded_uncommitted]))
  end

  test "save_answers persists whatsapp and discord setup answers" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)

    Application.put_env(:fermix_core, :providers,
      openai: [auth_mode: :api_key, api_key: "sk-test-123"]
    )

    Application.put_env(:fermix_channels, :telegram, enabled: false)
    Application.put_env(:fermix_channels, :whatsapp, enabled: true)
    Application.put_env(:fermix_channels, :discord, enabled: true)
    start_memory_repo!()

    {:ok, report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        whatsapp_access_token: "wa-token",
        whatsapp_phone_number_id: "123456789",
        whatsapp_verify_token: "verify-token",
        whatsapp_app_secret: "app-secret",
        discord_bot_token: "discord-token",
        discord_bot_user_id: "999"
      )

    assert report.status == :ready
    assert {:ok, persisted} = ConfigStore.load_runtime_config()

    whatsapp = Keyword.get(persisted.fermix_channels, :whatsapp, [])
    discord = Keyword.get(persisted.fermix_channels, :discord, [])

    assert Keyword.get(whatsapp, :enabled) == true
    assert Keyword.get(whatsapp, :mode) == :webhook
    assert Keyword.get(whatsapp, :access_token) == "wa-token"
    assert Keyword.get(whatsapp, :phone_number_id) == "123456789"
    assert Keyword.get(whatsapp, :verify_token) == "verify-token"
    assert Keyword.get(whatsapp, :app_secret) == "app-secret"

    assert Keyword.get(discord, :enabled) == true
    assert Keyword.get(discord, :mode) == :gateway
    assert Keyword.get(discord, :bot_token) == "discord-token"
    assert Keyword.get(discord, :bot_user_id) == "999"
  end

  test "prompts surface telegram bot_token when env satisfies readiness but TOML has not persisted it" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-wizard-prompt-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    Application.put_env(:fermix_core, :providers,
      openai: [auth_mode: :api_key, api_key: "sk-test-123"]
    )

    # TOML on disk: telegram enabled but no bot_token persisted (matches the
    # state after a setup run where the env supplied the value).
    :ok =
      ConfigStore.save_snapshot(%{
        fermix_core: [
          providers: [openai: [auth_mode: :api_key, api_key: "sk-test-123"]],
          personalization: [
            user_name: "Test User",
            timezone: "UTC",
            communication_style: "neutral and direct"
          ],
          agent: [name: "fermix"]
        ],
        fermix_channels: [
          telegram: [enabled: true, mode: :webhook, allowed_user_ids: []]
        ]
      })

    # Application env carries the env-derived bot_token (what runtime.exs
    # would have layered on top during boot).
    Application.put_env(:fermix_channels, :telegram,
      enabled: true,
      mode: :webhook,
      bot_token: "env-only-token",
      allowed_user_ids: []
    )

    report = Wizard.report()

    # Readiness sees the merged env value and reports :ready, but the prompt
    # gate must still surface the bot_token because TOML lacks it.
    assert report.status == :ready

    prompts = Wizard.prompts(report.wizard)
    assert Enum.any?(prompts, &(&1.key == :telegram_bot_token and &1.required?))
  end

  test "prompts surface telegram_owner_user_id when telegram is enabled but owner is unpersisted" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-wizard-owner-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    Application.put_env(:fermix_core, :providers,
      openai: [auth_mode: :api_key, api_key: "sk-test-123"]
    )

    :ok =
      ConfigStore.save_snapshot(%{
        fermix_core: [
          providers: [openai: [auth_mode: :api_key, api_key: "sk-test-123"]],
          personalization: [
            user_name: "Test User",
            timezone: "UTC",
            communication_style: "neutral and direct"
          ],
          agent: [name: "fermix"]
        ],
        fermix_channels: [
          telegram: [enabled: true, mode: :webhook, bot_token: "bot-token"]
        ]
      })

    Application.put_env(:fermix_channels, :telegram,
      enabled: true,
      mode: :webhook,
      bot_token: "bot-token"
    )

    report = Wizard.report()
    prompts = Wizard.prompts(report.wizard)

    assert Enum.any?(prompts, &(&1.key == :telegram_owner_user_id and &1.required?))
  end

  test "save_answers does not persist an env-only OpenAI API key for unrelated setup answers" do
    tmp_home =
      Path.join(
        System.tmp_dir!(),
        "fermix-wizard-env-secret-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    :ok =
      ConfigStore.save_snapshot(%{
        fermix_core: [
          providers: [
            openai: [default_model: "gpt-5.4-mini"],
            openai_codex: [default_model: "gpt-5.5", reasoning_effort: :high]
          ],
          personalization: [user_name: nil, timezone: nil, communication_style: nil],
          agent: [name: "fermix", provider: :openai_codex]
        ],
        fermix_channels: [telegram: [enabled: false]],
        fermix_web: []
      })

    # Simulate runtime.exs layering OPENAI_API_KEY into Application env.
    Application.put_env(:fermix_core, :providers,
      openai: [default_model: "gpt-5.4-mini", api_key: "sk-env-only"],
      openai_codex: [default_model: "gpt-5.5", reasoning_effort: :high]
    )

    Application.put_env(:fermix_core, :agent, name: "fermix", provider: :openai_codex)
    Application.put_env(:fermix_channels, :telegram, enabled: false)

    report = Wizard.report()

    assert {:ok, _updated_report} =
             Wizard.save_answers(report.wizard,
               user_name: "Sujeeth",
               timezone: "America/New_York",
               communication_style: "direct"
             )

    assert {:ok, persisted} = ConfigStore.load_runtime_config()
    providers = Keyword.get(persisted.fermix_core, :providers, [])
    openai = Keyword.get(providers, :openai, [])
    codex = Keyword.get(providers, :openai_codex, [])

    refute Keyword.has_key?(openai, :api_key)
    refute Keyword.has_key?(openai, :auth_mode)
    assert Keyword.get(codex, :default_model) == "gpt-5.5"
  end

  test "save_answers persists slack and signal setup answers" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

    System.put_env("FERMIX_HOME", tmp_home)

    Application.put_env(:fermix_core, :providers,
      openai: [auth_mode: :api_key, api_key: "sk-test-123"]
    )

    Application.put_env(:fermix_channels, :telegram, enabled: false)
    Application.put_env(:fermix_channels, :slack, enabled: true)
    Application.put_env(:fermix_channels, :signal, enabled: true)
    start_memory_repo!()

    {:ok, report} =
      Wizard.report().wizard
      |> Wizard.save_answers(
        slack_bot_token: "xoxb-test-token",
        slack_signing_secret: "slack-signing-secret",
        signal_account: "+15550001111"
      )

    assert report.status == :ready
    assert {:ok, persisted} = ConfigStore.load_runtime_config()

    slack = Keyword.get(persisted.fermix_channels, :slack, [])
    signal = Keyword.get(persisted.fermix_channels, :signal, [])

    assert Keyword.get(slack, :enabled) == true
    assert Keyword.get(slack, :mode) == :webhook
    assert Keyword.get(slack, :bot_token) == "xoxb-test-token"
    assert Keyword.get(slack, :signing_secret) == "slack-signing-secret"

    assert Keyword.get(signal, :enabled) == true
    assert Keyword.get(signal, :mode) == :subprocess
    assert Keyword.get(signal, :account) == "+15550001111"
  end

  describe "save_answers — provider/model/reasoning_effort selection" do
    test "writes provider, default_model and reasoning_effort to TOML round-trip" do
      tmp_home =
        Path.join(System.tmp_dir!(), "fermix-wizard-m410-#{System.unique_integer([:positive])}")

      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
      System.put_env("FERMIX_HOME", tmp_home)

      Application.put_env(:fermix_core, :providers,
        openai: [auth_mode: :api_key, api_key: "sk-test"]
      )

      Application.put_env(:fermix_channels, :telegram, bot_token: "bot-token")
      start_memory_repo!()

      {:ok, _report} =
        Wizard.report().wizard
        |> Wizard.save_answers(
          provider: "openai_codex",
          default_model: "gpt-5.4",
          reasoning_effort: "medium"
        )

      {:ok, persisted} = ConfigStore.load_runtime_config()

      agent = Keyword.get(persisted.fermix_core, :agent, [])
      providers = Keyword.get(persisted.fermix_core, :providers, [])
      codex = Keyword.get(providers, :openai_codex, [])

      refute Keyword.has_key?(agent, :provider)
      assert Keyword.get(codex, :primary) == true
      assert Keyword.get(codex, :default_model) == "gpt-5.4"
      assert Keyword.get(codex, :reasoning_effort) == :medium
      refute Keyword.has_key?(codex, :fast)
    end

    test "default_model writes to the active provider block (per primary flag)" do
      tmp_home =
        Path.join(System.tmp_dir!(), "fermix-wizard-active-#{System.unique_integer([:positive])}")

      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
      System.put_env("FERMIX_HOME", tmp_home)

      Application.put_env(:fermix_core, :providers, anthropic: [api_key: "sk-ant-test"])
      Application.put_env(:fermix_core, :agent, name: "fermix", provider: :anthropic)
      Application.put_env(:fermix_channels, :telegram, bot_token: "bot-token")
      start_memory_repo!()

      {:ok, _report} =
        Wizard.report().wizard
        |> Wizard.save_answers(default_model: "claude-opus-4-8")

      {:ok, persisted} = ConfigStore.load_runtime_config()
      providers = Keyword.get(persisted.fermix_core, :providers, [])
      anthropic = Keyword.get(providers, :anthropic, [])

      assert Keyword.get(anthropic, :default_model) == "claude-opus-4-8"
    end

    test "writes anthropic api key to the anthropic provider block" do
      tmp_home =
        Path.join(
          System.tmp_dir!(),
          "fermix-wizard-anthropic-key-#{System.unique_integer([:positive])}"
        )

      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
      System.put_env("FERMIX_HOME", tmp_home)

      Application.put_env(:fermix_core, :providers, [])
      Application.put_env(:fermix_core, :agent, name: "fermix", provider: :anthropic)
      Application.put_env(:fermix_channels, :telegram, bot_token: "bot-token")
      start_memory_repo!()

      assert {:ok, _report} =
               Wizard.report().wizard
               |> Wizard.save_answers(
                 provider: "anthropic",
                 default_model: "claude-sonnet-4-6",
                 anthropic_api_key: "sk-ant-from-wizard"
               )

      providers = Application.get_env(:fermix_core, :providers, [])
      anthropic = Keyword.get(providers, :anthropic, [])

      assert Keyword.get(anthropic, :api_key) == "sk-ant-from-wizard"

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "[fermix_core.providers.anthropic]"
      assert contents =~ ~s(api_key = "@keyring")
    end

    test "accepts provider as atom" do
      tmp_home =
        Path.join(System.tmp_dir!(), "fermix-wizard-atom-#{System.unique_integer([:positive])}")

      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
      System.put_env("FERMIX_HOME", tmp_home)

      Application.put_env(:fermix_core, :providers,
        openai: [auth_mode: :api_key, api_key: "sk-test"]
      )

      Application.put_env(:fermix_channels, :telegram, bot_token: "bot-token")
      start_memory_repo!()

      {:ok, _report} =
        Wizard.report().wizard
        |> Wizard.save_answers(provider: :anthropic)

      {:ok, persisted} = ConfigStore.load_runtime_config()
      providers = Keyword.get(persisted.fermix_core, :providers, [])

      refute Keyword.has_key?(Keyword.get(persisted.fermix_core, :agent, []), :provider)
      assert Keyword.get(providers[:anthropic], :primary) == true
    end

    test "raises ArgumentError on unknown provider string" do
      Application.put_env(:fermix_core, :providers,
        openai: [auth_mode: :api_key, api_key: "sk-test"]
      )

      Application.put_env(:fermix_channels, :telegram, bot_token: "bot-token")

      assert_raise ArgumentError, ~r/unknown provider/, fn ->
        Wizard.save_answers(Wizard.report().wizard, provider: "gemini")
      end
    end

    test "raises ArgumentError on invalid reasoning_effort" do
      Application.put_env(:fermix_core, :providers,
        openai: [auth_mode: :api_key, api_key: "sk-test"]
      )

      Application.put_env(:fermix_channels, :telegram, bot_token: "bot-token")

      assert_raise ArgumentError, ~r/invalid reasoning_effort/, fn ->
        Wizard.save_answers(Wizard.report().wizard, reasoning_effort: "absurd")
      end
    end

    test "raises ArgumentError on whitespace-only default_model" do
      Application.put_env(:fermix_core, :providers,
        openai: [auth_mode: :api_key, api_key: "sk-test"]
      )

      Application.put_env(:fermix_channels, :telegram, bot_token: "bot-token")

      assert_raise ArgumentError, ~r/default_model cannot be blank/, fn ->
        Wizard.save_answers(Wizard.report().wizard, default_model: "   ")
      end
    end

    test "persists reasoning_effort for :anthropic provider" do
      # Anthropic active but no api_key → readiness stays :setup_required so
      # commit skips prompt-file seeding (no memory repo in this test).
      Application.put_env(:fermix_core, :agent, name: "fermix", provider: :anthropic)

      assert {:ok, _report} =
               Wizard.save_answers(Wizard.report().wizard, reasoning_effort: "high")

      {:ok, snapshot} = ConfigStore.load_runtime_config()

      effort =
        snapshot.fermix_core
        |> Keyword.get(:providers, [])
        |> Keyword.get(:anthropic, [])
        |> Keyword.get(:reasoning_effort)

      assert effort == :high
    end
  end

  describe "set_sandbox_overrides/3" do
    setup do
      sandbox = Application.get_env(:fermix_core, :sandbox)
      tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("setup-sandbox-overrides")

      System.put_env("FERMIX_HOME", tmp_home)
      Application.put_env(:fermix_core, :sandbox, SandboxConfig.default())
      # Establish a GATING readiness failure so commit_snapshot/1 skips
      # prompt-file seeding — these tests do not exercise the memory repo. It
      # has to be a gating one: seeding is keyed on the gating predicate, and an
      # enabled-but-tokenless channel is advisory, so clearing the providers or
      # the Telegram block no longer holds the precondition on its own.
      Application.put_env(:fermix_core, :providers, [])
      Application.put_env(:fermix_core, :personalization, [])
      Application.delete_env(:fermix_channels, :telegram)

      on_exit(fn ->
        case sandbox do
          nil -> Application.delete_env(:fermix_core, :sandbox)
          value -> Application.put_env(:fermix_core, :sandbox, value)
        end

        FermixTestSupport.SafeRm.rm_rf!(tmp_home)
      end)

      %{tmp_home: tmp_home}
    end

    test "persists mode, command profile, and env allowlist", %{tmp_home: tmp_home} do
      {:ok, report} =
        Wizard.set_sandbox_overrides(:open, :extended, ["FOO_API_KEY", "BAR_API_KEY"])

      assert is_map(report)

      persisted = Application.get_env(:fermix_core, :sandbox)
      assert persisted.mode == :open
      assert persisted.commands.profile == :extended
      assert "FOO_API_KEY" in persisted.env.allow
      assert "BAR_API_KEY" in persisted.env.allow

      # The sandbox is this computer's own (M97 §4).
      contents = File.read!(Path.join(tmp_home, "machine.toml"))
      assert contents =~ ~s(mode = "open")
      assert contents =~ ~s(profile = "extended")
      assert contents =~ "FOO_API_KEY"
      assert contents =~ "BAR_API_KEY"
    end

    test "nil arguments leave each existing field untouched" do
      Application.put_env(:fermix_core, :sandbox,
        mode: :standard,
        commands: %{profile: :assistant, presets: [], explicit: %{}},
        env: %{mode: :selected, allow: ["EXISTING_VAR"], deny: [], sources: %{}}
      )

      {:ok, _report} = Wizard.set_sandbox_overrides(nil, nil, nil)

      persisted = Application.get_env(:fermix_core, :sandbox)
      assert persisted.mode == :standard
      assert persisted.commands.profile == :assistant
      assert "EXISTING_VAR" in persisted.env.allow
    end

    test "mutates only the field whose argument is non-nil" do
      Application.put_env(:fermix_core, :sandbox,
        mode: :standard,
        commands: %{profile: :assistant, presets: [], explicit: %{}},
        env: %{mode: :selected, allow: ["EXISTING_VAR"], deny: [], sources: %{}}
      )

      {:ok, _report} = Wizard.set_sandbox_overrides(:strict, nil, nil)

      persisted = Application.get_env(:fermix_core, :sandbox)
      assert persisted.mode == :strict
      assert persisted.commands.profile == :assistant
      assert "EXISTING_VAR" in persisted.env.allow
    end

    test "deduplicates the allow list" do
      {:ok, _report} =
        Wizard.set_sandbox_overrides(nil, nil, ["DUPE", "DUPE", "UNIQUE"])

      persisted = Application.get_env(:fermix_core, :sandbox)
      assert Enum.count(persisted.env.allow, &(&1 == "DUPE")) == 1
      assert "UNIQUE" in persisted.env.allow
    end

    test "rejects invalid mode" do
      assert_raise FunctionClauseError, fn ->
        Wizard.set_sandbox_overrides(:invalid, nil, nil)
      end
    end

    test "rejects invalid command profile" do
      assert_raise FunctionClauseError, fn ->
        Wizard.set_sandbox_overrides(nil, :invalid, nil)
      end
    end

    test "does not persist env-only secrets that are not already in TOML", %{tmp_home: tmp_home} do
      # Simulate runtime.exs overlaying an OPENAI_API_KEY into Application env
      # without it being persisted to the TOML on disk. A sandbox-only save
      # must not leak that secret to disk as plaintext.
      Application.put_env(:fermix_core, :providers,
        openai: [auth_mode: :api_key, api_key: "sk-from-env-only"]
      )

      {:ok, _report} = Wizard.set_sandbox_overrides(:open, nil, nil)

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      refute contents =~ "sk-from-env-only"
      machine = File.read!(Path.join(tmp_home, "machine.toml"))
      refute machine =~ "sk-from-env-only"
      assert machine =~ ~s(mode = "open")
    end

    test "moves already persisted API key to keyring on save", %{tmp_home: tmp_home} do
      File.write!(Path.join(tmp_home, "config.toml"), """
      [fermix_core.providers.openai]
      api_key = "sk-already-on-disk"
      """)

      # Re-bootstrap so the in-memory state matches what's now on disk.
      :ok = ConfigStore.bootstrap_runtime_config()

      {:ok, _report} = Wizard.set_sandbox_overrides(:strict, nil, nil)

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ ~s(api_key = "@keyring")
      refute contents =~ "sk-already-on-disk"
      assert File.read!(Path.join(tmp_home, "machine.toml")) =~ ~s(mode = "strict")

      assert {:ok, "sk-already-on-disk"} =
               FermixTestSupport.SecretWriterStub.get(:openai_api_key)
    end
  end

  describe "the secret store answer (M38 §7, owner decision 8)" do
    setup do
      start_memory_repo!()
      on_exit(fn -> Application.delete_env(:fermix_core, :secret_store) end)
      %{home: System.fetch_env!("FERMIX_HOME")}
    end

    defp config_contents(home), do: File.read!(Path.join(home, "config.toml"))

    test "choosing the file store is recorded on its own, with no secret in the save", %{
      home: home
    } do
      assert {:ok, _report} = Wizard.report().wizard |> Wizard.save_answers(secret_store: "file")

      assert config_contents(home) =~ ~s(secret_store = "file")
      assert Application.get_env(:fermix_core, :secret_store) == :file
    end

    test "a secret saved together with the choice lands in the chosen store as @file", %{
      home: home
    } do
      assert {:ok, _report} =
               Wizard.report().wizard
               |> Wizard.save_answers(secret_store: "file", openai_api_key: "sk-in-a-file")

      contents = config_contents(home)
      assert contents =~ ~s(secret_store = "file")
      assert contents =~ ~s(api_key = "@file")
      refute contents =~ "sk-in-a-file"

      assert {:ok, "sk-in-a-file"} = SecretWriter.get(:openai_api_key, store: :file)
      assert {:error, :missing_secret} = SecretWriter.get(:openai_api_key, store: :keyring)
    end

    test "choosing the keyring again writes new secrets there, and touches nothing stored", %{
      home: home
    } do
      {:ok, _} =
        Wizard.report().wizard
        |> Wizard.save_answers(secret_store: "file", openai_api_key: "sk-file")

      {:ok, _} =
        Wizard.report().wizard
        |> Wizard.save_answers(secret_store: "keyring", xai_api_key: "xai-ring")

      contents = config_contents(home)
      refute contents =~ "secret_store"
      assert contents =~ ~s(api_key = "@file")
      assert contents =~ ~s(api_key = "@keyring")
      assert {:ok, "sk-file"} = SecretWriter.get(:openai_api_key, store: :file)
      assert {:ok, "xai-ring"} = SecretWriter.get(:xai_api_key, store: :keyring)
    end

    test "a store nobody declared is refused before anything is written", %{home: home} do
      assert {:error, sentence} =
               Wizard.report().wizard
               |> Wizard.save_answers(secret_store: "vault", openai_api_key: "sk-x")

      assert sentence =~ ~s(secret_store must be "keyring" or "file")
      refute File.exists?(Path.join(home, "config.toml")) and config_contents(home) =~ "sk-x"
      assert {:error, :missing_secret} = SecretWriter.get(:openai_api_key, store: :keyring)
    end

    test "a locked keyring whose unlock prompt is cancelled refuses with the verdict and names the file store" do
      FermixTestSupport.SecretWriterStub.set_verdict(%{
        store: :keyring,
        state: :locked,
        sentence: "the login keyring is locked"
      })

      on_exit(fn -> FermixTestSupport.SecretWriterStub.clear_verdict(:keyring) end)

      assert {:error, {:secret_store_failed, :telegram_bot_token, sentence}} =
               Wizard.report().wizard |> Wizard.save_answers(telegram_bot_token: "123:abc")

      assert sentence =~
               "TELEGRAM_BOT_TOKEN could not be saved: the login keyring is locked, and the " <>
                 "unlock prompt was cancelled or left unanswered."

      assert sentence =~ "fermix setup --secret-store file"
      FermixTestSupport.SecretWriterStub.clear_verdict(:keyring)
      assert {:error, :missing_secret} = SecretWriter.get(:telegram_bot_token, store: :keyring)
    end

    test "a locked keyring whose unlock prompt is answered saves to the keyring, as before", %{
      home: home
    } do
      FermixTestSupport.SecretWriterStub.set_verdict(
        %{store: :keyring, state: :locked, sentence: "the login keyring is locked"},
        unlock_on_prompt: true
      )

      on_exit(fn -> FermixTestSupport.SecretWriterStub.clear_verdict(:keyring) end)

      assert {:ok, _report} =
               Wizard.report().wizard |> Wizard.save_answers(telegram_bot_token: "123:abc")

      assert config_contents(home) =~ ~s(bot_token = "@keyring")
      assert {:ok, "123:abc"} = SecretWriter.get(:telegram_bot_token, store: :keyring)
    end

    test "a store with nothing to answer is refused before any write, with its verdict" do
      FermixTestSupport.SecretWriterStub.set_verdict(%{
        store: :keyring,
        state: :service_absent,
        sentence: "no keyring service (Secret Service) is running on this session bus"
      })

      on_exit(fn -> FermixTestSupport.SecretWriterStub.clear_verdict(:keyring) end)

      assert {:error, {:secret_store_failed, :telegram_bot_token, sentence}} =
               Wizard.report().wizard |> Wizard.save_answers(telegram_bot_token: "123:abc")

      assert sentence =~ "TELEGRAM_BOT_TOKEN could not be saved: no keyring service"
      assert sentence =~ "fermix setup --secret-store file"
    end

    test "with the keyring locked, the same save succeeds once the file store is chosen", %{
      home: home
    } do
      FermixTestSupport.SecretWriterStub.set_verdict(%{
        store: :keyring,
        state: :locked,
        sentence: "the login keyring is locked"
      })

      on_exit(fn -> FermixTestSupport.SecretWriterStub.clear_verdict(:keyring) end)

      assert {:ok, _report} =
               Wizard.report().wizard
               |> Wizard.save_answers(secret_store: "file", telegram_bot_token: "123:abc")

      assert config_contents(home) =~ ~s(bot_token = "@file")
      assert {:ok, "123:abc"} = SecretWriter.get(:telegram_bot_token, store: :file)
    end

    test "the management door's put_secret asks the store first, and carries the verdict" do
      FermixTestSupport.SecretWriterStub.set_verdict(%{
        store: :keyring,
        state: :locked,
        sentence: "the login keyring is locked"
      })

      on_exit(fn -> FermixTestSupport.SecretWriterStub.clear_verdict(:keyring) end)

      # Locked is tried (the prompt), and the cancelled prompt is the failure.
      assert {:error, {:secret_store_failed, :telegram_bot_token, {:helper_failed, _, 1, _}}} =
               Wizard.put_secret(:telegram_bot_token, "123:abc")

      FermixTestSupport.SecretWriterStub.set_verdict(%{
        store: :keyring,
        state: :service_absent,
        sentence: "no keyring service"
      })

      # Nothing to answer: refused with the verdict, no write tried.
      assert {:error,
              {:secret_store_failed, :telegram_bot_token, {:verdict, %{state: :service_absent}}}} =
               Wizard.put_secret(:telegram_bot_token, "123:abc")

      FermixTestSupport.SecretWriterStub.clear_verdict(:keyring)
      assert {:error, :missing_secret} = SecretWriter.get(:telegram_bot_token, store: :keyring)
    end

    test "the file store's own refusal names no other store" do
      FermixTestSupport.SecretWriterStub.set_verdict(%{
        store: :file,
        state: :unavailable,
        sentence: "the Fermix home does not exist"
      })

      on_exit(fn -> FermixTestSupport.SecretWriterStub.clear_verdict(:file) end)
      {:ok, _} = Wizard.report().wizard |> Wizard.save_answers(secret_store: "file")

      assert {:error, {:secret_store_failed, :openai_api_key, sentence}} =
               Wizard.report().wizard |> Wizard.save_answers(openai_api_key: "sk-x")

      assert sentence == "OPENAI_API_KEY could not be saved: the Fermix home does not exist."
    end
  end

  describe "set_provider_auth_mode/2" do
    test "writes the named provider's auth_mode to config" do
      assert {:ok, _report} = Wizard.set_provider_auth_mode(:xai, :oauth)
      assert provider_auth_mode(:xai) == :oauth

      assert {:ok, _report} = Wizard.set_provider_auth_mode(:xai, :api_key)
      assert provider_auth_mode(:xai) == :api_key
    end

    test "targets the named provider regardless of the active provider" do
      assert {:ok, _report} = Wizard.set_provider_auth_mode(:anthropic, :oauth)
      assert provider_auth_mode(:anthropic) == :oauth
    end

    test "raises on an invalid auth_mode" do
      assert_raise ArgumentError, ~r/auth_mode must be/, fn ->
        Wizard.set_provider_auth_mode(:xai, :bogus)
      end
    end
  end

  describe "save_answers/2 provider auth_mode" do
    test "persists per-provider auth_mode answers to the right blocks" do
      assert {:ok, _report} =
               Wizard.save_answers(Wizard.report().wizard,
                 anthropic_auth_mode: "oauth",
                 xai_auth_mode: "oauth"
               )

      assert provider_auth_mode(:anthropic) == :oauth
      assert provider_auth_mode(:xai) == :oauth
    end
  end

  # M97 §4, §7.2: a setup page left open while this computer's own settings
  # changed elsewhere (the app switching an offer off, another tab tightening
  # the sandbox, the recorder turned off) saves an unrelated answer. The save
  # writes the machine tables it changed and nothing else of the machine
  # file: every other is the file's at save time, and so is what runs.
  describe "a page that went stale" do
    test "never turns a machine switch back on, loosens the sandbox or starts the recorder" do
      home = System.get_env("FERMIX_HOME")

      File.write!(Path.join(home, "machine.toml"), """
      [sandbox]
      mode = "open"

      [fermix_core.computer_history]
      enabled = true

      [fermix_core.computer]
      enabled = true
      files_and_shell = true
      """)

      {:ok, opened} = ConfigStore.load_runtime_config()
      :ok = ConfigStore.apply_snapshot(opened)
      stale = Wizard.report().wizard

      # Elsewhere, since: the app switches this computer off on disk, another
      # page tightens the sandbox and turns the recorder off.
      :ok = Switches.write(home, enabled: false, files_and_shell: true)
      assert {:ok, _report} = Wizard.set_sandbox_overrides(:strict, nil, nil)

      assert {:ok, _report} =
               Wizard.save_answers(Wizard.report().wizard, computer_history_enabled: false)

      assert {:ok, _report} = Wizard.save_answers(stale, bot_name: "Orchard")

      {:ok, saved} = ConfigStore.load_runtime_config()
      assert Keyword.fetch!(saved.fermix_core[:computer], :enabled) == false
      assert Keyword.fetch!(saved.fermix_core[:computer], :files_and_shell) == true
      assert SandboxConfig.normalize(saved.sandbox).mode == :strict
      assert Keyword.fetch!(saved.fermix_core[:computer_history], :enabled) == false

      # What runs is the file's too.
      assert Keyword.fetch!(Application.get_env(:fermix_core, :computer), :enabled) == false

      assert Keyword.fetch!(Application.get_env(:fermix_core, :computer_history), :enabled) ==
               false

      assert SandboxConfig.normalize(Application.get_env(:fermix_core, :sandbox)).mode == :strict

      # The answer the stale page did give is saved.
      assert saved.fermix_core |> Keyword.fetch!(:agent) |> Keyword.fetch!(:name) == "Orchard"
    end
  end

  defp provider_auth_mode(provider) do
    {:ok, snapshot} = ConfigStore.load_runtime_config()

    snapshot.fermix_core
    |> Keyword.get(:providers, [])
    |> Keyword.get(provider, [])
    |> Keyword.get(:auth_mode)
  end

  defp restore_env(app, key, :error), do: Application.delete_env(app, key)
  defp restore_env(app, key, {:ok, value}), do: Application.put_env(app, key, value)
  defp restore_secret_writer(nil), do: Application.delete_env(:fermix_core, :secret_writer)
  defp restore_secret_writer(value), do: Application.put_env(:fermix_core, :secret_writer, value)

  defp secret_bytes do
    [
      "sk-all-secrets",
      "telegram-secret",
      "whatsapp-access-secret",
      "whatsapp-verify-secret",
      "whatsapp-app-secret",
      "discord-secret",
      "slack-secret",
      "slack-signing-secret"
    ]
  end

  defp start_memory_repo! do
    unique = System.unique_integer([:positive, :monotonic])
    db_path = Path.join(System.tmp_dir!(), "fermix-wizard-#{unique}.db")
    bootstrap_dir = Path.join(System.tmp_dir!(), "fermix-wizard-bootstrap-#{unique}")
    memory_dir = Path.join(System.tmp_dir!(), "fermix-wizard-memory-#{unique}")

    previous_bootstrap = Application.get_env(:fermix_core, :prompt_bootstrap, [])
    previous_memory = Application.get_env(:fermix_core, :memory, [])
    # The suite pins a seeder stub; a test that starts a repo wants the real one.
    previous_seeder = Application.get_env(:fermix_core, :prompt_seeder)
    Application.put_env(:fermix_core, :prompt_seeder, FermixCore.Prompt.SetupSeeder)

    Application.put_env(
      :fermix_core,
      :prompt_bootstrap,
      Keyword.put(previous_bootstrap, :bootstrap_dir, bootstrap_dir)
    )

    Application.put_env(
      :fermix_core,
      :memory,
      previous_memory
      |> Keyword.merge(
        prompt_base_dir: memory_dir,
        agent_id: "main",
        enabled: true,
        database_path: db_path
      )
    )

    restart_global_memory_repo!()

    on_exit(fn ->
      Application.put_env(:fermix_core, :prompt_bootstrap, previous_bootstrap)
      Application.put_env(:fermix_core, :memory, previous_memory)
      Application.put_env(:fermix_core, :prompt_seeder, previous_seeder)
      restart_global_memory_repo!()
      FermixTestSupport.SafeRm.rm_rf!(bootstrap_dir)
      FermixTestSupport.SafeRm.rm_rf!(memory_dir)

      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], fn path ->
        FermixTestSupport.SafeRm.rm(path)
      end)
    end)
  end

  defp restart_global_memory_repo! do
    case Process.whereis(MemoryRepo) do
      nil ->
        :ok

      pid ->
        ref = Process.monitor(pid)
        :ok = Supervisor.terminate_child(FermixCore.Supervisor, MemoryRepo)

        receive do
          {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
        after
          1_000 -> Process.demonitor(ref, [:flush])
        end
    end

    {:ok, _pid} = Supervisor.restart_child(FermixCore.Supervisor, MemoryRepo)
    :ok
  end
end
