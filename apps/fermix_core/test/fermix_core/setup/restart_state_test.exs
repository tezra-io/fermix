defmodule FermixCore.Setup.RestartStateTest do
  @moduledoc """
  The two-baseline gates from M34 native setup §7.5, seeded rather than argued.

  Every case establishes its own home and its own application environment in
  `setup` and restores both in `on_exit`: the answers under test are derived
  from global state, so a case that read what an earlier module left behind
  would pass or fail on test order.
  """

  use ExUnit.Case, async: false

  alias FermixCore.Sandbox.Config, as: SandboxConfig
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.RestartState
  alias FermixCore.Setup.SecretWriteLog
  alias FermixTestSupport.SafeRm

  @env_keys [
    :providers,
    :personalization,
    :agent,
    :realtime,
    :harness,
    :meetings,
    :sandbox,
    :network
  ]

  setup {FermixTestSupport.AppSettings, :restore_on_exit}

  setup do
    home = System.get_env("FERMIX_HOME")
    core = Map.new(@env_keys, fn key -> {key, Application.get_env(:fermix_core, key)} end)
    telegram = Application.get_env(:fermix_channels, :telegram)
    mobile = Application.get_env(:fermix_channels, :mobile)
    accessories = Application.get_env(:fermix_channels, :accessories)
    secret_writer = Application.get_env(:fermix_core, :secret_writer)

    Application.put_env(:fermix_core, :secret_writer, FermixTestSupport.SecretWriterStub)
    FermixTestSupport.SecretWriterStub.reset()

    tmp = SafeRm.make_tmp_dir!("restart_state_home")
    System.put_env("FERMIX_HOME", tmp)

    on_exit(fn ->
      Enum.each(core, fn {key, value} -> restore(:fermix_core, key, value) end)
      restore(:fermix_channels, :telegram, telegram)
      restore(:fermix_channels, :mobile, mobile)
      restore(:fermix_channels, :accessories, accessories)
      restore(:fermix_core, :secret_writer, secret_writer)
      FermixTestSupport.SecretWriterStub.reset()

      case home do
        nil -> System.delete_env("FERMIX_HOME")
        value -> System.put_env("FERMIX_HOME", value)
      end

      SafeRm.rm_rf!(tmp)
    end)

    %{home: tmp}
  end

  describe "a home with no settings file" do
    test "reports clear and needs no restart before the first save" do
      server = start_state()

      assert RestartState.config_state(server: server) == :clear
      assert RestartState.restart(server: server) == %{required: false, reasons: []}
    end

    # The two-baseline proof. `current_snapshot/0` carries the compiled
    # `telegram: [enabled: true]` default while a parsed file with no telegram
    # block carries `telegram: []`, so a single baseline reports a phantom
    # `channels` reason or a phantom external change on every fresh install.
    test "a 0.9.x file with no channel block is still clear and needs no restart", %{home: home} do
      File.write!(Path.join(home, "config.toml"), """
      [fermix_core.providers.openai]
      default_model = "gpt-5.6"
      """)

      Application.put_env(:fermix_channels, :telegram, enabled: true)
      server = start_state()

      assert RestartState.config_state(server: server) == :clear
      assert RestartState.restart(server: server) == %{required: false, reasons: []}
    end
  end

  describe "boot-bound changes" do
    test "a section changed since boot is a reason with the daemon's own sentence" do
      server = start_state()
      Application.put_env(:fermix_core, :realtime, enabled: true)

      assert %{required: true, reasons: [reason]} = RestartState.restart(server: server)
      assert reason.section == "realtime"
      assert reason.sentence == "Voice settings changed since Fermix started."
    end

    # The outbound pools are built from the proxy at boot, so a saved proxy is
    # not in force until the daemon starts again, and the banner has to say so.
    test "a proxy set since boot is a reason" do
      server = start_state()
      Application.put_env(:fermix_core, :network, proxy: "http://proxy.corp.test:3128")

      assert %{required: true, reasons: [reason]} = RestartState.restart(server: server)
      assert reason.section == "network"
      assert reason.sentence == "Network settings changed since Fermix started."
    end

    # `lifecycle.commit` runs the daemon's shutdown path, so the boot baseline
    # resets by the process starting again. A reset that did not also restart
    # the daemon would report "no restart needed" for a change still not applied.
    test "restarting the state re-captures the boot baseline and clears the reasons" do
      server = start_state()
      Application.put_env(:fermix_core, :realtime, enabled: true)
      assert %{required: true} = RestartState.restart(server: server)

      restarted = start_state()
      assert RestartState.restart(server: restarted) == %{required: false, reasons: []}
    end

    test "every published section carries a sentence in sentence case" do
      for {section, sentence} <- RestartState.boot_bound_sections() do
        assert is_atom(section)
        assert String.ends_with?(sentence, "."), "#{section} sentence is not a sentence"
        refute sentence =~ "—", "#{section} sentence carries an em dash"
        refute sentence =~ "!", "#{section} sentence carries an exclamation mark"
      end
    end
  end

  # M45 §4.5: the shell tool and command capabilities read the environment
  # policy on every call, so storing a skill's key must not ask for a restart.
  # The rest of the sandbox section is still read at boot.
  describe "the sandbox environment policy" do
    test "an env change since boot is no restart reason" do
      Application.put_env(:fermix_core, :sandbox, SandboxConfig.normalize(%{}))
      server = start_state()

      Application.put_env(
        :fermix_core,
        :sandbox,
        SandboxConfig.normalize(
          env: [
            allow: ["ALPACA_API_KEY"],
            deny: ["OTHER"],
            sources: %{"ALPACA_API_KEY" => %{source: :command, command: "/bin/echo"}}
          ]
        )
      )

      assert RestartState.restart(server: server) == %{required: false, reasons: []}
    end

    # The negative control: the rule narrows the section, it does not drop it.
    test "a mode change in the same section is still a reason" do
      Application.put_env(:fermix_core, :sandbox, SandboxConfig.normalize(%{mode: :standard}))
      server = start_state()

      Application.put_env(:fermix_core, :sandbox, SandboxConfig.normalize(%{mode: :strict}))

      assert %{required: true, reasons: [reason]} = RestartState.restart(server: server)
      assert reason.section == "sandbox"
      assert reason.sentence == "Sandbox settings changed since Fermix started."
    end

    # Not boot-bound is not unwatched: a later save would revert an outside edit
    # to the allow list exactly as it would any other section.
    test "an outside edit to the env policy is still an external change", %{home: home} do
      # The sandbox is this computer's own (M97 §4).
      path = Path.join(home, "machine.toml")
      File.write!(path, "[sandbox.env]\nallow = [\"A_KEY\"]\n")
      server = start_state()
      assert RestartState.config_state(server: server) == :clear

      File.write!(path, "[sandbox.env]\nallow = [\"A_KEY\", \"B_KEY\"]\n")

      assert {:external_change, ["sandbox"]} = RestartState.config_state(server: server)
    end

    test "boot_bound?/1 answers for a section and for a part of one" do
      assert RestartState.boot_bound?([:sandbox])
      assert RestartState.boot_bound?([:sandbox, :commands])
      refute RestartState.boot_bound?([:sandbox, :env])
      assert RestartState.boot_bound?([:providers, :openai])
      refute RestartState.boot_bound?([:memory])
    end
  end

  # M91 E3: the accessory link's switch starts or stops its subtree when it is
  # written, as the phone's does, so it asks for no restart either.
  describe "the accessory link's switch" do
    test "a switch change since boot is no restart reason" do
      Application.put_env(:fermix_channels, :accessories, [])
      server = start_state()

      Application.put_env(:fermix_channels, :accessories, enabled: true)

      assert RestartState.restart(server: server) == %{required: false, reasons: []}
      refute RestartState.boot_bound?([:channels, :accessories, :enabled])
    end
  end

  # M51 §5.5 (owner 2026-10-10): the phone channel's switch is applied the
  # moment it is written, so turning it on or off asks for no restart. Its port,
  # address and announcement are still read when the subtree starts.
  describe "the phone channel's switch" do
    test "a switch change since boot is no restart reason" do
      Application.put_env(:fermix_channels, :mobile, enabled: false, port: 4_031)
      server = start_state()

      Application.put_env(:fermix_channels, :mobile, enabled: true, port: 4_031)

      assert RestartState.restart(server: server) == %{required: false, reasons: []}
    end

    # The negative control: the rule narrows the phone block, it does not drop it.
    test "a port change in the same block is still a reason" do
      Application.put_env(:fermix_channels, :mobile, enabled: true, port: 4_031)
      server = start_state()

      Application.put_env(:fermix_channels, :mobile, enabled: true, port: 4_131)

      assert %{required: true, reasons: [reason]} = RestartState.restart(server: server)
      assert reason.section == "channels"
    end

    test "boot_bound?/1 answers for the switch and for the rest of the block" do
      refute RestartState.boot_bound?([:channels, :mobile, :enabled])
      assert RestartState.boot_bound?([:channels, :mobile, :port])
      assert RestartState.boot_bound?([:channels, :mobile])
      assert RestartState.boot_bound?([:channels])
      assert RestartState.boot_bound?([:channels, :telegram, :enabled])
    end
  end

  # The fifth input: a transport a boot would start now that this boot did not
  # register, as the channels application reports it. A boot whose setup was not
  # finished registers none, so finishing setup afterwards changes no config
  # section and rotates no secret; this is the reason that asks for the restart.
  describe "channels this boot did not start" do
    defmodule WaitingProvider do
      def waiting_for_restart, do: [FermixChannels.Channels.Telegram.Poller]
    end

    test "a transport waiting for a restart is a channels reason in the daemon's words" do
      server =
        start_state(transports_waiting: fn -> [FermixChannels.Channels.Telegram.Poller] end)

      assert RestartState.restart(server: server) == %{
               required: true,
               reasons: [
                 %{section: "channels", sentence: RestartState.waiting_transports_sentence()}
               ]
             }
    end

    test "a changed channel block and a waiting transport are one channels reason" do
      Application.put_env(:fermix_channels, :mobile, enabled: true, port: 4_031)
      server = start_state(transports_waiting: fn -> [FermixChannels.Mobile.Supervisor] end)
      Application.put_env(:fermix_channels, :mobile, enabled: true, port: 4_131)

      assert %{required: true, reasons: [%{section: "channels"}]} =
               RestartState.restart(server: server)
    end

    test "by default it asks the provider the channels application registers" do
      previous = Application.get_env(:fermix_core, :transport_restart_provider)
      on_exit(fn -> restore(:fermix_core, :transport_restart_provider, previous) end)

      Application.put_env(:fermix_core, :transport_restart_provider, WaitingProvider)
      server = :restart_state_registered_provider
      start_supervised!({RestartState, name: server, cache_ttl_ms: 0}, id: server)

      assert %{required: true, reasons: [%{section: "channels"}]} =
               RestartState.restart(server: server)

      Application.delete_env(:fermix_core, :transport_restart_provider)
      assert RestartState.restart(server: server) == %{required: false, reasons: []}
    end
  end

  # M60: the cue filter's default model is read at every filter call
  # (`RoutingOverrides.filter/0`), so changing it asks for no restart.
  describe "the cue filter's default model" do
    setup do
      original = Application.get_env(:fermix_core, :routing)
      on_exit(fn -> Application.put_env(:fermix_core, :routing, original || []) end)
    end

    test "a filter model change since boot is no restart reason" do
      Application.put_env(:fermix_core, :routing, [])
      server = start_state()

      Application.put_env(:fermix_core, :routing,
        filter_provider: "anthropic",
        filter_model: "claude-haiku-4-5",
        filter_reasoning_effort: "low"
      )

      assert RestartState.restart(server: server) == %{required: false, reasons: []}
    end

    # The negative control: the rule narrows routing, it does not drop it.
    test "a cron model change is still a reason" do
      Application.put_env(:fermix_core, :routing, [])
      server = start_state()

      Application.put_env(:fermix_core, :routing, cron_model: "claude-haiku-4-5")

      assert %{required: true, reasons: [reason]} = RestartState.restart(server: server)
      assert reason.section == "routing"
      refute RestartState.boot_bound?([:routing, :filter_model])
      assert RestartState.boot_bound?([:routing, :cron_model])
    end
  end

  # M60: the cue tree starts at boot, so its switch and the door's port need a
  # restart; sources reconcile live and mandates are read at every call.
  describe "cue settings" do
    setup do
      original = Application.get_env(:fermix_core, :cues)

      on_exit(fn ->
        if original,
          do: Application.put_env(:fermix_core, :cues, original),
          else: Application.delete_env(:fermix_core, :cues)
      end)
    end

    test "turning cues on or moving the door is a restart reason" do
      Application.put_env(:fermix_core, :cues, enabled: false)
      server = start_state()

      Application.put_env(:fermix_core, :cues, enabled: true)

      assert %{required: true, reasons: [reason]} = RestartState.restart(server: server)
      assert reason.section == "cues"
      assert RestartState.boot_bound?([:cues, :door_port])
    end

    test "a source, a mandate, the mandates switch, the screen or its decision model is no restart reason" do
      Application.put_env(:fermix_core, :cues, enabled: true)
      server = start_state()

      Application.put_env(:fermix_core, :cues,
        enabled: true,
        mandates_enabled: false,
        screen: :decision_model,
        decision_provider: :openrouter,
        sources: %{"eng-blogs" => [preset: "rss", url: "https://example.org/feed"]},
        mandates: %{"release-issues" => [job: "job_1"]}
      )

      assert RestartState.restart(server: server) == %{required: false, reasons: []}
      refute RestartState.boot_bound?([:cues, :sources])
      refute RestartState.boot_bound?([:cues, :screen])
      refute RestartState.boot_bound?([:cues, :decision_provider])
    end
  end

  # M119 S6b: a window task reads the planner model choice when it starts, so
  # choosing one is live; the rest of the section still waits for a restart.
  describe "computer use settings" do
    setup do
      original = Application.get_env(:fermix_core, :computer_use)

      on_exit(fn ->
        if original,
          do: Application.put_env(:fermix_core, :computer_use, original),
          else: Application.delete_env(:fermix_core, :computer_use)
      end)
    end

    test "choosing a planner model is no restart reason" do
      Application.put_env(:fermix_core, :computer_use, enabled: true)
      server = start_state()

      Application.put_env(:fermix_core, :computer_use,
        enabled: true,
        window_planner: "openrouter_qwen_4_35b"
      )

      assert RestartState.restart(server: server) == %{required: false, reasons: []}
      refute RestartState.boot_bound?([:computer_use, :window_planner])
    end

    test "turning computer use on is still a restart reason" do
      Application.put_env(:fermix_core, :computer_use, enabled: false)
      server = start_state()

      Application.put_env(:fermix_core, :computer_use, enabled: true)

      assert %{required: true, reasons: [reason]} = RestartState.restart(server: server)
      assert reason.section == "computer_use"
      assert RestartState.boot_bound?([:computer_use, :enabled])
    end
  end

  # Terminal requests are in `machine.toml` alone, written by the process that has just
  # turned them on or off: application environment holds none (`Harness.Config`). A
  # row of the settings asks `boot_bound?/1` whether its change waits for a restart;
  # the rest of the section does.
  describe "coding harness settings" do
    setup do
      original = Application.get_env(:fermix_core, :harness)

      on_exit(fn ->
        if original,
          do: Application.put_env(:fermix_core, :harness, original),
          else: Application.delete_env(:fermix_core, :harness)
      end)
    end

    test "turning a terminal's requests on is no restart reason", %{home: home} do
      Application.put_env(:fermix_core, :harness, approved: true)
      server = start_state()

      pairs = [{"approved", "true"}, {"claude_terminal_requests", "true"}]
      :ok = ConfigStore.put_machine_table(home, "fermix_core.harness", pairs)
      :ok = RestartState.record_persisted_baseline(server: server)

      assert {:ok, %{"claude_terminal_requests" => true}} =
               ConfigStore.machine_table(home, "fermix_core.harness")

      assert RestartState.restart(server: server) == %{required: false, reasons: []}
      refute RestartState.boot_bound?([:harness, :claude_terminal_requests])
    end

    test "approving coding harnesses is still a restart reason" do
      Application.put_env(:fermix_core, :harness, approved: false)
      server = start_state()

      Application.put_env(:fermix_core, :harness, approved: true)

      assert %{required: true, reasons: [reason]} = RestartState.restart(server: server)
      assert reason.section == "harness"
      assert RestartState.boot_bound?([:harness, :approved])
    end
  end

  describe "a secret replaced since boot" do
    # The fourth input, and the one neither baseline can see: a rotation writes
    # the same `@keyring` sentinel over the same sentinel, so the document and
    # application environment are identical before and after.
    test "a boot-bound key is a restart reason under its own section" do
      log = start_write_log()
      server = start_state(write_log: log)
      assert RestartState.restart(server: server) == %{required: false, reasons: []}

      assert SecretWriteLog.put(:openai_api_key, "sk-rotated", write_log: log) == :ok

      assert %{required: true, reasons: [reason]} = RestartState.restart(server: server)
      assert reason.section == "providers"
    end

    test "a channel token is a restart reason under channels" do
      log = start_write_log()
      server = start_state(write_log: log)

      assert SecretWriteLog.put(:telegram_bot_token, "1:abc", write_log: log) == :ok

      assert %{required: true, reasons: [reason]} = RestartState.restart(server: server)
      assert reason.section == "channels"
    end

    # A search key is read per call, so rotating it needs no restart. A blanket
    # "any secret write means restart" would ask for one on every key.
    test "a key whose section is read per call is no reason at all" do
      log = start_write_log()
      server = start_state(write_log: log)

      assert SecretWriteLog.put(:tavily_api_key, "tvly-1", write_log: log) == :ok

      assert RestartState.restart(server: server) == %{required: false, reasons: []}
    end
  end

  describe "a file written from outside" do
    test "reports external_change, and recording the baseline clears it", %{home: home} do
      path = Path.join(home, "config.toml")
      File.write!(path, "[fermix_core.providers.openai]\ndefault_model = \"gpt-5.6\"\n")
      server = start_state()
      assert RestartState.config_state(server: server) == :clear

      File.write!(path, "[fermix_core.providers.openai]\ndefault_model = \"gpt-5.6-sol\"\n")
      assert {:external_change, sections} = RestartState.config_state(server: server)
      assert "providers" in sections

      # The third writer: without it the one action offered to clear the state
      # would leave the baseline where it was and the refusal would stand.
      assert RestartState.record_persisted_baseline(server: server) == :ok
      assert RestartState.config_state(server: server) == :clear
    end

    # The read cache bounds the polled banner reads; a write decision is never
    # served from it. With the cache primed `:clear`, an outside edit made
    # inside the window used to pass the guard, so a secret write stored its
    # value and the commit after it refused (or reverted the edit).
    test "the write guard reads the file even while a cached answer is warm", %{home: home} do
      path = Path.join(home, "config.toml")
      File.write!(path, "[fermix_core.providers.openai]\ndefault_model = \"a\"\n")
      server = start_state(cache_ttl_ms: :timer.hours(1))
      assert RestartState.config_state(server: server) == :clear

      File.write!(path, "[fermix_core.providers.openai]\ndefault_model = \"b\"\n")

      assert {:error, {:external_change, sections}} = RestartState.writable(server: server)
      assert "providers" in sections
      # The banner read stays within its bound, and the fresh answer refreshed it.
      assert {:external_change, _sections} = RestartState.config_state(server: server)
    end

    test "an external change is a restart reason of its own", %{home: home} do
      path = Path.join(home, "config.toml")
      File.write!(path, "[fermix_core.providers.openai]\ndefault_model = \"gpt-5.6\"\n")
      server = start_state()

      File.write!(path, "[fermix_core.providers.openai]\ndefault_model = \"gpt-5.6-sol\"\n")

      assert %{required: true, reasons: reasons} = RestartState.restart(server: server)
      assert Enum.any?(reasons, &(&1.section == "settings_file"))
    end

    test "a second external write after a reload is a fresh change, never a latch", %{home: home} do
      path = Path.join(home, "config.toml")
      File.write!(path, "[fermix_core.providers.openai]\ndefault_model = \"a\"\n")
      server = start_state()

      File.write!(path, "[fermix_core.providers.openai]\ndefault_model = \"b\"\n")
      assert {:external_change, _sections} = RestartState.config_state(server: server)
      assert RestartState.record_persisted_baseline(server: server) == :ok
      assert RestartState.config_state(server: server) == :clear

      File.write!(path, "[fermix_core.providers.openai]\ndefault_model = \"c\"\n")
      assert {:external_change, _again} = RestartState.config_state(server: server)
    end

    test "reverting an external edit clears the state with no reload", %{home: home} do
      path = Path.join(home, "config.toml")
      original = "[fermix_core.providers.openai]\ndefault_model = \"a\"\n"
      File.write!(path, original)
      server = start_state()

      File.write!(path, "[fermix_core.providers.openai]\ndefault_model = \"b\"\n")
      assert {:external_change, _sections} = RestartState.config_state(server: server)

      File.write!(path, original)
      assert RestartState.config_state(server: server) == :clear
    end
  end

  describe "a file that cannot be parsed" do
    # `load_runtime_config/1` raises rather than returns for a poisoned file, and
    # an uncaught raise would take `/health`, `overview.get` and every write
    # result with it, so the daemon could not render the state that explains the
    # problem.
    test "reports config_unreadable with the parser's own sentence, and still answers", %{
      home: home
    } do
      File.write!(Path.join(home, "config.toml"), "[fermix_core.providers]\nopenai = 5\n")
      server = start_state()

      assert {:config_unreadable, sentence} = RestartState.config_state(server: server)
      assert is_binary(sentence) and sentence != ""
      assert %{required: _required, reasons: _reasons} = RestartState.restart(server: server)
    end

    # The parser's ArgumentError message IS the operator's sentence; a function
    # clause message is not — it names an internal function and would be shown
    # verbatim under a banner the operator cannot act on.
    test "a wrong-shape value is published in the daemon's own words", %{home: home} do
      File.write!(Path.join(home, "config.toml"), "[fermix_core.providers]\nopenai = 5\n")
      server = start_state()

      assert {:config_unreadable, sentence} = RestartState.config_state(server: server)

      refute sentence =~ "no function clause"
      refute sentence =~ "FermixCore."
      refute sentence =~ "/2"
    end

    test "an operator-facing parse refusal keeps the parser's own sentence", %{home: home} do
      File.write!(Path.join(home, "config.toml"), "[fermix_core.transcription]\nnosuch = 1\n")
      server = start_state()

      assert {:config_unreadable, sentence} = RestartState.config_state(server: server)
      assert sentence =~ "nosuch"
    end
  end

  # A baseline describes one file. Reporting every section of a freshly
  # pointed-at home as an outside change would invent a fact rather than admit
  # there is no baseline for it yet.
  test "a home change re-establishes the baseline instead of reporting a change", %{home: home} do
    File.write!(
      Path.join(home, "config.toml"),
      "[fermix_core.providers.openai]\ndefault_model = \"a\"\n"
    )

    server = start_state()
    assert RestartState.config_state(server: server) == :clear

    other = SafeRm.make_tmp_dir!("restart_state_other_home")
    on_exit(fn -> SafeRm.rm_rf!(other) end)

    File.write!(
      Path.join(other, "config.toml"),
      "[fermix_core.providers.openai]\ndefault_model = \"z\"\n"
    )

    System.put_env("FERMIX_HOME", other)

    assert RestartState.config_state(server: server) == :clear
  end

  describe "with no server running" do
    # A tree-less verb has read nothing and started nothing. That is two declared
    # configurations of one read, not a fallback chain.
    test "answers clear and no restart rather than guessing" do
      assert RestartState.config_state(server: :restart_state_absent) == :clear

      assert RestartState.restart(server: :restart_state_absent) == %{
               required: false,
               reasons: []
             }

      assert RestartState.record_persisted_baseline(server: :restart_state_absent) == :ok
    end
  end

  test "previous_config_path names the kept file only when one exists", %{home: home} do
    assert RestartState.previous_config_path() == nil

    path = Path.join(home, "config.toml.previous")
    File.write!(path, "")
    assert RestartState.previous_config_path() == path
  end

  # `cache_ttl_ms: 0` so a case can write the file and read the answer in the
  # same millisecond. The cache is a polled-read bound, not part of the
  # behaviour under test, and its own expiry is covered by the default.
  # Nothing waits for a restart unless a case says so: the default reads the
  # provider the channels application registers in this VM, which is global.
  defp start_state(opts \\ []) do
    name = :"restart_state_#{System.unique_integer([:positive, :monotonic])}"
    defaults = [name: name, cache_ttl_ms: 0, transports_waiting: fn -> [] end]

    start_supervised!({RestartState, Keyword.merge(defaults, opts)}, id: name)

    name
  end

  defp start_write_log do
    name = :"secret_write_log_#{System.unique_integer([:positive, :monotonic])}"
    start_supervised!({SecretWriteLog, name: name}, id: name)
    name
  end

  defp restore(app, key, nil), do: Application.delete_env(app, key)
  defp restore(app, key, value), do: Application.put_env(app, key, value)
end
