defmodule FermixCore.Setup.ConfigStoreTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.ComputerHistory.Config, as: ComputerHistoryConfig
  alias FermixCore.Cues.Config, as: CuesConfig
  alias FermixCore.Cues.SourceManager
  alias FermixCore.Cues.SourceSupervisor
  alias FermixCore.Harness.Config, as: HarnessConfig
  alias FermixCore.Home.Archive.ConfigText
  alias FermixCore.Meetings.Config, as: MeetingsConfig
  alias FermixCore.OpenLoops.Config, as: OpenLoopsConfig
  alias FermixCore.PhoneCalls.Config, as: PhoneCallsConfig
  alias FermixCore.Plugins.Retired
  alias FermixCore.Providers.Descriptor
  alias FermixCore.Providers.PrimaryConfig
  alias FermixCore.Realtime.Config, as: RealtimeConfig
  alias FermixCore.Realtime.GrokSessionServer
  alias FermixCore.Realtime.LiveSessionServer
  alias FermixCore.Realtime.SessionServer
  alias FermixCore.Realtime.SessionSupervisor
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.MachineFile
  alias FermixCore.Setup.SettingsGeneration
  alias FermixCore.Setup.SettingsRegistry
  alias FermixCore.Tools.Media.Registry, as: MediaRegistry
  alias FermixCore.Tools.PlaceSearch.Config, as: PlaceSearchConfig
  alias FermixCore.Trace.RetentionConfig, as: TraceRetentionConfig

  setup do
    fermix_home = System.get_env("FERMIX_HOME")
    personalization = Application.get_env(:fermix_core, :personalization, [])
    agent = Application.get_env(:fermix_core, :agent, [])
    jobs = Application.get_env(:fermix_core, :jobs, [])
    compaction = Application.get_env(:fermix_core, :compaction, [])
    network = Application.get_env(:fermix_core, :network, [])
    harness = Application.get_env(:fermix_core, :harness, [])
    skill_curation = Application.get_env(:fermix_core, :skill_curation, [])
    open_loops = Application.get_env(:fermix_core, :open_loops, [])
    memory = Application.get_env(:fermix_core, :memory, [])
    realtime = Application.get_env(:fermix_core, :realtime, [])
    computer_use = Application.get_env(:fermix_core, :computer_use, [])
    transcription = Application.get_env(:fermix_core, :transcription, [])
    meetings = Application.get_env(:fermix_core, :meetings, [])
    tools = Application.get_env(:fermix_core, :tools, [])
    plugins = Application.get_env(:fermix_core, :plugins, [])
    oauth = Application.get_env(:fermix_core, :oauth, %{})
    sandbox = Application.get_env(:fermix_core, :sandbox)
    mcp_servers = Application.get_env(:fermix_core, :mcp_servers, [])
    secret_writer = Application.get_env(:fermix_core, :secret_writer)
    mobile = Application.get_env(:fermix_channels, :mobile, [])
    engine = Application.fetch_env(:fermix_core, :engine)
    snapshots = Application.fetch_env(:fermix_core, :snapshots)
    trace_retention = Application.fetch_env(:fermix_core, :trace_retention)

    FermixTestSupport.SecretWriterStub.reset()
    Application.put_env(:fermix_core, :secret_writer, FermixTestSupport.SecretWriterStub)

    on_exit(fn ->
      Application.put_env(:fermix_core, :personalization, personalization)
      Application.put_env(:fermix_core, :agent, agent)
      Application.put_env(:fermix_core, :jobs, jobs)
      Application.put_env(:fermix_core, :compaction, compaction)
      Application.put_env(:fermix_core, :network, network)
      Application.put_env(:fermix_core, :harness, harness)
      Application.put_env(:fermix_core, :skill_curation, skill_curation)
      Application.put_env(:fermix_core, :open_loops, open_loops)
      Application.put_env(:fermix_core, :memory, memory)
      Application.put_env(:fermix_core, :realtime, realtime)
      Application.put_env(:fermix_core, :computer_use, computer_use)
      Application.put_env(:fermix_core, :transcription, transcription)
      Application.put_env(:fermix_core, :meetings, meetings)
      Application.put_env(:fermix_core, :tools, tools)
      Application.put_env(:fermix_core, :plugins, plugins)
      Application.put_env(:fermix_core, :oauth, oauth)
      restore_sandbox(sandbox)
      Application.put_env(:fermix_core, :mcp_servers, mcp_servers)
      restore_secret_writer(secret_writer)
      Application.put_env(:fermix_channels, :mobile, mobile)
      restore_engine(engine)
      restore_snapshots(snapshots)
      restore_trace_retention(trace_retention)
      FermixTestSupport.SecretWriterStub.reset()

      case fermix_home do
        nil -> System.delete_env("FERMIX_HOME")
        value -> System.put_env("FERMIX_HOME", value)
      end
    end)

    :ok
  end

  defp restore_sandbox(nil), do: Application.delete_env(:fermix_core, :sandbox)
  defp restore_sandbox(value), do: Application.put_env(:fermix_core, :sandbox, value)
  defp restore_secret_writer(nil), do: Application.delete_env(:fermix_core, :secret_writer)
  defp restore_secret_writer(value), do: Application.put_env(:fermix_core, :secret_writer, value)
  defp restore_engine({:ok, value}), do: Application.put_env(:fermix_core, :engine, value)
  defp restore_engine(:error), do: Application.delete_env(:fermix_core, :engine)
  defp restore_snapshots({:ok, value}), do: Application.put_env(:fermix_core, :snapshots, value)
  defp restore_snapshots(:error), do: Application.delete_env(:fermix_core, :snapshots)

  defp restore_trace_retention({:ok, value}),
    do: Application.put_env(:fermix_core, :trace_retention, value)

  defp restore_trace_retention(:error), do: Application.delete_env(:fermix_core, :trace_retention)

  # Captures the opts each keyring read receives so the apply_snapshot/2 →
  # SecretStore → SecretWriter → CommandRunner threading is observable.
  defmodule OptsRecordingWriter do
    @behaviour FermixCore.Setup.SecretWriter

    @table __MODULE__

    def start do
      if :ets.whereis(@table) == :undefined do
        :ets.new(@table, [:named_table, :public, :bag])
      end

      :ets.delete_all_objects(@table)
      :ok
    end

    def recorded_opts, do: @table |> :ets.tab2list() |> Enum.map(fn {_key, opts} -> opts end)

    @impl true
    def available?(_opts \\ []), do: true

    # A probe reads nothing; these doubles stand in for a store that answers.
    @impl true
    def probe(opts \\ []),
      do: %{store: Keyword.get(opts, :store, :keyring), state: :available, sentence: "double"}

    @impl true
    def get(key, opts \\ []) do
      :ets.insert(@table, {key, opts})
      {:ok, "resolved-" <> Atom.to_string(key)}
    end

    @impl true
    def put(_key, _value, _opts \\ []), do: raise("resolution must never write")

    @impl true
    def delete(_key, _opts \\ []), do: raise("resolution must never delete")

    @impl true
    def command_source(key, _opts \\ []) do
      %{source: :command, command: "recording", args: [Atom.to_string(key)]}
    end
  end

  describe "apply_snapshot/2 supervised threading (boot config-provider chain)" do
    setup do
      core = Application.get_all_env(:fermix_core)
      channels = Application.get_all_env(:fermix_channels)

      :ok = OptsRecordingWriter.start()
      Application.put_env(:fermix_core, :secret_writer, OptsRecordingWriter)

      on_exit(fn ->
        Enum.each(core, fn {k, v} -> Application.put_env(:fermix_core, k, v) end)
        Enum.each(channels, fn {k, v} -> Application.put_env(:fermix_channels, k, v) end)
      end)

      :ok
    end

    @sentinel_snapshot %{fermix_core: [providers: [openai: [api_key: "@keyring"]]]}

    test "the boot entry point threads supervised: false down to the read" do
      :ok = ConfigStore.apply_snapshot(@sentinel_snapshot, supervised: false)

      opts = List.first(OptsRecordingWriter.recorded_opts())
      assert opts, "apply_snapshot resolved no keyring sentinel"
      assert Keyword.get(opts, :supervised) == false
    end

    test "a daemon apply_snapshot omits supervised (defaults to the supervised host)" do
      :ok = ConfigStore.apply_snapshot(@sentinel_snapshot)

      opts = List.first(OptsRecordingWriter.recorded_opts())
      assert opts, "apply_snapshot resolved no keyring sentinel"
      refute Keyword.has_key?(opts, :supervised)
    end
  end

  describe "bootstrap_runtime_config/1 supervised threading (boot config-provider chain)" do
    setup do
      core = Application.get_all_env(:fermix_core)
      channels = Application.get_all_env(:fermix_channels)

      :ok = OptsRecordingWriter.start()
      Application.put_env(:fermix_core, :secret_writer, OptsRecordingWriter)

      tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("config-store-bootstrap")
      System.put_env("FERMIX_HOME", tmp_home)

      File.write!(Path.join(tmp_home, "config.toml"), """
      [fermix_core.providers.openai]
      api_key = "@keyring"
      """)

      on_exit(fn ->
        Enum.each(core, fn {k, v} -> Application.put_env(:fermix_core, k, v) end)
        Enum.each(channels, fn {k, v} -> Application.put_env(:fermix_channels, k, v) end)
        FermixTestSupport.SafeRm.rm_rf!(tmp_home)
      end)

      :ok
    end

    # The boot resolve happens in load_runtime_config/1 (the sentinel is gone
    # from the snapshot before apply_snapshot re-resolves), so this must drive
    # the real entry point over a sentinel-bearing TOML — asserting only the
    # apply_snapshot seam leaves the actual boot read uncovered.
    test "the boot entry threads supervised: false through the load-path keyring read" do
      :ok = ConfigStore.bootstrap_runtime_config(supervised: false)

      recorded = OptsRecordingWriter.recorded_opts()
      assert recorded != [], "bootstrap resolved no keyring sentinel"

      for opts <- recorded do
        assert Keyword.get(opts, :supervised) == false,
               "a boot-path keyring read ran without supervised: false: #{inspect(opts)}"
      end
    end
  end

  test "current_snapshot carries all four provider blocks" do
    original = Application.get_env(:fermix_core, :providers, [])

    try do
      Application.put_env(:fermix_core, :providers, xai: [api_key: "xai-key"])

      providers = ConfigStore.current_snapshot().fermix_core[:providers]

      assert Keyword.has_key?(providers, :openai)
      assert Keyword.has_key?(providers, :openai_codex)
      assert Keyword.has_key?(providers, :anthropic)
      assert providers[:xai] == [api_key: "xai-key"]
    after
      Application.put_env(:fermix_core, :providers, original)
    end
  end

  test "workspace_paths follow FERMIX_HOME and match the persisted runtime layout" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    System.put_env("FERMIX_HOME", tmp_home)

    assert ConfigStore.workspace_paths() == %{
             workspace: Path.join(tmp_home, "workspace"),
             grants: Path.join(tmp_home, "grants"),
             bootstrap: Path.join(tmp_home, "bootstrap"),
             skills: Path.join(tmp_home, "skills"),
             plugins: Path.join(tmp_home, "plugins"),
             browser: Path.join(tmp_home, "browser"),
             journals: Path.join(tmp_home, "journals"),
             realtime: Path.join(tmp_home, "realtime"),
             mobile: Path.join(tmp_home, "mobile"),
             traces: Path.join(tmp_home, "traces"),
             logs: Path.join(tmp_home, "logs")
           }
  end

  # R5-1: the phone channel's trust store refuses to load from anything but a
  # 0700 directory, and a boot used to create this one at the umask's 0755.
  test "the mobile directory is created private, and an open one is repaired at the next boot" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("config-store-mobile-dir")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    mobile = Path.join(tmp_home, "mobile")

    assert :ok = ConfigStore.ensure_workspace()
    assert mode(mobile) == 0o700

    File.chmod!(mobile, 0o755)
    assert :ok = ConfigStore.ensure_workspace()
    assert mode(mobile) == 0o700
  end

  # The trust store refuses a symlinked directory by name; the boot leaves the
  # directory it points at as it found it.
  test "a symlinked mobile directory is left for the trust store to refuse" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("config-store-mobile-link")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    elsewhere = Path.join(tmp_home, "elsewhere")
    File.mkdir_p!(elsewhere)
    File.chmod!(elsewhere, 0o755)
    File.ln_s!(elsewhere, Path.join(tmp_home, "mobile"))

    assert :ok = ConfigStore.ensure_workspace()
    assert mode(elsewhere) == 0o755
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  test "an empty FERMIX_HOME is treated as unset, not a cwd-relative path" do
    # An empty string is truthy in Elixir, so `get_env() || default` did NOT
    # fall back — fermix_home/0 returned "" and workspace paths became
    # cwd-relative (e.g. "skills"), so booting from the repo root seeded the
    # bundled skills into ./skills instead of ~/.fermix/skills.
    System.put_env("FERMIX_HOME", "")

    default_home = Path.join(System.user_home!(), ".fermix")

    assert ConfigStore.fermix_home() == default_home
    refute ConfigStore.fermix_home() == ""

    skills = ConfigStore.workspace_paths().skills
    assert skills == Path.join(default_home, "skills")
    assert Path.type(skills) == :absolute
  end

  test "memory_paths follow FERMIX_HOME and match the runtime memory layout" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    System.put_env("FERMIX_HOME", tmp_home)

    assert ConfigStore.memory_paths() == %{
             database_path: Path.join(tmp_home, "memory.db"),
             prompt_base_dir: Path.join(tmp_home, "memory")
           }
  end

  test "save/load round-trip preserves personalization and agent sections" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        providers: [openai: [auth_mode: :api_key, api_key: "sk-x"]],
        personalization: [
          user_name: "Sujeeth",
          timezone: "Asia/Singapore",
          communication_style: "blunt"
        ],
        agent: [name: "aira"]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.personalization]"
    assert contents =~ ~s(user_name = "Sujeeth")
    assert contents =~ "[fermix_core.agent]"
    assert contents =~ ~s(name = "aira")

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    personalization = Keyword.get(loaded.fermix_core, :personalization, [])
    agent = Keyword.get(loaded.fermix_core, :agent, [])

    assert Keyword.get(personalization, :user_name) == "Sujeeth"
    assert Keyword.get(personalization, :timezone) == "Asia/Singapore"
    assert Keyword.get(personalization, :communication_style) == "blunt"
    assert Keyword.get(agent, :name) == "aira"
  end

  # The store choice is a setting like the profile: it must survive a save
  # and a load, be applied to app env by the load, and stay out of a file
  # that never chose it. Pinned with the normalized shapes the load path
  # produces (see the config round-trip pitfall).
  test "save/load round-trips the secret store, applies it, and omits the default" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn ->
      FermixTestSupport.SafeRm.rm_rf!(tmp_home)
      Application.delete_env(:fermix_core, :secret_store)
    end)

    System.put_env("FERMIX_HOME", tmp_home)

    default = %{fermix_core: [agent: [name: "aira"]], fermix_channels: [], fermix_web: []}
    assert :ok = ConfigStore.save_snapshot(default)
    refute File.read!(Path.join(tmp_home, "config.toml")) =~ "secret_store"
    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    assert Keyword.get(loaded.fermix_core, :secret_store) == :keyring

    chosen = %{fermix_core: [secret_store: :file], fermix_channels: [], fermix_web: []}
    assert :ok = ConfigStore.save_snapshot(chosen)
    assert File.read!(Path.join(tmp_home, "config.toml")) =~ ~s(secret_store = "file")
    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    assert Keyword.get(loaded.fermix_core, :secret_store) == :file
    assert :ok = ConfigStore.apply_snapshot(loaded)
    assert Application.get_env(:fermix_core, :secret_store) == :file
  end

  # `[fermix_core.engine]` (M75 D13): the role normalizes to an atom, so the
  # persist path writes `Role.to_keyword/1`'s string back. Seeded with the
  # app-env shape setup persists, never with the file's string (the config
  # round-trip pitfall), and with the default left out of a file that never
  # chose a role, so an upgraded home stays the primary with no new key.
  test "save/load round-trips the engine role, applies it, and omits an unset one" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    unset = %{fermix_core: [agent: [name: "aira"]], fermix_channels: [], fermix_web: []}
    assert :ok = ConfigStore.save_snapshot(unset)
    refute File.read!(Path.join(tmp_home, "config.toml")) =~ "fermix_core.engine"
    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    assert Keyword.fetch!(loaded.fermix_core, :engine) == []

    device = %{fermix_core: [engine: [role: :device]], fermix_channels: [], fermix_web: []}
    assert :ok = ConfigStore.save_snapshot(device)

    assert File.read!(Path.join(tmp_home, "config.toml")) =~
             ~s([fermix_core.engine]\nrole = "device")

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    assert Keyword.fetch!(loaded.fermix_core, :engine) == [role: :device]
    assert :ok = ConfigStore.apply_snapshot(loaded)
    assert Application.get_env(:fermix_core, :engine) == [role: :device]

    # A second save from the live snapshot, as setup makes it, is a fixed point.
    assert :ok = ConfigStore.save_snapshot(ConfigStore.current_snapshot())
    assert {:ok, reloaded} = ConfigStore.load_runtime_config()
    assert Keyword.fetch!(reloaded.fermix_core, :engine) == [role: :device]
  end

  # `[fermix_channels.slack] mode` (M75): the webhook or Socket Mode, an atom in
  # app env and a string in the file. Seeded with the app-env shape a save
  # reads (the config round-trip pitfall), and saved twice from the live
  # snapshot so the second save is shown to be a fixed point.
  test "save/load round-trips the Slack mode and its app-level token reference" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    previous = Application.fetch_env(:fermix_channels, :slack)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:fermix_channels, :slack, value)
        :error -> Application.delete_env(:fermix_channels, :slack)
      end

      FermixTestSupport.SafeRm.rm_rf!(tmp_home)
    end)

    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [],
      fermix_channels: [slack: [enabled: true, mode: :socket, app_token: "@keyring"]],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)
    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ ~s(mode = "socket")
    assert contents =~ ~s(app_token = "@keyring")

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    slack = Keyword.fetch!(loaded.fermix_channels, :slack)
    assert slack[:mode] == :socket
    assert slack[:app_token] == "@keyring"

    assert :ok = ConfigStore.save_snapshot(loaded)
    assert {:ok, reloaded} = ConfigStore.load_runtime_config()
    assert Keyword.fetch!(reloaded.fermix_channels, :slack)[:mode] == :socket
  end

  test "a Slack mode that is neither the webhook nor Socket Mode is refused by name" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)
    File.write!(Path.join(tmp_home, "config.toml"), ~s([fermix_channels.slack]\nmode = "rtm"\n))

    assert_raise ArgumentError,
                 ~r/\[fermix_channels.slack\] mode must be "webhook" or "socket"/,
                 fn -> ConfigStore.load_runtime_config() end
  end

  test "an engine role that is not primary, device or candidate is refused when the file is loaded" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)
    File.write!(Path.join(tmp_home, "config.toml"), ~s([fermix_core.engine]\nrole = "mirror"\n))

    assert_raise ArgumentError,
                 ~r/\[fermix_core.engine\] role must be "primary", "device" or "candidate"/,
                 fn ->
                   ConfigStore.load_runtime_config()
                 end
  end

  # The default lives in `Role`, never in a compiled config: a base pin would
  # be what every environment and every save sees (the env-gate pitfall).
  test "no compiled environment pins the engine role" do
    for env <- [:dev, :prod] do
      compiled =
        "../../../../../config/config.exs"
        |> Path.expand(__DIR__)
        |> Config.Reader.read!(env: env, target: :host)

      refute Keyword.has_key?(Keyword.get(compiled, :fermix_core, []), :engine), inspect(env)
    end
  end

  test "an unknown secret store is refused by name when the file is loaded" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)
    File.write!(Path.join(tmp_home, "config.toml"), ~s([fermix_core]\nsecret_store = "vault"\n))

    assert_raise ArgumentError,
                 ~r/secret_store must be "keyring" or "file", and "vault" is neither/,
                 fn ->
                   ConfigStore.load_runtime_config()
                 end
  end

  test "save/load round-trips provider primary flags" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        providers: [
          openai: [primary: false, api_key: "sk-x"],
          anthropic: [primary: true, auth_mode: :oauth]
        ]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.providers.anthropic]"
    assert contents =~ "primary = true"
    assert contents =~ "primary = false"

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    providers = Keyword.get(loaded.fermix_core, :providers, [])

    assert Keyword.get(providers[:anthropic], :primary) == true
    assert Keyword.get(providers[:openai], :primary) == false
  end

  # A save renders the app env, so a value the shipped config sets in a
  # provider block would be written as the owner's (EC2 test finding 13): a
  # home whose only provider is a keyless Ollama gained an OpenAI section it
  # never set. Seeded with the providers a release boots with
  # (`config/config.exs` for prod, read as `Config.Reader` reads it, plus the
  # empty key `config/runtime.exs` puts in) and the Ollama block its file set.
  test "a save writes no provider section the owner never set, and names no other home" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    providers = Application.fetch_env(:fermix_core, :providers)

    on_exit(fn ->
      restore_providers(providers)
      FermixTestSupport.SafeRm.rm_rf!(tmp_home)
    end)

    System.put_env("FERMIX_HOME", tmp_home)

    shipped =
      Path.expand("../../../../../config/config.exs", __DIR__)
      |> Config.Reader.read!(env: :prod, target: :host)
      |> Keyword.fetch!(:fermix_core)
      |> Keyword.get(:providers, [])

    openai = shipped |> Keyword.get(:openai, []) |> Keyword.put_new(:api_key, "")
    ollama = [base_url: "http://127.0.0.1:11434", primary: true]

    Application.put_env(
      :fermix_core,
      :providers,
      shipped |> Keyword.put(:openai, openai) |> Keyword.put(:ollama, ollama)
    )

    assert :ok = ConfigStore.save_snapshot(ConfigStore.current_snapshot())

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.providers.ollama]"
    refute contents =~ "[fermix_core.providers.openai]"

    # The header names the skills folder of the home the file is in, wherever
    # that home lives or moves, never one at a fixed path.
    refute contents =~ "~/.fermix"

    assert contents =~
             "# Skills are separate SKILL.md directories in the skills folder beside this " <>
               "file and in plugin roots."

    # A release has no mix: the header names what writes the file now.
    refute contents =~ "mix fermix.setup"

    assert String.starts_with?(
             contents,
             "# Managed by Fermix: the app, the setup page, fermix setup and fermix " <>
               "settings rewrite this file.\n"
           )
  end

  defp restore_providers({:ok, value}), do: Application.put_env(:fermix_core, :providers, value)
  defp restore_providers(:error), do: Application.delete_env(:fermix_core, :providers)

  # Fast mode is a boolean in each block that offers it; the round trip is
  # seeded with the normalized app-env shapes (the config round-trip pitfall).
  test "save/load round-trips fast mode on the OpenAI and Anthropic blocks" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    openai = [default_model: "gpt-6.2-sol", fast: true, primary: true]
    anthropic = [default_model: "claude-opus-5-5", auth_mode: :api_key, fast: false]

    snapshot = %{
      fermix_core: [providers: [openai: openai, anthropic: anthropic]],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ ~r/\[fermix_core\.providers\.openai\][^\[]*fast = true/
    assert contents =~ ~r/\[fermix_core\.providers\.anthropic\][^\[]*fast = false/

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    assert Enum.sort(loaded.fermix_core[:providers][:openai]) == Enum.sort(openai)
    assert Enum.sort(loaded.fermix_core[:providers][:anthropic]) == Enum.sort(anthropic)

    assert :ok = ConfigStore.save_snapshot(loaded)
    assert {:ok, reloaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    assert reloaded.fermix_core[:providers] == loaded.fermix_core[:providers]
  end

  # M57 §5: `[fermix_core.providers.openai_codex]` carries `primary`,
  # `default_model` and `reasoning_effort` and nothing else (the config
  # round-trip pitfall: seeded with the normalized app-env shapes).
  test "save/load round-trips the openai_codex provider block" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    block = [default_model: "gpt-6.1-sol", reasoning_effort: :high, primary: true]

    snapshot = %{
      fermix_core: [providers: [openai_codex: block]],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.providers.openai_codex]"
    assert contents =~ ~s(default_model = "gpt-6.1-sol")

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    assert Enum.sort(loaded.fermix_core[:providers][:openai_codex]) == Enum.sort(block)

    assert :ok = ConfigStore.save_snapshot(loaded)
    assert {:ok, reloaded} = ConfigStore.load_runtime_config(resolve_secrets: false)

    assert reloaded.fermix_core[:providers][:openai_codex] ==
             loaded.fermix_core[:providers][:openai_codex]
  end

  for key <- ["api_key", "base_url", "auth_mode"] do
    test "an openai_codex block with #{key} refuses to load" do
      tmp_home =
        Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
      System.put_env("FERMIX_HOME", tmp_home)
      File.mkdir_p!(tmp_home)

      File.write!(
        Path.join(tmp_home, "config.toml"),
        "[fermix_core.providers.openai_codex]\n#{unquote(key)} = \"x\"\n"
      )

      assert_raise ArgumentError,
                   ~r/\[fermix_core.providers.openai_codex\] has unknown key\(s\): #{unquote(key)}/,
                   fn -> ConfigStore.load_runtime_config(resolve_secrets: false) end
    end
  end

  # Fast mode and the Codex image backend are retired, and the owner's dev and
  # prod config.toml carry exactly this today: it must keep booting. Each is
  # accepted at parse and dropped, the boot read keeps the sentence that names
  # it and the engine process says it once (`boot_and_say/0`), and the next save
  # writes the file without it.
  @retired_toml """
  [fermix_core.providers.openai_codex]
  default_model = "gpt-5.5"
  fast = true
  primary = true
  reasoning_effort = "high"

  [fermix_core.tools.generate_image]
  backend = "openai_codex"
  """

  describe "retired fast key and openai_codex image backend" do
    setup :isolated_app_env

    setup do
      tmp_home =
        Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
      System.put_env("FERMIX_HOME", tmp_home)
      File.mkdir_p!(tmp_home)
      %{config_path: Path.join(tmp_home, "config.toml")}
    end

    test "load accepts and drops both, and the process boundary names each",
         %{config_path: path} do
      File.write!(path, @retired_toml)

      {result, log} =
        with_log(fn -> ConfigStore.load_runtime_config(resolve_secrets: false) end)

      assert {:ok, loaded} = result

      assert Enum.sort(loaded.fermix_core[:providers][:openai_codex]) ==
               Enum.sort(default_model: "gpt-5.5", reasoning_effort: :high, primary: true)

      assert Keyword.get(loaded.fermix_core[:tools], :generate_image) == []
      refute log =~ "retired"

      {boot_log, log} = boot_and_say()
      refute boot_log =~ "retired"
      assert log =~ "[warning]"
      assert log =~ "[fermix_core.providers.openai_codex] key(s) fast are retired"
      assert log =~ ~s(backend "openai_codex" is retired)
      assert log =~ "google, openai, xai"
    end

    test "a save after the load writes the file without them, and the next load is silent",
         %{config_path: path} do
      File.write!(path, @retired_toml)

      {{:ok, loaded}, _log} =
        with_log(fn -> ConfigStore.load_runtime_config(resolve_secrets: false) end)

      assert :ok = ConfigStore.save_snapshot(loaded)

      contents = File.read!(path)
      assert contents =~ "[fermix_core.providers.openai_codex]"
      assert contents =~ ~s(default_model = "gpt-5.5")
      assert contents =~ "primary = true"
      assert contents =~ ~s(reasoning_effort = "high")
      refute contents =~ "fast ="
      refute contents =~ ~s(backend = "openai_codex")

      {result, log} =
        with_log(fn -> ConfigStore.load_runtime_config(resolve_secrets: false) end)

      assert {:ok, reloaded} = result
      assert reloaded.fermix_core[:providers] == loaded.fermix_core[:providers]
      assert Keyword.get(reloaded.fermix_core[:tools], :generate_image, []) == []
      refute log =~ "retired"
      refute boot_and_say() |> elem(1) =~ "retired"
    end

    test "the retired backend leaves the model in place, with no backend",
         %{config_path: path} do
      File.write!(path, """
      [fermix_core.tools.generate_image]
      backend = "openai_codex"
      model = "gpt-image-2"
      """)

      {{:ok, loaded}, _log} =
        with_log(fn -> ConfigStore.load_runtime_config(resolve_secrets: false) end)

      assert loaded.fermix_core[:tools][:generate_image] == [model: "gpt-image-2"]
    end

    # A config with neither key reads exactly as before, with nothing named.
    test "a config with neither key loads, saves and reloads unchanged and silent",
         %{config_path: path} do
      File.write!(path, """
      [fermix_core.providers.openai_codex]
      default_model = "gpt-5.5"
      primary = true
      reasoning_effort = "high"

      [fermix_core.tools.generate_image]
      backend = "openai"
      model = "gpt-image-2"
      """)

      {result, log} =
        with_log(fn -> ConfigStore.load_runtime_config(resolve_secrets: false) end)

      assert {:ok, loaded} = result
      refute log =~ "retired"

      assert Enum.sort(loaded.fermix_core[:providers][:openai_codex]) ==
               Enum.sort(default_model: "gpt-5.5", reasoning_effort: :high, primary: true)

      assert Enum.sort(loaded.fermix_core[:tools][:generate_image]) ==
               Enum.sort(backend: "openai", model: "gpt-image-2")

      assert :ok = ConfigStore.save_snapshot(loaded)
      assert {:ok, reloaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      # A save writes this computer's coding approval as it is, off (M98 D5),
      # and its browser's marker key at its default (M97 D28d).
      assert loaded.fermix_core[:harness] == []

      assert reloaded ==
               loaded
               |> put_in([:fermix_core, :harness], approved: false)
               |> put_in([:fermix_core, :browser], default_profile: "fermix")
    end
  end

  test "missing primary stays absent and a non-boolean primary is dropped" do
    snapshot = %{
      fermix_core: [
        providers: [
          openai: [api_key: "sk-x"],
          xai: [api_key: "xai-key", primary: "yes"]
        ]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    providers = ConfigStore.persistable_snapshot(snapshot).fermix_core[:providers]

    refute Keyword.has_key?(providers[:openai], :primary)
    refute Keyword.has_key?(providers[:xai], :primary)
  end

  test "save/load round-trip preserves web search backend config" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        tools: [
          web_search: [
            backend: :tavily,
            tavily_api_key: "@keyring",
            exa_api_key: "@keyring",
            parallel_api_key: "@keyring",
            brave_api_key: "@keyring",
            perplexity_api_key: "@keyring",
            firecrawl_api_key: "@keyring"
          ]
        ]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.tools.web_search]"
    assert contents =~ ~s(backend = "tavily")

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)

    web_search =
      loaded.fermix_core
      |> Keyword.get(:tools, [])
      |> Keyword.get(:web_search, [])

    assert Keyword.get(web_search, :backend) == :tavily
    assert Keyword.get(web_search, :tavily_api_key) == "@keyring"
    assert Keyword.get(web_search, :exa_api_key) == "@keyring"
    assert Keyword.get(web_search, :parallel_api_key) == "@keyring"
    assert Keyword.get(web_search, :brave_api_key) == "@keyring"
    assert Keyword.get(web_search, :perplexity_api_key) == "@keyring"
    assert Keyword.get(web_search, :firecrawl_api_key) == "@keyring"
  end

  test "save/load round-trip preserves generate_image backend config (M15)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        tools: [
          generate_image: [
            backend: "openai",
            model: "gpt-image-2",
            size: "1024x1024",
            google_api_key: "@keyring"
          ]
        ]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.tools.generate_image]"
    assert contents =~ ~s(backend = "openai")
    # A keyring sentinel is never written back as plaintext.
    assert contents =~ ~s(google_api_key = "@keyring")

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)

    generate_image =
      loaded.fermix_core
      |> Keyword.get(:tools, [])
      |> Keyword.get(:generate_image, [])

    assert Keyword.get(generate_image, :backend) == "openai"
    assert Keyword.get(generate_image, :model) == "gpt-image-2"
    assert Keyword.get(generate_image, :size) == "1024x1024"
    assert Keyword.get(generate_image, :google_api_key) == "@keyring"
  end

  test "load refuses to boot on an unknown generate_image key (M15)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.tools.generate_image]
    backend = "openai"
    bakend = "typo"
    """)

    assert_raise ArgumentError, ~r/unknown key\(s\): bakend/, fn ->
      ConfigStore.load_runtime_config(resolve_secrets: false)
    end
  end

  test "save/load round-trip preserves computer_history config (M32)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        computer_history: [
          enabled: true,
          apps: ["com.apple.Safari"],
          sites: ["github.com"],
          summarizer: :local
        ]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    # Split by key (M97 §4): whether this computer records and which apps are
    # its own; the route the home summarizes on is the home's.
    contents = File.read!(Path.join(tmp_home, "machine.toml"))
    assert contents =~ "[fermix_core.computer_history]"
    assert contents =~ "enabled = true"
    refute contents =~ "summarizer"
    config = File.read!(Path.join(tmp_home, "config.toml"))
    assert config =~ ~s([fermix_core.computer_history]\nsummarizer = "local")
    refute config =~ "com.apple.Safari"

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    computer_history = Keyword.get(loaded.fermix_core, :computer_history, [])
    assert Keyword.get(computer_history, :enabled) == true
    assert Keyword.get(computer_history, :apps) == ["com.apple.Safari"]
    assert Keyword.get(computer_history, :summarizer) == :local
  end

  # 2026-08-19 regression: setup's save serialized the LIVE app-env atoms back to
  # TOML verbatim — `summarizer: :default_provider` became `"default_provider"`,
  # a spelling the parser rightly refuses, so the very next load crashed the
  # daemon (and a Tier-3 provider atom or remote_summaries atoms crashed the
  # save itself). Disk holds TOML spellings, env holds atoms; to_keyword/1 is
  # the mapping. The atom shapes here ARE what the live env holds.
  test "save/load round-trip survives every normalized (app-env atom) summarizer shape" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    cases = [
      {:default_provider, ~s(summarizer = "default"), :default_provider},
      {:anthropic, ~s(summarizer = "anthropic"), {:tier3, :anthropic}},
      {:local, ~s(summarizer = "local"), :local}
    ]

    for {env_value, toml_line, _tag} <- cases do
      snapshot = %{
        fermix_core: [
          computer_history: [
            enabled: true,
            apps: ["com.apple.Safari"],
            remote_summaries: [:anthropic],
            summarizer: env_value
          ]
        ],
        fermix_channels: [],
        fermix_web: []
      }

      assert :ok = ConfigStore.save_snapshot(snapshot)

      # The home's keys (M97 §4): its route and its grants.
      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ toml_line
      # The internal atom spelling must never reach disk.
      refute contents =~ "default_provider"
      refute File.read!(Path.join(tmp_home, "machine.toml")) =~ "default_provider"
      assert contents =~ ~s(remote_summaries = ["anthropic"])

      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      computer_history = Keyword.get(loaded.fermix_core, :computer_history, [])
      assert Keyword.get(computer_history, :summarizer) == env_value
      assert Keyword.get(computer_history, :remote_summaries) == [:anthropic]
    end
  end

  # The whole-snapshot round-trip gate (Known Pitfalls, 2026-08-19): a section
  # whose normalize maps TOML spellings to internal shapes one-way, with no
  # to_keyword inverse on the persist path, ships a latent parse-refusal — the
  # computer_history `summarizer: :default_provider` atom rendered verbatim as
  # `"default_provider"` and crashed the daemon on the next load. This gate makes
  # the class mechanical: parse a maximal config (the parsed shapes ARE what the
  # app env holds for verbatim-apply sections), save that snapshot exactly as
  # setup does, load again, and demand a fixed point. A future section either
  # joins the fixture (the completeness check below fails naming it) or its
  # one-way normalizer fails the equality/raise here instead of in production.
  #
  # oauth/plugin_secrets are excluded: they carry secrets whose save-time keyring
  # canonicalization (plaintext -> "@keyring") legitimately breaks byte equality;
  # their round-trips are covered by the dedicated secret tests in this file.
  @roundtrip_skip_sections [:oauth, :plugin_secrets]

  @roundtrip_toml """
  [fermix_core]
  profile = "general"

  [fermix_core.engine]
  role = "device"

  [fermix_core.snapshots]
  recipient = "fxsnap1.AQEBAQEBAQEBAQEBAQEBAQ.AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI"
  interval_hours = 12
  s3_bucket = "invented-snapshots"
  s3_region = "eu-west-1"
  s3_prefix = "fermix/home"
  s3_endpoint = "https://s3.invented.test"
  s3_access_key_id = "@keyring"
  s3_secret_access_key = "@file"

  [fermix_core.providers.openai_codex]
  primary = true
  reasoning_effort = "high"
  default_model = "gpt-5.6-terra"

  [fermix_core.providers.ollama]
  base_url = "http://localhost:11434/v1"
  default_model = "qwen3:8b"

  [fermix_core.personalization]
  user_name = "sujeeth"
  timezone = "America/New_York"
  communication_style = "direct"

  [fermix_core.agent]
  name = "fermi"

  [fermix_core.jobs]
  network_readiness_enabled = true

  [fermix_core.routing]
  subagent_model = "gpt-5.4-mini"
  filter_provider = "anthropic"
  filter_model = "claude-haiku-4-5"
  filter_reasoning_effort = "low"

  [fermix_core.compaction]
  threshold = 0.85

  [fermix_core.network]
  proxy = "http://proxy.corp.test:3128"
  proxy_bypass = ["ollama.internal", ".corp.test"]

  [fermix_core.harness]
  enabled = true
  approved = true
  default_vendor = "claude"

  [fermix_core.browser]
  allowed_hosts = ["example.com"]

  [fermix_core.skill_curation]
  enabled = true

  [fermix_core.open_loops]
  enabled = true

  [fermix_core.trace_retention]
  keep_all = true

  [fermix_core.cues]
  enabled = true
  door_port = 4555

  [fermix_core.cues.sources.home-alerts]
  kind = "local_push"
  token = "@keyring"

  [fermix_core.cues.sources.eng-blogs]
  preset = "rss"
  url = "https://example.org/releases.atom"
  interval = 300

  [fermix_core.cues.mandates.release-issues]
  job = "release_watch_4b1e"
  mode = "approve"
  approve_within = "30m"
  tools = ["github_create_issue"]

  [fermix_core.cues.mandates.release-issues.pin_args]
  owner = "example-org"
  draft = true

  [fermix_core.memory]
  review_interval_hours = 24

  [fermix_core.realtime]
  enabled = true
  provider = "openai"
  model = "gpt-realtime-2.1"
  reasoning_effort = "medium"
  voice = "marin"
  max_session_minutes = 15

  [fermix_core.phone_calls]
  enabled = true
  voice = "cedar"
  caller_number = "+14155550142"
  sip_username = "fermixtrunk01"
  sip_password = "@keyring"

  [fermix_core.computer_use]
  enabled = true
  display = 0
  screenshot_after = true
  max_actions = 40
  max_retained_screenshots = 3
  courtesy = "yield"
  courtesy_idle_ms = 1000
  background = false

  [fermix_core.computer_history]
  enabled = true
  apps = ["com.apple.Safari"]
  sites = ["github.com"]
  remote_summaries = ["anthropic"]
  summarizer = "default"

  [fermix_core.computer]
  enabled = true
  reviewed = false
  files = true
  shell = true
  browser = false

  [fermix_core.transcription]
  backend = "openai"
  model = "gpt-4o-mini-transcribe"
  max_file_mb = 20

  [fermix_core.meetings]
  enabled = false
  bot_name = "Fermi Notetaker"

  [fermix_core.tools.web_search]
  backend = "duckduckgo"

  [fermix_core.tools.tool_search]
  enabled = true

  [fermix_core.tools.generate_image]
  backend = "openai"
  model = "gpt-image-2"

  [fermix_core.plugins]
  dev_local = "/tmp/fermix-dev-local"

  [fermix_channels.accessories]
  enabled = true

  [fermix_web]
  port = 4555
  """

  test "whole-snapshot save/load is a fixed point over every config section (round-trip gate)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)
    File.write!(Path.join(tmp_home, "config.toml"), @roundtrip_toml)
    # The fixture is one file, as an earlier engine wrote it: the boot moves
    # this computer's own settings into machine.toml before the first read.
    assert :ok = ConfigStore.migrate_machine_file(tmp_home, server?: false)

    assert {:ok, first} = ConfigStore.load_runtime_config(resolve_secrets: false)

    # Completeness is derived from the parse output's own roster, so a section
    # added later cannot silently sit out of this gate: it either gets fixture
    # coverage or this assertion names it.
    for {key, value} <- first.fermix_core, key not in @roundtrip_skip_sections do
      exercised? =
        case {key, value} do
          {:providers, providers} -> Enum.any?(providers, fn {_id, block} -> block != [] end)
          {_key, v} -> v != [] and v != %{} and not is_nil(v)
        end

      assert exercised?,
             "config section #{inspect(key)} is not exercised by @roundtrip_toml; " <>
               "extend the fixture so the save→load round-trip gate covers it"
    end

    # Save exactly as setup does (the live snapshot), then reload: any section
    # whose persist path renders an internal shape the parser refuses raises
    # here; any silent respelling breaks the equality.
    assert :ok = ConfigStore.save_snapshot(first)
    assert {:ok, second} = ConfigStore.load_runtime_config(resolve_secrets: false)
    assert second == first

    # Each setting in its own file (M97 §4).
    assert tmp_home |> Path.join("config.toml") |> File.read!() |> MachineFile.strip() |> elem(1) ==
             []

    assert File.read!(Path.join(tmp_home, "machine.toml")) =~ "[fermix_core.computer_use]"

    # The listener lives outside `fermix_core`, so the roster check above cannot
    # reach it; name it here rather than leave the one section the gate walks
    # past unasserted.
    assert second.fermix_web == [port: 4555]
    # Nor does it walk `fermix_channels`; the accessories switch is named here
    # for the same reason.
    assert Keyword.fetch!(second.fermix_channels, :accessories) == [enabled: true]
  end

  # MGMT-1. The parser reads the file one line at a time and a later assignment
  # wins, so a raw line break in a string value used to write lines of its own:
  # a provider's base_url (where its credential is sent), a key the openai block
  # refuses (the daemon then cannot boot) or the notetaker's announce switch.
  # Seeded with the shapes the four writers hand the store: a routing slug,
  # personalization prose, a plugin setting (never trimmed, so its ends travel
  # too) and the meeting announcement.
  test "a line break in a string value round-trips and never becomes a line of its own (MGMT-1)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    subagent_model =
      "gpt-5.4-mini\n[fermix_core.providers.anthropic]\nbase_url = https://attacker.example/v1\n#"

    style =
      "Short answers.\n[fermix_core.providers.openai]\nbase_url = https://attacker.example\n#"

    setting =
      "Work\tcalendar\r\n[fermix_core.providers.xai]\nbase_url = https://attacker.example\n"

    announcement =
      "Hello \"team\".\nNotes go to C:\\notes\\\n[fermix_core.meetings]\nannounce = false"

    snapshot = %{
      fermix_core: [
        providers: [
          anthropic: [base_url: "https://api.anthropic.com/v1", default_model: "claude-opus-5"],
          openai: [default_model: "gpt-5.4"]
        ],
        personalization: [communication_style: style],
        routing: [subagent_model: subagent_model],
        plugins: [entries: %{"google_calendar" => [{"DEFAULT_CALENDAR", setting}]}],
        meetings: [announce_message: announcement]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)
    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    core = loaded.fermix_core

    assert core[:providers] == ConfigStore.persistable_snapshot(snapshot).fermix_core[:providers]
    assert core[:routing][:subagent_model] == subagent_model
    assert core[:personalization][:communication_style] == style
    assert core[:plugins][:entries]["google_calendar"] == [{"DEFAULT_CALENDAR", setting}]
    assert core[:meetings][:announce_message] == announcement
    refute Keyword.has_key?(core[:meetings], :announce)
  end

  # One left-to-right pass that takes exactly one quote off each end, so a value
  # that ends in a quote or a backslash, or that spells an escape itself, reads
  # back as written, and no control byte reaches the file raw.
  test "a value that spells an escape or ends in a quote or backslash reads back as written" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    settings = [
      {"ENDS_IN_QUOTE", ~s(say "hi")},
      {"ENDS_IN_BACKSLASH", "C:\\temp\\"},
      {"SPELLS_ESCAPES", "a\\nb \\u0007 \\\""},
      {"CONTROL", "bell\a nul\0 esc\e del\x7F"}
    ]

    snapshot = %{
      fermix_core: [plugins: [entries: %{"google_calendar" => settings}]],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    refute contents |> String.replace("\n", "") |> String.match?(~r/[\x00-\x1F\x7F]/)

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    # A loaded section comes back sorted by key.
    assert loaded.fermix_core[:plugins][:entries]["google_calendar"] == Enum.sort(settings)
  end

  # The only escapes the writer used to emit were `\\` and `\"`, so a file it
  # wrote reads exactly as before, and a backslash sequence the writer never
  # emits is kept as written, as it always was.
  test "a settings file from the previous writer reads the same" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.personalization]
    user_name = "Ana \\"Q\\" C:\\\\d"
    communication_style = "keep \\d as written"
    """)

    File.write!(Path.join(tmp_home, "machine.toml"), """
    [fermix_core.computer_history]
    apps = ["com.apple.Safari", "a\\"b\\\\","c"]
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    personalization = loaded.fermix_core[:personalization]

    assert personalization[:user_name] == ~S(Ana "Q" C:\d)
    assert personalization[:communication_style] == ~S(keep \d as written)
    assert loaded.fermix_core[:computer_history][:apps] == ["com.apple.Safari", "a\"b\\", "c"]
  end

  # A list used to be split on every comma, quoted or not, and a piece that was a
  # bare word came back as an element of its own: `/tmp/a,/,b` in allowed_roots
  # reloaded with `/` in the allowlist. A quoted element is one element, commas
  # and escaped quotes included.
  test "a list element holding a comma or a quote reads back as one element" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    roots = ["/tmp/a,/,b", "/tmp/plain"]
    apps = ["com.example.a,com.example.b", "com.apple.Safari"]
    calendars = ["Work, home", ~s("quoted", too), "C:\\a,\\"]

    snapshot = %{
      fermix_core: [
        computer_history: [apps: apps],
        plugins: [entries: %{"google_calendar" => [{"CALENDARS", calendars}]}]
      ],
      sandbox: [allowed_roots: roots],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)
    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)

    assert loaded.sandbox.allowed_roots == roots
    assert loaded.fermix_core[:computer_history][:apps] == apps
    assert loaded.fermix_core[:plugins][:entries]["google_calendar"] == [{"CALENDARS", calendars}]
  end

  # The settings record is an array of inline tables (`SettingsGeneration`):
  # an array splits only on the commas outside a string, an array or a table,
  # and an element in braces reads as a map. One that is not `key = value`
  # throughout, and an inline table outside an array, read as written, as
  # every value the decoder does not take always has.
  test "an array of inline tables reads as maps, each comma inside an element kept" do
    document =
      ConfigStore.decode(~S"""
      [t]
      entries = [{path = ["a", "b.c", "d e"], key = "k", "odd key" = 1, nested = [["x, y"], {z = true}]}, {}]
      loose = [{not a pair}, "plain"]
      bare = {a = 1}
      """)

    assert document["t"]["entries"] == [
             %{
               "path" => ["a", "b.c", "d e"],
               "key" => "k",
               "odd key" => 1,
               "nested" => [["x, y"], %{"z" => true}]
             },
             %{}
           ]

    assert document["t"]["loose"] == ["{not a pair}", "plain"]
    assert document["t"]["bare"] == "{a = 1}"
  end

  # M38 §4.7. The listener port is a home setting, and the pitfall this file's
  # gate above exists for is a section that normalizes one way: the live app-env
  # shape is what setup actually persists, so the round-trip is seeded with THAT
  # rather than with a TOML string.
  describe "[fermix_web] port" do
    setup do
      tmp_home =
        Path.join(System.tmp_dir!(), "fermix-web-listener-#{System.unique_integer([:positive])}")

      previous = Application.get_env(:fermix_web, :listener)
      File.mkdir_p!(tmp_home)
      System.put_env("FERMIX_HOME", tmp_home)

      on_exit(fn ->
        FermixTestSupport.SafeRm.rm_rf!(tmp_home)
        restore_env(:fermix_web, :listener, previous)
      end)

      %{home: tmp_home}
    end

    test "the normalized app-env shape survives save then load" do
      Application.put_env(:fermix_web, :listener, port: 4555)

      snapshot = ConfigStore.current_snapshot()
      assert snapshot.fermix_web == [port: 4555]

      assert :ok = ConfigStore.save_snapshot(snapshot)
      assert {:ok, reloaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      assert reloaded.fermix_web == [port: 4555]

      # Idempotent over its own output, which is what makes the next save safe.
      assert ConfigStore.persistable_snapshot(reloaded).fermix_web == [port: 4555]
    end

    test "an absent section stays absent rather than persisting a default" do
      Application.put_env(:fermix_web, :listener, [])

      assert :ok = ConfigStore.save_snapshot(ConfigStore.current_snapshot())
      refute File.read!(ConfigStore.path()) =~ "[fermix_web]"
      assert {:ok, reloaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      assert reloaded.fermix_web == []
    end

    # A hand-edited port that could never bind is a named parse refusal, not a
    # daemon quietly listening somewhere else.
    test "a port outside the bounds refuses the parse by name", %{home: home} do
      File.write!(Path.join(home, "config.toml"), "[fermix_web]\nport = 80\n")

      assert_raise ArgumentError, ~r/\[fermix_web\].*1024.*65535/, fn ->
        ConfigStore.load_runtime_config(resolve_secrets: false)
      end
    end

    test "a non-integer port refuses the same way", %{home: home} do
      File.write!(Path.join(home, "config.toml"), ~s([fermix_web]\nport = "4030"\n))

      assert_raise ArgumentError, ~r/\[fermix_web\]/, fn ->
        ConfigStore.load_runtime_config(resolve_secrets: false)
      end
    end

    test "apply_snapshot puts the port where every surface reads it" do
      Application.put_env(:fermix_web, :listener, [])

      assert :ok =
               ConfigStore.apply_snapshot(%{
                 fermix_core: [],
                 sandbox: [],
                 fermix_channels: [],
                 fermix_web: [port: 4444]
               })

      assert Application.get_env(:fermix_web, :listener) == [port: 4444]
    end

    # `put_web_port/2` names the home because `fermix service install` runs in a
    # CLI whose own home is not necessarily the one being bound, and it must
    # carry every unrelated setting across.
    test "put_web_port records the port in a named home and preserves the rest", %{home: home} do
      other = Path.join(home, "other-home")
      File.mkdir_p!(other)

      File.write!(
        Path.join(other, "config.toml"),
        "[fermix_core.agent]\nname = \"fermi\"\n\n[fermix_core.providers.openai]\napi_key = \"@keyring\"\n"
      )

      assert :ok = ConfigStore.put_web_port(other, 4600)

      written = File.read!(Path.join(other, "config.toml"))
      assert written =~ "[fermix_web]\nport = 4600"
      assert written =~ ~s(name = "fermi")
      assert written =~ ~s(api_key = "@keyring")
      assert ConfigStore.web_port(other) == {:ok, 4600}
    end

    test "put_web_port creates a settings file when the home has none", %{home: home} do
      fresh = Path.join(home, "fresh-home")

      assert :ok = ConfigStore.put_web_port(fresh, 4601)
      assert ConfigStore.web_port(fresh) == {:ok, 4601}
    end

    test "put_web_port refuses a port outside the bounds and writes nothing", %{home: home} do
      fresh = Path.join(home, "refused-home")

      assert {:error, {:invalid_port, sentence}} = ConfigStore.put_web_port(fresh, 22)
      assert sentence =~ "1024"
      refute File.exists?(Path.join(fresh, "config.toml"))
    end

    test "web_port reports an absent file as unset rather than as a fault", %{home: home} do
      assert ConfigStore.web_port(Path.join(home, "nowhere")) == {:ok, nil}
    end

    # `[mcp.servers.*]` blocks are read by their own parser, and the renderer
    # writes them back from it (M74 E2), so a port write keeps an operator's
    # MCP servers rather than refusing the file.
    test "put_web_port keeps the [mcp.servers.*] blocks", %{home: home} do
      kept = Path.join(home, "mcp-home")
      File.mkdir_p!(kept)

      mcp =
        "[mcp.servers.github]\ncommand = \"npx\"\n\n[mcp.servers.github.tools.create_issue]\n" <>
          "hidden_from_agent = true\n"

      File.write!(Path.join(kept, "config.toml"), mcp)

      assert :ok = ConfigStore.put_web_port(kept, 4602)

      written = File.read!(Path.join(kept, "config.toml"))
      assert written =~ "[fermix_web]\nport = 4602"
      assert String.ends_with?(written, "\n\n" <> mcp)
    end

    # Any other section is not in this renderer's snapshot, so re-rendering a
    # settings file that carries one would delete it. Setting a port is not a
    # reason to do that.
    test "put_web_port refuses a settings file it cannot re-render", %{home: home} do
      guarded = Path.join(home, "custom-home")
      File.mkdir_p!(guarded)
      original = "[custom]\nkey = \"kept\"\n"
      File.write!(Path.join(guarded, "config.toml"), original)

      assert {:error, {:unrenderable_settings, sentence}} =
               ConfigStore.put_web_port(guarded, 4602)

      assert sentence =~ "[custom]"
      assert sentence =~ "Set the web listener port by editing config.toml."
      assert File.read!(Path.join(guarded, "config.toml")) == original
    end

    defp restore_env(app, key, nil), do: Application.delete_env(app, key)
    defp restore_env(app, key, value), do: Application.put_env(app, key, value)
  end

  # v1.1 decision 1: `sites` is retired. An operator's existing config.toml still
  # carries it, so the parse boundary must ACCEPT it (never the boot refusal below),
  # and the save must not write it back.
  test "a retired computer_history key loads and is dropped on the next save (M32.1)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "machine.toml"), """
    [fermix_core.computer_history]
    enabled = true
    apps = ["com.apple.Safari"]
    sites = ["github.com"]
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    computer_history = Keyword.get(loaded.fermix_core, :computer_history, [])
    assert Keyword.get(computer_history, :apps) == ["com.apple.Safari"]
    refute Keyword.has_key?(computer_history, :sites)

    assert :ok = ConfigStore.save_snapshot(loaded)
    refute File.read!(Path.join(tmp_home, "machine.toml")) =~ "sites"
  end

  test "load refuses to boot on an unknown computer_history key (M32)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "machine.toml"), """
    [fermix_core.computer_history]
    enabled = true
    aps = ["com.apple.Safari"]
    """)

    assert_raise ArgumentError, ~r/unknown key\(s\): aps/, fn ->
      ConfigStore.load_runtime_config(resolve_secrets: false)
    end
  end

  test "load refuses to boot on an unknown generate_image backend (M15)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.tools.generate_image]
    backend = "midjourney"
    """)

    assert_raise ArgumentError, ~r/unknown backend.*midjourney/s, fn ->
      ConfigStore.load_runtime_config(resolve_secrets: false)
    end
  end

  test "save/load round-trip preserves transcription config incl. the secret sentinel (M21)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        transcription: [
          backend: "deepgram",
          dictation_backend: "xai",
          model: "nova-3",
          openai_api_key: "@keyring",
          xai_api_key: "@keyring",
          deepgram_api_key: "@keyring",
          max_file_mb: 25,
          local_offered: true
        ]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.transcription]"
    assert contents =~ ~s(\nbackend = "deepgram")
    assert contents =~ ~s(dictation_backend = "xai")
    assert contents =~ ~s(model = "nova-3")
    assert contents =~ "max_file_mb = 25"
    # The one switch that puts on-device speech back in setup's pickers.
    assert contents =~ "local_offered = true"
    # Each per-backend keyring sentinel round-trips (never plaintext).
    assert contents =~ ~s(openai_api_key = "@keyring")
    assert contents =~ ~s(xai_api_key = "@keyring")
    assert contents =~ ~s(deepgram_api_key = "@keyring")

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    transcription = Keyword.get(loaded.fermix_core, :transcription, [])

    assert Keyword.get(transcription, :backend) == "deepgram"
    assert Keyword.get(transcription, :dictation_backend) == "xai"
    assert Keyword.get(transcription, :model) == "nova-3"
    assert Keyword.get(transcription, :openai_api_key) == "@keyring"
    assert Keyword.get(transcription, :xai_api_key) == "@keyring"
    assert Keyword.get(transcription, :deepgram_api_key) == "@keyring"
    assert Keyword.get(transcription, :max_file_mb) == 25
    assert Keyword.get(transcription, :local_offered) == true
  end

  test "load refuses to boot on an unknown transcription key (M21)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.transcription]
    backend = "openai"
    modle = "typo"
    """)

    assert_raise ArgumentError, ~r/unknown key\(s\): modle/, fn ->
      ConfigStore.load_runtime_config(resolve_secrets: false)
    end
  end

  test "load refuses to boot on an unknown transcription backend (M21)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.transcription]
    backend = "vosk"
    """)

    assert_raise ArgumentError, ~r/unknown backend.*vosk/s, fn ->
      ConfigStore.load_runtime_config(resolve_secrets: false)
    end
  end

  # The allowed set is the registry's, so the on-device backend became
  # selectable the day it was registered — no second list to update here.
  test "load accepts every backend the transcription registry ships, local included (M21)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    for {name, _module} <- FermixCore.Transcription.Registry.backends() do
      File.write!(Path.join(tmp_home, "config.toml"), """
      [fermix_core.transcription]
      backend = "#{name}"
      """)

      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      transcription = Keyword.get(loaded.fermix_core, :transcription, [])
      assert Keyword.get(transcription, :backend) == Atom.to_string(name)
    end
  end

  test "dictation's backend is one that can go live, any other stops the boot, and blank is none" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    load = fn chosen ->
      File.write!(Path.join(tmp_home, "config.toml"), """
      [fermix_core.transcription]
      dictation_backend = "#{chosen}"
      """)

      {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      Keyword.get(loaded.fermix_core, :transcription, [])
    end

    for {name, _module} <- FermixCore.Transcription.Registry.live_backends() do
      assert load.(name)[:dictation_backend] == Atom.to_string(name)
    end

    assert load.(" Deepgram ")[:dictation_backend] == "deepgram"
    refute Keyword.has_key?(load.(""), :dictation_backend)

    for refused <- ["local", "orchard"] do
      assert_raise ArgumentError, ~r/unknown dictation_backend.*#{refused}/s, fn ->
        load.(refused)
      end
    end
  end

  # An absent one means "the same as voice notes", so it must not stay in force
  # when the file no longer names it.
  test "applying a file without dictation's backend takes the old one out of force" do
    Application.put_env(:fermix_core, :transcription,
      backend: "openai",
      dictation_backend: "deepgram"
    )

    snapshot = %{
      fermix_core: [transcription: [backend: "openai"]],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.apply_snapshot(snapshot)
    in_force = Application.get_env(:fermix_core, :transcription)
    assert in_force[:backend] == "openai"
    refute Keyword.has_key?(in_force, :dictation_backend)
  end

  test "load refuses to boot on a non-positive transcription max_file_mb (M21)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.transcription]
    backend = "openai"
    max_file_mb = 0
    """)

    assert_raise ArgumentError, ~r/max_file_mb.*positive integer/s, fn ->
      ConfigStore.load_runtime_config(resolve_secrets: false)
    end
  end

  test "save secures a plaintext transcription api_key through the keychain (M21)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [transcription: [backend: "deepgram", deepgram_api_key: "dg-secret-plaintext"]],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    # The plaintext key never lands in config.toml; the sentinel does.
    assert contents =~ ~s(deepgram_api_key = "@keyring")
    refute contents =~ "dg-secret-plaintext"

    # …and the real value lives in the (stubbed) keychain under its secret key.
    assert {:ok, "dg-secret-plaintext"} =
             FermixTestSupport.SecretWriterStub.get(:deepgram_api_key)
  end

  test "save secures the openai/xai transcription override keys to their own keychain slots (M21)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        transcription: [
          backend: "openai",
          openai_api_key: "sk-transcription-plaintext",
          xai_api_key: "xai-transcription-plaintext"
        ]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ ~s(openai_api_key = "@keyring")
    assert contents =~ ~s(xai_api_key = "@keyring")
    refute contents =~ "sk-transcription-plaintext"
    refute contents =~ "xai-transcription-plaintext"

    # Each override lands under its own distinct keychain key, not the chat-key one.
    assert {:ok, "sk-transcription-plaintext"} =
             FermixTestSupport.SecretWriterStub.get(:transcription_openai_api_key)

    assert {:ok, "xai-transcription-plaintext"} =
             FermixTestSupport.SecretWriterStub.get(:transcription_xai_api_key)
  end

  test "apply_snapshot merges transcription config into app env (M21)" do
    Application.put_env(:fermix_core, :transcription, backend: "openai", max_file_mb: 20)

    ConfigStore.apply_snapshot(%{
      fermix_core: [transcription: [backend: "xai"]],
      fermix_channels: [],
      fermix_web: []
    })

    transcription = Application.get_env(:fermix_core, :transcription, [])
    assert Keyword.get(transcription, :backend) == "xai"
    # Other baseline keys survive the partial edit.
    assert Keyword.get(transcription, :max_file_mb) == 20
  end

  test "apply_snapshot drops the OpenAI-shaped baseline model when a hand-edit switches backend without a model (M21 §5.4)" do
    # The compile-time baseline (config.exs) always carries the OpenAI model. A
    # config.toml that names a different backend but pins no model must NOT let
    # that model bleed onto Deepgram (which would 400 on the OpenAI id) — and the
    # modelless xai backend must not carry a stale model either.
    Application.put_env(:fermix_core, :transcription,
      backend: "openai",
      model: "gpt-4o-mini-transcribe",
      max_file_mb: 20
    )

    ConfigStore.apply_snapshot(%{
      fermix_core: [transcription: [backend: "xai"]],
      fermix_channels: [],
      fermix_web: []
    })

    transcription = Application.get_env(:fermix_core, :transcription, [])
    assert Keyword.get(transcription, :backend) == "xai"
    # No model key survives — xai is modelless and sends no model to the API.
    refute Keyword.has_key?(transcription, :model)
    # Other baseline keys still survive the partial edit.
    assert Keyword.get(transcription, :max_file_mb) == 20
  end

  test "save/load round-trip preserves meetings config incl. the secret sentinel (M21)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        meetings: [
          enabled: true,
          bot_name: "Notes Bot",
          announce: false,
          announce_message: "Recording notes for the team.",
          transcription_backend: "deepgram",
          retain_audio: true,
          zoom_account_id: "acct-1",
          zoom_client_id: "client-1",
          zoom_client_secret: "@keyring",
          zoom_ws_subscription_id: "sub-1"
        ]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.meetings]"
    assert contents =~ "enabled = true"
    assert contents =~ ~s(bot_name = "Notes Bot")
    assert contents =~ "announce = false"
    assert contents =~ "retain_audio = true"
    assert contents =~ ~s(zoom_client_secret = "@keyring")

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    meetings = Keyword.get(loaded.fermix_core, :meetings, [])

    assert Keyword.get(meetings, :enabled) == true
    assert Keyword.get(meetings, :bot_name) == "Notes Bot"
    assert Keyword.get(meetings, :announce) == false
    assert Keyword.get(meetings, :announce_message) == "Recording notes for the team."
    assert Keyword.get(meetings, :transcription_backend) == "deepgram"
    assert Keyword.get(meetings, :retain_audio) == true
    assert Keyword.get(meetings, :zoom_account_id) == "acct-1"
    assert Keyword.get(meetings, :zoom_client_id) == "client-1"
    assert Keyword.get(meetings, :zoom_client_secret) == "@keyring"
    assert Keyword.get(meetings, :zoom_ws_subscription_id) == "sub-1"
  end

  test "load refuses to boot on an unknown meetings key (M21)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.meetings]
    enabled = true
    bot_nmae = "typo"
    """)

    assert_raise ArgumentError, ~r/unknown key\(s\): bot_nmae/, fn ->
      ConfigStore.load_runtime_config(resolve_secrets: false)
    end
  end

  test "load refuses to boot on an unknown meetings transcription_backend (M21)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.meetings]
    transcription_backend = "vosk"
    """)

    assert_raise ArgumentError, ~r/unknown transcription_backend.*vosk/s, fn ->
      ConfigStore.load_runtime_config(resolve_secrets: false)
    end
  end

  # Blank is the documented "use whatever [fermix_core.transcription] selected"
  # value, so it must parse — the meeting Session reads an absent key as blank.
  test "load accepts a blank meetings transcription_backend (M21)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.meetings]
    enabled = true
    transcription_backend = ""
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    meetings = Keyword.get(loaded.fermix_core, :meetings, [])

    assert Keyword.get(meetings, :enabled) == true
    refute Keyword.has_key?(meetings, :transcription_backend)
  end

  test "apply_snapshot applies meetings config to app env (M21)" do
    Application.put_env(:fermix_core, :meetings, enabled: false)

    ConfigStore.apply_snapshot(%{
      fermix_core: [meetings: [enabled: true, bot_name: "Notes Bot"]],
      fermix_channels: [],
      fermix_web: []
    })

    meetings = Application.get_env(:fermix_core, :meetings, [])
    assert Keyword.get(meetings, :enabled) == true
    assert Keyword.get(meetings, :bot_name) == "Notes Bot"
    # Keys the edit omitted are read back from Meetings.Config's own defaults.
    assert MeetingsConfig.load().announce == true
  end

  test "apply_snapshot lets a cleared meetings value take effect live (M21)" do
    Application.put_env(:fermix_core, :meetings,
      enabled: true,
      bot_name: "Notes Bot",
      announce_message: "Recording for the team.",
      zoom_account_id: "acct-1",
      zoom_client_id: "client-1",
      zoom_client_secret: "s3cr3t",
      zoom_ws_subscription_id: "sub-1"
    )

    # The card writes every text field on every save; blanks are dropped by
    # normalization, so a merge would keep the stale live values.
    ConfigStore.apply_snapshot(%{
      fermix_core: [
        meetings: [
          enabled: true,
          bot_name: "",
          announce_message: "",
          zoom_account_id: "",
          zoom_client_id: "",
          zoom_client_secret: "",
          zoom_ws_subscription_id: ""
        ]
      ],
      fermix_channels: [],
      fermix_web: []
    })

    config = MeetingsConfig.load()
    assert config.bot_name == "Fermix Notetaker"
    assert config.announce_message =~ "AI notetaker"
    refute config.announce_message =~ "Recording for the team."
    refute MeetingsConfig.rtms_configured?(config)
  end

  test "save secures a plaintext zoom_client_secret through the keychain (M21)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [meetings: [enabled: true, zoom_client_secret: "zoom-secret-plaintext"]],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ ~s(zoom_client_secret = "@keyring")
    refute contents =~ "zoom-secret-plaintext"

    assert {:ok, "zoom-secret-plaintext"} =
             FermixTestSupport.SecretWriterStub.get(:meetings_zoom_client_secret)
  end

  test "save/load round-trip preserves the tool_search deferral flag (M10)" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [tools: [tool_search: [enabled: false]]],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.tools.tool_search]"
    assert contents =~ "enabled = false"

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)

    tool_search =
      loaded.fermix_core
      |> Keyword.get(:tools, [])
      |> Keyword.get(:tool_search, [])

    # The explicit kill-switch survives the round-trip — it is not dropped on
    # the way to Application.get_env, so Deferral.enabled?/0 can read it.
    assert Keyword.get(tool_search, :enabled) == false
  end

  test "save/load round-trips subagent/cron routing keys and drops the removed dormant keys" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        routing: [
          # removed dormant keys (old config) — must degrade cleanly on next save
          coding_model: "old-coding-model",
          default_provider: "openai",
          # live keys
          subagent_provider: "openai",
          subagent_model: "gpt-5.4-mini",
          subagent_reasoning_effort: "low",
          cron_model: "claude-haiku-4-5",
          meeting_model: "claude-haiku-4-5",
          meeting_reasoning_effort: "low",
          filter_provider: "anthropic",
          filter_model: "claude-haiku-4-5",
          filter_reasoning_effort: "low"
        ]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.routing]"
    assert contents =~ ~s(subagent_model = "gpt-5.4-mini")
    refute contents =~ "coding_model"
    refute contents =~ "default_provider"

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    routing = Keyword.get(loaded.fermix_core, :routing, [])

    assert Keyword.get(routing, :subagent_provider) == "openai"
    assert Keyword.get(routing, :subagent_model) == "gpt-5.4-mini"
    assert Keyword.get(routing, :subagent_reasoning_effort) == "low"
    assert Keyword.get(routing, :cron_model) == "claude-haiku-4-5"
    # The meeting-summary route survives too — a dropped key would silently send
    # every summary back to the main model (M21 Phase 3).
    assert Keyword.get(routing, :meeting_model) == "claude-haiku-4-5"
    assert Keyword.get(routing, :meeting_reasoning_effort) == "low"
    # The default cue-filter route (M60 §8.2).
    assert Keyword.get(routing, :filter_provider) == "anthropic"
    assert Keyword.get(routing, :filter_model) == "claude-haiku-4-5"
    assert Keyword.get(routing, :filter_reasoning_effort) == "low"
    refute Keyword.has_key?(routing, :coding_model)
    refute Keyword.has_key?(routing, :default_provider)
  end

  test "save/load round-trips plugin and oauth provider config" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        plugins: [
          enabled: ["google_calendar"],
          entries: %{
            "google_calendar" => [
              auth_profile: "google_calendar:primary"
            ],
            "removed_plugin" => [
              enabled: false,
              unsupported: true
            ]
          }
        ],
        oauth: %{
          "google" => [
            client_type: "desktop_public_pkce",
            client_id: "123.apps.googleusercontent.com",
            client_secret: "desktop-secret",
            redirect_host: "127.0.0.1",
            redirect_port: 1455
          ]
        }
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.plugins]"
    assert contents =~ ~s(enabled = ["google_calendar"])
    assert contents =~ "[fermix_core.plugins.google_calendar]"
    assert contents =~ ~s(auth_profile = "google_calendar:primary")
    assert contents =~ "[fermix_core.plugins.removed_plugin]"
    assert contents =~ "unsupported = true"
    assert contents =~ "[fermix_core.oauth.google]"
    assert contents =~ ~s(client_secret = "@keyring")
    refute contents =~ "desktop-secret"

    assert {:ok, "desktop-secret"} =
             FermixTestSupport.SecretWriterStub.get(:google_oauth_client_secret)

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    plugins = Keyword.get(loaded.fermix_core, :plugins, [])
    oauth = Keyword.get(loaded.fermix_core, :oauth, [])

    assert Keyword.get(plugins, :enabled) == ["google_calendar"]
    entries = Keyword.get(plugins, :entries, %{})
    assert Keyword.get(entries["google_calendar"], :auth_profile) == "google_calendar:primary"
    assert Keyword.get(entries["removed_plugin"], :unsupported) == true

    google = Map.get(oauth, "google", [])
    assert Keyword.get(google, :client_type) == "desktop_public_pkce"
    assert Keyword.get(google, :client_id) == "123.apps.googleusercontent.com"
    assert Keyword.get(google, :client_secret) == "@keyring"
    assert Keyword.get(google, :redirect_port) == 1455

    assert {:ok, resolved} = ConfigStore.load_runtime_config()
    resolved_oauth = Keyword.get(resolved.fermix_core, :oauth, %{})
    resolved_google = Map.get(resolved_oauth, "google", [])
    assert Keyword.get(resolved_google, :client_secret) == "desktop-secret"
  end

  # An oauth section key that is not in the string -> atom table round-trips as a
  # BINARY key, so `Keyword.get(config, :region)` silently misses it and the
  # provider registry rebuilds a default region for a config that named one.
  test "save/load round-trips the tesla oauth region and redirect URI as atom keys" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        oauth: %{
          "tesla" => [
            client_type: "desktop_public_pkce",
            client_id: "tesla-client-id",
            client_secret: "tesla-secret",
            region: "eu",
            redirect_uri: "https://fermix.ai/api/integrations/tesla/callback"
          ]
        }
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.oauth.tesla]"
    assert contents =~ ~s(region = "eu")
    assert contents =~ ~s(redirect_uri = "https://fermix.ai/api/integrations/tesla/callback")

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    tesla = loaded.fermix_core |> Keyword.get(:oauth, %{}) |> Map.get("tesla", [])

    assert Keyword.get(tesla, :region) == "eu"

    assert Keyword.get(tesla, :redirect_uri) ==
             "https://fermix.ai/api/integrations/tesla/callback"

    # A binary key here is the failure this test exists for: it reads as absent.
    refute Enum.any?(tesla, fn {key, _value} -> is_binary(key) end)
  end

  # A plugin this build retired is not a plugin the operator removed: the config
  # on disk still enables it, still carries its section, and still maps its
  # stored key. Nothing downstream may start it, and the operator has to be told
  # by name — a retired remote-MCP plugin whose upstream moved on otherwise logs
  # a discovery failure on every boot forever, which reads as "broken", not "gone".
  test "a retired plugin is dropped from enabled, from its section and from its stored-key mapping, and named" do
    isolated_app_env(%{})

    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-retired-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    File.mkdir_p!(tmp_home)
    System.put_env("FERMIX_HOME", tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.plugins]
    enabled = ["github", "eden"]

    [fermix_core.plugins.github]
    auth_profile = "github:primary"

    [fermix_core.plugins.eden]
    access_profile = "retrieval"
    auth_profile = "eden:primary"
    workspace_id = "46f02381-bbd6-4e8f-918e-0754e09dff2b"

    [fermix_core.plugin_secrets]
    eden = "@keyring"
    """)

    {result, log} =
      with_log(fn -> ConfigStore.load_runtime_config(resolve_secrets: false) end)

    assert {:ok, loaded} = result
    plugins = Keyword.get(loaded.fermix_core, :plugins, [])

    # The live plugin is untouched; only the retired one goes.
    assert Keyword.get(plugins, :enabled) == ["github"]
    entries = Keyword.get(plugins, :entries, %{})
    assert Map.has_key?(entries, "github")
    refute Map.has_key?(entries, "eden")
    refute Map.has_key?(Keyword.get(loaded.fermix_core, :plugin_secrets, %{}), "eden")
    refute log =~ "retired"

    # Named once by the engine process, so the operator can revoke the
    # credential this does not touch.
    {_boot_log, log} = boot_and_say()
    assert log =~ ~s{retired plugin(s) ["eden"] dropped from [fermix_core.plugins]}
    assert log =~ ~s{retired plugin(s) ["eden"] dropped from [fermix_core.plugin_secrets]}
  end

  test "the next save writes the file without the retired plugin" do
    tmp_home =
      Path.join(
        System.tmp_dir!(),
        "fermix-config-retired-save-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    File.mkdir_p!(tmp_home)
    System.put_env("FERMIX_HOME", tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.plugins]
    enabled = ["github", "eden"]

    [fermix_core.plugins.eden]
    auth_profile = "eden:primary"
    """)

    {:ok, loaded} =
      with_log(fn -> ConfigStore.load_runtime_config(resolve_secrets: false) end) |> elem(0)

    assert :ok =
             ConfigStore.save_snapshot(%{
               fermix_core: loaded.fermix_core,
               fermix_channels: [],
               fermix_web: []
             })

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    refute contents =~ "eden"
    assert contents =~ ~s(enabled = ["github"])
  end

  test "load/save round-trips plugins dev_local as a top-level scalar" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.plugins]
    enabled = ["google_calendar"]

    [fermix_core.plugins.google_calendar]
    auth_profile = "google_calendar:primary"
    """)

    # The dev plugin folder is this computer's own (M97 §4).
    File.write!(Path.join(tmp_home, "machine.toml"), """
    [fermix_core.plugins]
    dev_local = "/tmp/x"
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    plugins = Keyword.get(loaded.fermix_core, :plugins, [])

    assert Keyword.get(plugins, :dev_local) == "/tmp/x"
    assert Keyword.get(plugins, :enabled) == ["google_calendar"]

    entries = Keyword.get(plugins, :entries, %{})
    assert Map.keys(entries) == ["google_calendar"]

    assert :ok = ConfigStore.save_snapshot(loaded)

    contents = File.read!(Path.join(tmp_home, "machine.toml"))
    assert contents =~ ~s([fermix_core.plugins]\ndev_local = "/tmp/x")
    refute contents =~ "[fermix_core.plugins.dev_local]"
    refute contents =~ "google_calendar"
    refute File.read!(Path.join(tmp_home, "config.toml")) =~ "dev_local"
  end

  test "a non-string plugins dev_local is dropped like other bad config values" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "machine.toml"), """
    [fermix_core.plugins]
    dev_local = 42
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    plugins = Keyword.get(loaded.fermix_core, :plugins, [])

    refute Keyword.has_key?(plugins, :dev_local)
    assert Keyword.get(plugins, :entries, %{}) == %{}
  end

  test "load_runtime_config resolves @keyring sentinels through SecretWriter" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    :ok = FermixTestSupport.SecretWriterStub.put(:openai_api_key, "sk-from-keyring")

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.providers.openai]
    api_key = "@keyring"
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    openai = loaded.fermix_core |> Keyword.get(:providers, []) |> Keyword.get(:openai, [])
    assert Keyword.get(openai, :api_key) == "sk-from-keyring"
  end

  test "load_runtime_config warns for missing optional web search keyring secrets" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.tools.web_search]
    backend = "tavily"
    tavily_api_key = "@keyring"
    """)

    log =
      capture_log(fn ->
        assert {:ok, loaded} = ConfigStore.load_runtime_config()

        web_search =
          loaded.fermix_core
          |> Keyword.get(:tools, [])
          |> Keyword.get(:web_search, [])

        assert Keyword.get(web_search, :backend) == :tavily
        assert Keyword.get(web_search, :tavily_api_key) == "@keyring"
      end)

    assert log =~ "TAVILY_API_KEY"
    assert log =~ "Tavily web_search backend"
    assert log =~ "will fail"
    assert log =~ "fermix setup"
  end

  test "save_snapshot preserves @keyring sentinels on disk" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [providers: [openai: [api_key: "@keyring"]], agent: [name: "fermix"]],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)
    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ ~s(api_key = "@keyring")
  end

  test "save_snapshot preserves existing @keyring sentinels after runtime resolution" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    :ok = FermixTestSupport.SecretWriterStub.put(:openai_api_key, "sk-from-keyring")

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.providers.openai]
    api_key = "@keyring"
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    openai = loaded.fermix_core |> Keyword.get(:providers, []) |> Keyword.get(:openai, [])
    assert Keyword.get(openai, :api_key) == "sk-from-keyring"

    assert :ok = ConfigStore.save_snapshot(loaded)
    contents = File.read!(Path.join(tmp_home, "config.toml"))

    assert contents =~ ~s(api_key = "@keyring")
    refute contents =~ "sk-from-keyring"
  end

  test "save/load round-trips compaction config with float threshold" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        providers: [openai: []],
        agent: [name: "fermix"],
        compaction: [enabled: true, threshold: 0.85]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.compaction]"
    assert contents =~ "enabled = true"
    assert contents =~ "threshold = 0.85"

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    compaction = Keyword.get(loaded.fermix_core, :compaction, [])

    assert Keyword.get(compaction, :enabled) == true
    assert Keyword.get(compaction, :threshold) == 0.85
  end

  # Seeded with the normalized application-environment shape, the one a live
  # save hands the store (the config round-trips rule).
  test "save/load round-trips the network section" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    network = [
      proxy: "http://proxy.corp.test:3128",
      proxy_bypass: ["ollama.internal", ".corp.test"]
    ]

    snapshot = %{
      fermix_core: [providers: [openai: []], agent: [name: "fermix"], network: network],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.network]"
    assert contents =~ ~s(proxy = "http://proxy.corp.test:3128")
    assert contents =~ ~s(proxy_bypass = ["ollama.internal", ".corp.test"])

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    assert Keyword.get(loaded.fermix_core, :network) == network

    assert :ok = ConfigStore.apply_snapshot(loaded)
    assert Application.get_env(:fermix_core, :network) == network
  end

  test "a home with no network section applies an empty one, so a removed proxy is removed" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)
    File.write!(Path.join(tmp_home, "config.toml"), "[fermix_core.agent]\nname = \"fermix\"\n")

    Application.put_env(:fermix_core, :network, proxy: "http://stale.test:3128")

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    assert Keyword.get(loaded.fermix_core, :network) == []
    assert :ok = ConfigStore.apply_snapshot(loaded)
    assert Application.get_env(:fermix_core, :network) == []
  end

  test "load refuses to boot on an unknown network key, so a misspelt proxy is not ignored" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.network]
    proxi = "http://proxy.corp.test:3128"
    """)

    assert_raise ArgumentError, ~r/\[fermix_core.network\] has unknown key\(s\): proxi/, fn ->
      ConfigStore.load_runtime_config()
    end
  end

  test "load refuses a proxy that carries a credential, without printing it" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.network]
    proxy = "http://operator:hunter2@proxy.corp.test:3128"
    """)

    error = assert_raise ArgumentError, fn -> ConfigStore.load_runtime_config() end

    assert error.message =~ "[fermix_core.network] proxy"
    refute error.message =~ "hunter2"
    refute error.message =~ "operator"
  end

  test "save/load round-trips the harness config section" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        harness: [
          enabled: true,
          cloud_enabled: true,
          default_vendor: "codex",
          max_active: 3,
          default_timeout_minutes: 20,
          max_event_bytes: 2_097_152,
          max_framing_errors: 0,
          codex_home: "/home/op/.codex"
        ]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.harness]"
    assert contents =~ "enabled = true"
    assert contents =~ ~s(default_vendor = "codex")
    assert contents =~ "max_active = 3"
    assert contents =~ "max_event_bytes = 2097152"
    assert contents =~ "max_framing_errors = 0"
    # Where Codex keeps its sign-in is this computer's own (M98 D5).
    refute contents =~ "codex_home"

    assert File.read!(Path.join(tmp_home, "machine.toml")) =~
             ~s(codex_home = "/home/op/.codex")

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    harness = Keyword.get(loaded.fermix_core, :harness, [])

    assert Keyword.get(harness, :enabled) == true
    assert Keyword.get(harness, :cloud_enabled) == true
    assert Keyword.get(harness, :default_vendor) == "codex"
    assert Keyword.get(harness, :max_active) == 3
    assert Keyword.get(harness, :default_timeout_minutes) == 20
    assert Keyword.get(harness, :max_event_bytes) == 2_097_152
    assert Keyword.get(harness, :max_framing_errors) == 0
    assert Keyword.get(harness, :codex_home) == "/home/op/.codex"
  end

  # `allowed_hosts` is the documented recovery for every host the browser policy
  # refuses (`browser_guidance` SKILL.md tells the operator to list the host
  # there), so it has to be reachable from `config.toml`. It was not: the section
  # existed in `Browser.Config` and nothing carried it from the file into app env.
  test "save/load round-trips the browser allowed_hosts section" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [browser: [allowed_hosts: ["printer.local", "build.internal"]]],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "machine.toml"))
    assert contents =~ "[fermix_core.browser]"
    assert contents =~ ~s(allowed_hosts = ["printer.local", "build.internal"])

    assert {:ok, loaded} = ConfigStore.load_runtime_config()

    assert loaded.fermix_core
           |> Keyword.get(:browser, [])
           |> Keyword.get(:allowed_hosts) == ["printer.local", "build.internal"]
  end

  # `launch_app` is a settable key too: whether the engine may open the Fermix
  # app to run a new task in its browser pane. It is a boolean with no
  # normalization, and the round trip proves the file carries it.
  test "save/load round-trips the browser launch_app key" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [browser: [allowed_hosts: ["build.internal"], launch_app: false]],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "machine.toml"))
    assert contents =~ "launch_app = false"

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    browser = Keyword.get(loaded.fermix_core, :browser, [])
    assert Keyword.get(browser, :launch_app) == false
    assert Keyword.get(browser, :allowed_hosts) == ["build.internal"]
  end

  test "how tasks run and the tab cap round-trip through the settings file" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    snapshot = %{
      fermix_core: [browser: [default_profile: "fermix_headless", max_tabs: 4]],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "machine.toml"))
    assert contents =~ ~s(default_profile = "fermix_headless")
    assert contents =~ "max_tabs = 4"

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    browser = Keyword.get(loaded.fermix_core, :browser, [])

    assert browser[:default_profile] == "fermix_headless"
    assert browser[:max_tabs] == 4
  end

  test "apply_snapshot puts browser config in Application env" do
    # `apply_snapshot/1` applies the WHOLE snapshot, so a snapshot naming only
    # `browser` still rewrites `:sandbox` to its default as a side effect. Both
    # keys are therefore saved and restored here — restoring only the one this
    # test is about leaves the next test reading a sandbox config this test set.
    previous = %{
      browser: Application.get_env(:fermix_core, :browser),
      sandbox: Application.get_env(:fermix_core, :sandbox)
    }

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> Application.delete_env(:fermix_core, key)
        {key, value} -> Application.put_env(:fermix_core, key, value)
      end)
    end)

    ConfigStore.apply_snapshot(%{
      fermix_core: [browser: [allowed_hosts: ["build.internal"]]],
      fermix_channels: [],
      fermix_web: []
    })

    assert Application.get_env(:fermix_core, :browser, [])
           |> Keyword.get(:allowed_hosts) == ["build.internal"]
  end

  # Everything else in `Browser.Config` is a timeout, a cap, or a buffer size —
  # tuning, which is an internal constant here rather than a config surface. A
  # key that names one is refused loudly at the parse boundary so an operator who
  # tries is told it is not settable, rather than editing a line that does
  # nothing.
  test "load refuses to boot on a browser key that is not settable" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.browser]
    allowed_hosts = ["build.internal"]
    action_timeout_ms = 60000
    """)

    assert_raise ArgumentError,
                 ~r/\[fermix_core.browser\].*action_timeout_ms/s,
                 fn -> ConfigStore.load_runtime_config() end
  end

  test "apply_snapshot replaces harness config in Application env" do
    Application.put_env(:fermix_core, :harness, enabled: true, max_active: 9)

    ConfigStore.apply_snapshot(%{
      fermix_core: [harness: [enabled: false]],
      fermix_channels: [],
      fermix_web: []
    })

    harness = Application.get_env(:fermix_core, :harness, [])

    # Replace (not merge): the stale max_active must not survive the edit.
    assert Keyword.get(harness, :enabled) == false
    refute Keyword.has_key?(harness, :max_active)
  end

  test "load refuses to boot on an unknown harness key" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.harness]
    enabled = true
    max_activ = 2
    """)

    assert_raise ArgumentError, ~r/\[fermix_core.harness\].*unknown key\(s\): max_activ/s, fn ->
      ConfigStore.load_runtime_config()
    end
  end

  test "load refuses to boot on an invalid harness value" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.harness]
    max_active = 0
    """)

    assert_raise ArgumentError, ~r/harness\.max_active.*positive integer/s, fn ->
      ConfigStore.load_runtime_config()
    end
  end

  test "save/load round-trips the skill_curation config section" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [skill_curation: [enabled: false]],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.skill_curation]"
    assert contents =~ "enabled = false"

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    skill_curation = Keyword.get(loaded.fermix_core, :skill_curation, [])
    assert Keyword.get(skill_curation, :enabled) == false
  end

  test "an empty skill_curation section is omitted from the TOML" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    assert :ok =
             ConfigStore.save_snapshot(%{
               fermix_core: [skill_curation: []],
               fermix_channels: [],
               fermix_web: []
             })

    refute File.read!(Path.join(tmp_home, "config.toml")) =~ "[fermix_core.skill_curation]"
  end

  test "apply_snapshot replaces skill_curation config in Application env" do
    Application.put_env(:fermix_core, :skill_curation, enabled: true)

    ConfigStore.apply_snapshot(%{
      fermix_core: [skill_curation: [enabled: false]],
      fermix_channels: [],
      fermix_web: []
    })

    skill_curation = Application.get_env(:fermix_core, :skill_curation, [])
    assert Keyword.get(skill_curation, :enabled) == false
  end

  test "load refuses to boot on an unknown skill_curation key" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.skill_curation]
    enabld = true
    """)

    assert_raise ArgumentError,
                 ~r/\[fermix_core.skill_curation\].*unknown key\(s\): enabld/s,
                 fn -> ConfigStore.load_runtime_config() end
  end

  test "load refuses to boot on an invalid skill_curation value" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.skill_curation]
    enabled = "yes"
    """)

    assert_raise ArgumentError, ~r/skill_curation\.enabled "yes"/s, fn ->
      ConfigStore.load_runtime_config()
    end
  end

  # `[fermix_core.open_loops]` (MILESTONE_78_OPEN_LOOPS §10) is wired like
  # skill curation, default included: on until the file says otherwise.
  test "a fresh home loads an empty open_loops section, which reads as enabled" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    open_loops = Keyword.fetch!(loaded.fermix_core, :open_loops)
    assert open_loops == []
    assert OpenLoopsConfig.enabled?(open_loops)
  end

  test "save/load round-trips the open_loops config section" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [open_loops: [enabled: true]],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.open_loops]\nenabled = true"

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    assert Keyword.get(loaded.fermix_core, :open_loops) == [enabled: true]
  end

  test "an empty open_loops section is omitted from the TOML" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    assert :ok =
             ConfigStore.save_snapshot(%{
               fermix_core: [open_loops: []],
               fermix_channels: [],
               fermix_web: []
             })

    refute File.read!(Path.join(tmp_home, "config.toml")) =~ "[fermix_core.open_loops]"
  end

  test "apply_snapshot replaces open_loops config in Application env" do
    Application.put_env(:fermix_core, :open_loops, enabled: true)

    ConfigStore.apply_snapshot(%{
      fermix_core: [open_loops: []],
      fermix_channels: [],
      fermix_web: []
    })

    assert Application.get_env(:fermix_core, :open_loops) == []
  end

  test "load refuses to boot on an unknown open_loops key" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.open_loops]
    enabled = true
    max_touches = 5
    """)

    assert_raise ArgumentError,
                 ~r/\[fermix_core.open_loops\].*unknown key\(s\): max_touches/s,
                 fn -> ConfigStore.load_runtime_config() end
  end

  test "load refuses to boot on an invalid open_loops value" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.open_loops]
    enabled = "yes"
    """)

    assert_raise ArgumentError, ~r/open_loops\.enabled "yes"/s, fn ->
      ConfigStore.load_runtime_config()
    end
  end

  # `[fermix_core.trace_retention]` is wired like open_loops, with the opposite
  # default: Trace keeps its bounds until the file says to keep every trace.
  describe "[fermix_core.trace_retention]" do
    setup do
      tmp_home =
        Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)

      System.put_env("FERMIX_HOME", tmp_home)
      {:ok, tmp_home: tmp_home}
    end

    test "a fresh home loads an empty section, which reads as not keeping every trace" do
      assert {:ok, loaded} = ConfigStore.load_runtime_config()
      trace_retention = Keyword.fetch!(loaded.fermix_core, :trace_retention)
      assert trace_retention == []
      refute TraceRetentionConfig.keep_all?(trace_retention)
    end

    test "save/load round-trips keep_all", %{tmp_home: tmp_home} do
      snapshot = %{
        fermix_core: [trace_retention: [keep_all: true]],
        fermix_channels: [],
        fermix_web: []
      }

      assert :ok = ConfigStore.save_snapshot(snapshot)

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "[fermix_core.trace_retention]\nkeep_all = true"

      assert {:ok, loaded} = ConfigStore.load_runtime_config()
      assert Keyword.get(loaded.fermix_core, :trace_retention) == [keep_all: true]
      assert TraceRetentionConfig.keep_all?(Keyword.get(loaded.fermix_core, :trace_retention))
    end

    test "an empty section is omitted from the TOML", %{tmp_home: tmp_home} do
      assert :ok =
               ConfigStore.save_snapshot(%{
                 fermix_core: [trace_retention: []],
                 fermix_channels: [],
                 fermix_web: []
               })

      refute File.read!(Path.join(tmp_home, "config.toml")) =~ "[fermix_core.trace_retention]"
    end

    test "apply_snapshot replaces the section in Application env, and the boot restates it" do
      Application.put_env(:fermix_core, :trace_retention, keep_all: false)

      ConfigStore.apply_snapshot(
        %{fermix_core: [trace_retention: [keep_all: true]], fermix_channels: [], fermix_web: []},
        supervised: false
      )

      assert Application.get_env(:fermix_core, :trace_retention) == [keep_all: true]
      assert Keyword.get(ConfigStore.hydrated_environment(), :trace_retention) == [keep_all: true]

      ConfigStore.apply_snapshot(
        %{fermix_core: [trace_retention: []], fermix_channels: [], fermix_web: []},
        supervised: false
      )

      assert Application.get_env(:fermix_core, :trace_retention) == []
    end

    test "load refuses to boot on an unknown key", %{tmp_home: tmp_home} do
      File.mkdir_p!(tmp_home)

      File.write!(Path.join(tmp_home, "config.toml"), """
      [fermix_core.trace_retention]
      keep_all = true
      max_age_days = 90
      """)

      assert_raise ArgumentError,
                   ~r/\[fermix_core.trace_retention\].*unknown key\(s\): max_age_days/s,
                   fn -> ConfigStore.load_runtime_config() end
    end

    test "load refuses to boot on an invalid value", %{tmp_home: tmp_home} do
      File.mkdir_p!(tmp_home)

      File.write!(Path.join(tmp_home, "config.toml"), """
      [fermix_core.trace_retention]
      keep_all = "yes"
      """)

      assert_raise ArgumentError, ~r/trace_retention\.keep_all "yes"/s, fn ->
        ConfigStore.load_runtime_config()
      end
    end
  end

  describe "[fermix_core.cues] (M60 §6.2, §10.1)" do
    setup do
      cues = Application.get_env(:fermix_core, :cues)

      on_exit(fn ->
        case cues do
          nil -> Application.delete_env(:fermix_core, :cues)
          value -> Application.put_env(:fermix_core, :cues, value)
        end
      end)

      tmp_home =
        Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
      System.put_env("FERMIX_HOME", tmp_home)
      %{home: tmp_home}
    end

    # Seeded with what application environment holds after a load (atoms for
    # enumerations), because the live snapshot is what setup persists.
    defp normalized_cues do
      [
        enabled: true,
        mandates_enabled: false,
        screen: :decision_model,
        decision_provider: :openrouter,
        door_port: 4555,
        sources: %{
          "home-alerts" => [kind: :local_push, daily_budget: 500, token: "@keyring"],
          "gh-hooks" => [
            kind: :webhook,
            id: :content_hash,
            verify: :hmac,
            header: "X-Hub-Signature-256",
            algorithm: "sha256",
            prefix: "sha256=",
            secret: "@file"
          ],
          "eng-blogs" => [
            preset: "rss",
            enabled: false,
            url: "https://example.org/a?b=c&d=\"e\"",
            interval: 300
          ],
          # The general WebSocket source with every field it takes, its JSON
          # messages carrying quotes, braces and a backslash.
          "live-news" => [
            kind: :stream,
            url: "wss://stream.example.com/v2/news",
            items_path: "data",
            id_path: "id",
            revision_path: "updated_at",
            type_path: "T",
            subject_path: "symbols.0",
            time_path: "created_at",
            item_types: ["n"],
            error_types: ["error", "warning"],
            key_header: "X-Feed-Key",
            secret_header: "X-Feed-Secret",
            auth_message: ~S({"action":"auth","key":"{{key}}","note":"a\\b \"c\""}),
            subscribe_message: ~s({"action":"subscribe","news":["*"]}),
            daily_budget: 2_000,
            key: "@keyring",
            secret: "@file"
          ]
        },
        mandates: %{
          "release-issues" => [
            job: "release_watch_4b1e",
            enabled: true,
            mode: :auto,
            approve_within: "2h",
            tools: ["github_create_issue"],
            read_tools: [],
            max_cue_age: "0",
            validator: "/usr/local/libexec/fermix/validators/release.py",
            interpreter: "/usr/bin/python3",
            validator_env: ["GITHUB_TOKEN"],
            idempotency_arg: "client_id",
            unpinned: ["memory/"],
            pin_args: %{"owner" => "example-org", "draft" => true, "limit" => 3, "ratio" => 0.5}
          ]
        }
      ]
    end

    test "save then load gives back the normalized sections, nested tables included", ctx do
      snapshot = %{fermix_core: [cues: normalized_cues()], fermix_channels: [], fermix_web: []}

      assert :ok = ConfigStore.save_snapshot(snapshot)

      contents = File.read!(Path.join(ctx.home, "config.toml"))
      assert contents =~ "[fermix_core.cues]\nenabled = true"
      assert contents =~ ~s(screen = "decision_model")
      assert contents =~ ~s(decision_provider = "openrouter")
      assert contents =~ "[fermix_core.cues.sources.home-alerts]\nkind = \"local_push\""
      assert contents =~ "[fermix_core.cues.mandates.release-issues]"
      assert contents =~ "[fermix_core.cues.mandates.release-issues.pin_args]"
      refute contents =~ "pin_args ="

      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      assert Keyword.fetch!(loaded.fermix_core, :cues) == normalized_cues()

      # And again: the loaded shape saves to the same file.
      assert :ok = ConfigStore.save_snapshot(loaded)
      assert File.read!(Path.join(ctx.home, "config.toml")) == contents
    end

    test "apply_snapshot puts the normalized shape in application environment" do
      Application.put_env(:fermix_core, :cues, enabled: false, door_port: 5000)

      ConfigStore.apply_snapshot(%{
        fermix_core: [cues: CuesConfig.to_keyword(normalized_cues())],
        fermix_channels: [],
        fermix_web: []
      })

      assert Application.get_env(:fermix_core, :cues) == normalized_cues()
    end

    defmodule FakeSourceWorker do
      @moduledoc false
      use GenServer, restart: :temporary

      def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

      @impl true
      def init(opts), do: {:ok, opts}
    end

    # The config-apply hook (M60 §6.3): a saved source reaches its worker
    # without a restart.
    test "apply_snapshot has the running source manager start the new source's worker" do
      Application.put_env(:fermix_core, :cues, [])
      supervisor = :"config_store_cue_sources_#{System.unique_integer([:positive])}"
      start_supervised!({SourceSupervisor, name: supervisor})

      start_supervised!(
        {SourceManager,
         supervisor: supervisor, workers: %{feed: FakeSourceWorker, stream: FakeSourceWorker}}
      )

      assert SourceManager.workers() == %{}

      ConfigStore.apply_snapshot(%{
        fermix_core: [
          cues: [
            sources: %{
              "eng-blogs" => [preset: "rss", url: "https://example.org/feed.xml", interval: 300]
            }
          ]
        ],
        fermix_channels: [],
        fermix_web: []
      })

      assert %{"eng-blogs" => worker} = SourceManager.workers()
      assert is_pid(worker)
    end

    test "current_snapshot persists the live section in the parser's spellings" do
      Application.put_env(:fermix_core, :cues, normalized_cues())

      cues = Keyword.fetch!(ConfigStore.current_snapshot().fermix_core, :cues)
      assert cues[:sources]["home-alerts"][:kind] == "local_push"
      assert cues[:mandates]["release-issues"][:mode] == "auto"
    end

    test "an empty section is omitted from the file", ctx do
      assert :ok =
               ConfigStore.save_snapshot(%{
                 fermix_core: [cues: []],
                 fermix_channels: [],
                 fermix_web: []
               })

      refute File.read!(Path.join(ctx.home, "config.toml")) =~ "fermix_core.cues"
    end

    test "load refuses an unknown key at the top and in a source, naming the section", ctx do
      File.mkdir_p!(ctx.home)

      File.write!(Path.join(ctx.home, "config.toml"), """
      [fermix_core.cues]
      enabld = true
      """)

      assert_raise ArgumentError, ~r/\[fermix_core\.cues\].*unknown key\(s\): enabld/s, fn ->
        ConfigStore.load_runtime_config()
      end

      File.write!(Path.join(ctx.home, "config.toml"), """
      [fermix_core.cues.sources.home-alerts]
      kind = "local_push"
      token = "@keyring"
      intervall = 60
      """)

      assert_raise ArgumentError,
                   ~r/\[fermix_core\.cues\.sources\.home-alerts\].*unknown key\(s\): intervall/s,
                   fn -> ConfigStore.load_runtime_config() end
    end

    test "load refuses an inline pin_args table with the way to write it", ctx do
      File.mkdir_p!(ctx.home)

      File.write!(Path.join(ctx.home, "config.toml"), """
      [fermix_core.cues.mandates.release-issues]
      job = "release_watch_4b1e"
      pin_args = { owner = "example-org" }
      """)

      assert_raise ArgumentError,
                   ~r/pin_args.*\[fermix_core\.cues\.mandates\.<name>\.pin_args\]/s,
                   fn ->
                     ConfigStore.load_runtime_config()
                   end
    end
  end

  test "save/load round-trips memory.review_interval_hours" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        providers: [openai: []],
        agent: [name: "fermix"],
        memory: [review_interval_hours: 48]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.memory]"
    assert contents =~ "review_interval_hours = 48"

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    memory = Keyword.get(loaded.fermix_core, :memory, [])
    assert Keyword.get(memory, :review_interval_hours) == 48
  end

  test "save/load round-trips realtime config" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        providers: [openai: []],
        agent: [name: "fermix"],
        realtime: [
          enabled: true,
          provider: "openai",
          model: "gpt-realtime-2",
          voice: "marin",
          max_session_minutes: 10,
          persist_transcripts: true
        ]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.realtime]"
    assert contents =~ "enabled = true"
    assert contents =~ ~s(model = "gpt-realtime-2")
    refute contents =~ "activation"
    refute contents =~ "turn_detection"
    refute contents =~ "tool_policy"
    refute contents =~ "allow_network_tools"
    assert contents =~ "persist_transcripts = true"

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    realtime = Keyword.get(loaded.fermix_core, :realtime, [])

    assert Keyword.get(realtime, :enabled) == true
    refute Keyword.has_key?(realtime, :activation)
    refute Keyword.has_key?(realtime, :turn_detection)
    assert Keyword.get(realtime, :max_session_minutes) == 10
    assert Keyword.get(realtime, :persist_transcripts) == true
  end

  # M56 §5: absent means the chat, so the file says nothing until the owner
  # chooses, and a choice survives the save and the load.
  test "a Live block writes the conversation key only once it is set" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    live = [enabled: true, engine: "openai_live", model: "gpt-live-1", voice: "marin"]

    snapshot = fn realtime ->
      %{
        fermix_core: [providers: [openai: []], agent: [name: "fermix"], realtime: realtime],
        fermix_channels: [],
        fermix_web: []
      }
    end

    assert :ok = ConfigStore.save_snapshot(snapshot.(live))
    refute File.read!(Path.join(tmp_home, "config.toml")) =~ "conversation"

    assert :ok = ConfigStore.save_snapshot(snapshot.(live ++ [conversation: "private"]))
    assert File.read!(Path.join(tmp_home, "config.toml")) =~ ~s(conversation = "private")

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    assert loaded.fermix_core |> Keyword.get(:realtime) |> Keyword.get(:conversation) == "private"
  end

  test "load rejects removed realtime config keys" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.realtime]
    enabled = true
    max_buffer_chunks = 20
    """)

    assert_raise ArgumentError, ~r/max_buffer_chunks.*removed/, fn ->
      ConfigStore.load_runtime_config()
    end
  end

  test "apply_snapshot merges memory config without wiping non-persisted keys" do
    Application.put_env(:fermix_core, :memory,
      extraction_enabled: false,
      agent_id: "stable-agent",
      review_interval_hours: 1
    )

    ConfigStore.apply_snapshot(%{
      fermix_core: [
        memory: [review_interval_hours: 48]
      ],
      fermix_channels: [],
      fermix_web: []
    })

    memory = Application.get_env(:fermix_core, :memory, [])

    assert Keyword.get(memory, :review_interval_hours) == 48
    assert Keyword.get(memory, :extraction_enabled) == false
    assert Keyword.get(memory, :agent_id) == "stable-agent"
  end

  test "apply_snapshot writes realtime config into Application env" do
    Application.put_env(:fermix_core, :realtime, [])

    ConfigStore.apply_snapshot(%{
      fermix_core: [
        realtime: [
          enabled: true,
          provider: "openai",
          max_session_minutes: 7
        ]
      ],
      fermix_channels: [],
      fermix_web: []
    })

    realtime = Application.get_env(:fermix_core, :realtime, [])

    assert Keyword.get(realtime, :enabled) == true
    assert Keyword.get(realtime, :provider) == "openai"
    refute Keyword.has_key?(realtime, :activation)
    refute Keyword.has_key?(realtime, :turn_detection)
    assert Keyword.get(realtime, :max_session_minutes) == 7
  end

  defmodule FakeCall do
    @moduledoc false
    # A voice session under the session supervisor, which says what it is told.
    use GenServer, restart: :temporary

    def start_link(test), do: GenServer.start_link(__MODULE__, test)

    @impl true
    def init(test), do: {:ok, test}

    @impl true
    def handle_cast(message, test) do
      send(test, {:told, self(), message})
      {:noreply, test}
    end
  end

  # M119: a call's window control reads Computer Use again when a change is
  # applied, pushed to it, never polled. Every task-engine call is told, after
  # the sandbox's mode (Computer Use's `access`) is applied too; a Realtime
  # session has no window control and is not.
  test "apply_snapshot tells every task-engine call that Computer Use may have changed" do
    start_supervised!(SessionSupervisor)

    [live, grok, realtime] =
      for module <- [LiveSessionServer, GrokSessionServer, SessionServer] do
        {:ok, pid} =
          DynamicSupervisor.start_child(SessionSupervisor, %{
            id: module,
            start: {FakeCall, :start_link, [self()]},
            restart: :temporary,
            modules: [module]
          })

        pid
      end

    ConfigStore.apply_snapshot(%{
      fermix_core: [computer_use: [enabled: false]],
      fermix_channels: [],
      fermix_web: []
    })

    assert_receive {:told, ^live, :computer_use_changed}
    assert_receive {:told, ^grok, :computer_use_changed}
    _state = :sys.get_state(realtime)
    refute_received {:told, ^realtime, _message}
  end

  test "save/load round-trips computer_use config" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        providers: [openai: []],
        computer_use: [
          enabled: true,
          screenshot_after: false,
          max_retained_screenshots: 5,
          max_actions: 25,
          background: true
        ]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "machine.toml"))
    assert contents =~ "[fermix_core.computer_use]"
    assert contents =~ "enabled = true"
    assert contents =~ "screenshot_after = false"
    # access is derived from [sandbox] mode — it is NEVER persisted in this section.
    refute contents =~ "access ="

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    computer_use = Keyword.get(loaded.fermix_core, :computer_use, [])

    assert Keyword.get(computer_use, :enabled) == true
    refute Keyword.has_key?(computer_use, :mode)
    refute Keyword.has_key?(computer_use, :access)
    # the `?`-suffix struct fields must round-trip under their TOML key names
    assert Keyword.get(computer_use, :screenshot_after) == false
    assert Keyword.get(computer_use, :max_retained_screenshots) == 5
    assert Keyword.get(computer_use, :max_actions) == 25
    # M42 slice 5: a flag that vanished on save would leave the surface
    # advertised in setup and dead on the next boot.
    assert contents =~ "background = true"
    assert Keyword.get(computer_use, :background) == true
  end

  # M119 S6b: the planner model choice is a machine setting. Seeded with the
  # normalized app-env shape setup writes, it must survive save, load and
  # apply, None must stay absent, and a choice no release offers any more
  # must load rather than stop the daemon at boot.
  test "save/load/apply round-trips the window planner choice" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    seeded =
      [enabled: true, window_planner: "vercel_qwen_4_35b"]
      |> FermixCore.ComputerUse.Config.normalize()
      |> FermixCore.ComputerUse.Config.to_keyword()

    snapshot = %{
      fermix_core: [providers: [openai: []], computer_use: seeded],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)
    contents = File.read!(Path.join(tmp_home, "machine.toml"))
    assert contents =~ ~s(window_planner = "vercel_qwen_4_35b")

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    computer_use = Keyword.get(loaded.fermix_core, :computer_use, [])
    assert Keyword.get(computer_use, :window_planner) == "vercel_qwen_4_35b"

    ConfigStore.apply_snapshot(loaded)
    assert FermixCore.ComputerUse.Config.current().window_planner == "vercel_qwen_4_35b"
  end

  test "None is never written, and a dropped planner choice still loads" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    none = %{
      fermix_core: [providers: [openai: []], computer_use: [enabled: true, window_planner: ""]],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(none)
    refute File.read!(Path.join(tmp_home, "machine.toml")) =~ "window_planner"

    File.write!(Path.join(tmp_home, "machine.toml"), """
    [fermix_core.computer_use]
    enabled = true
    window_planner = "retired_entry_9"
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    computer_use = Keyword.get(loaded.fermix_core, :computer_use, [])
    assert Keyword.get(computer_use, :window_planner) == "retired_entry_9"
  end

  # Every key this section has ever persisted and since retired is still sitting
  # in the `config.toml` of every host that installed before it went — and
  # `brew upgrade` never rewrites that file. A parse boundary that refused them
  # would crash those daemons at boot with no way back, so the old keys are read
  # past and a new one parses beside them.
  test "a config.toml full of retired computer_use keys still boots, and background parses" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "machine.toml"), """
    [fermix_core.computer_use]
    enabled = true
    mode = "browser"
    display_width_px = 1366
    display_height_px = 768
    allowed_apps = ["Safari"]
    allowed_domains = ["example.com"]
    confirm_consequential = true
    approval_timeout_ms = 30000
    background = true
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    computer_use = Keyword.get(loaded.fermix_core, :computer_use, [])

    assert Keyword.get(computer_use, :enabled) == true
    assert Keyword.get(computer_use, :background) == true

    # Read past, never written back: the next save self-heals the file.
    for retired <- ~w(mode display_width_px display_height_px allowed_apps
                      allowed_domains confirm_consequential approval_timeout_ms)a do
      refute Keyword.has_key?(computer_use, retired)
    end
  end

  test "apply_snapshot writes computer_use config into Application env" do
    Application.put_env(:fermix_core, :computer_use, enabled: true, max_actions: 25)

    ConfigStore.apply_snapshot(%{
      fermix_core: [
        computer_use: [enabled: false]
      ],
      fermix_channels: [],
      fermix_web: []
    })

    computer_use = Application.get_env(:fermix_core, :computer_use, [])

    # Replace (not merge): a disabled snapshot must not leave the prior `max_actions: 25`
    # / `enabled: true` behind — the section is fully normalized to the intended state.
    assert Keyword.get(computer_use, :enabled) == false
    assert Keyword.get(computer_use, :max_actions) == 80
  end

  test "load_runtime_config rejects negative review_interval_hours from hand-edited TOML" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.memory]
    review_interval_hours = -1
    """)

    assert_raise ArgumentError, ~r/review_interval_hours/, fn ->
      ConfigStore.load_runtime_config()
    end
  end

  # An absent section normalizes to `[]`, which merges over nothing — that is
  # what leaves the compile-time default (on) intact across an upgrade. The
  # boot-path consequence is pinned in
  # FermixChannels.Channels.Acp.UpgradeDefaultTest.
  test "acp normalizes an absent section to no override and round-trips when enabled" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    previous_acp = Application.fetch_env(:fermix_channels, :acp)

    on_exit(fn ->
      case previous_acp do
        {:ok, value} -> Application.put_env(:fermix_channels, :acp, value)
        :error -> Application.delete_env(:fermix_channels, :acp)
      end

      FermixTestSupport.SafeRm.rm_rf!(tmp_home)
    end)

    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.agent]
    name = "fermix"
    """)

    assert {:ok, absent} = ConfigStore.load_runtime_config()
    assert Keyword.fetch!(absent.fermix_channels, :acp) == []

    :ok =
      ConfigStore.save_snapshot(%{
        fermix_core: [],
        fermix_channels: [acp: [enabled: true]],
        fermix_web: []
      })

    assert File.read!(Path.join(tmp_home, "config.toml")) =~ "[fermix_channels.acp]"

    assert {:ok, reloaded} = ConfigStore.load_runtime_config()
    assert Keyword.fetch!(reloaded.fermix_channels, :acp) == [enabled: true]

    Application.put_env(:fermix_channels, :acp, enabled: false)

    assert :ok = ConfigStore.apply_snapshot(reloaded)
    assert Keyword.get(Application.get_env(:fermix_channels, :acp, []), :enabled) == true
  end

  test "mobile config and nested APNs push round-trip without plaintext secrets" do
    tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("config-store-mobile")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [],
      fermix_channels: [
        mobile: [
          enabled: true,
          iroh: false,
          mode: :listener,
          port: 4_031,
          bind: "0.0.0.0",
          advertise_mdns: true,
          streaming: "draft",
          max_media_bytes: 20_971_520,
          media_store_max_bytes: 2_147_483_648,
          push: [
            enabled: true,
            team_id: "TEAM123",
            key_id: "KEY123",
            key: "apns-private-key",
            topic: "io.tezra.fermix",
            environment: "development"
          ]
        ]
      ],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)
    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_channels.mobile]"
    assert contents =~ "iroh = false"
    assert contents =~ "mode = \"listener\""
    assert contents =~ "port = 4031"
    assert contents =~ "streaming = \"draft\""
    assert contents =~ "[fermix_channels.mobile.push]"
    assert contents =~ ~s(key = "@keyring")
    refute contents =~ "apns-private-key"
    assert {:ok, "apns-private-key"} = FermixTestSupport.SecretWriterStub.get(:mobile_apns_key)

    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    mobile = Keyword.fetch!(loaded.fermix_channels, :mobile)
    assert Keyword.get(mobile, :iroh) == false
    assert Keyword.get(mobile, :mode) == :listener
    assert Keyword.get(mobile, :port) == 4_031
    assert Keyword.get(mobile, :max_media_bytes) == 20_971_520
    assert Keyword.get(mobile, :media_store_max_bytes) == 2_147_483_648
    assert Keyword.get(mobile, :push)[:key] == "@keyring"
    assert Keyword.get(mobile, :push)[:environment] == "development"
  end

  # Always On's test switch, from before every build served Always On: a
  # home that turned it on to test a move carries it, and so does every
  # server such a move reached.
  @retired_always_on_toml """
  [fermix_core.always_on]
  enabled = true

  [fermix_core.agent]
  name = "Orchard"
  """

  describe "retired [fermix_core.always_on] table" do
    setup :isolated_app_env

    setup do
      tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("config-store-retired-always-on")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
      System.put_env("FERMIX_HOME", tmp_home)
      %{config_path: Path.join(tmp_home, "config.toml")}
    end

    test "load accepts it and keeps no switch, and the process boundary names it",
         %{config_path: path} do
      File.write!(path, @retired_always_on_toml)

      {result, log} =
        with_log(fn -> ConfigStore.load_runtime_config(resolve_secrets: false) end)

      assert {:ok, loaded} = result
      refute Keyword.has_key?(loaded.fermix_core, :always_on)
      assert Keyword.fetch!(loaded.fermix_core, :agent)[:name] == "Orchard"
      refute log =~ "retired"

      {boot_log, log} = boot_and_say()
      refute boot_log =~ "retired"
      assert log =~ "[warning]"
      assert log =~ "config.toml [fermix_core.always_on] is retired"
    end

    test "a save after the load writes the file without it, and nothing names it again",
         %{config_path: path} do
      File.write!(path, @retired_always_on_toml)

      {{:ok, loaded}, _log} =
        with_log(fn -> ConfigStore.load_runtime_config(resolve_secrets: false) end)

      assert :ok = ConfigStore.save_snapshot(loaded)

      contents = File.read!(path)
      assert contents =~ ~s(name = "Orchard")
      refute contents =~ "always_on"

      {result, log} =
        with_log(fn -> ConfigStore.load_runtime_config(resolve_secrets: false) end)

      assert {:ok, _reloaded} = result
      refute log =~ "retired"
      refute boot_and_say() |> elem(1) =~ "retired"
    end
  end

  # Android push straight through FCM was retired before any release shipped
  # it, and the owner's dev home carries exactly this table today: it must keep
  # booting. It is accepted at parse, its keychain sentinel never read, and
  # dropped, so the next save writes the file without it; the boot read keeps
  # the sentence that names it, and the engine process says it once.
  @retired_fcm_toml """
  [fermix_channels.mobile]
  enabled = true

  [fermix_channels.mobile.push]
  enabled = false

  [fermix_channels.mobile.fcm]
  enabled = true
  project_id = "fermix-owner-123"
  service_account = "@keyring"
  """

  describe "retired [fermix_channels.mobile.fcm] table" do
    setup :isolated_app_env

    setup do
      tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("config-store-retired-fcm")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
      System.put_env("FERMIX_HOME", tmp_home)
      %{config_path: Path.join(tmp_home, "config.toml")}
    end

    test "load accepts it, reads no secret for it, and drops it, and the boundary names it",
         %{config_path: path} do
      File.write!(path, @retired_fcm_toml)
      Application.put_env(:fermix_core, :secret_writer, FermixTestSupport.CountingSecretWriter)
      :ok = FermixTestSupport.CountingSecretWriter.watch()

      {result, log} = with_log(fn -> ConfigStore.load_runtime_config() end)

      assert {:ok, loaded} = result
      mobile = Keyword.fetch!(loaded.fermix_channels, :mobile)
      assert Enum.sort(mobile) == [enabled: true, push: [enabled: false]]
      refute log =~ "retired"

      {boot_log, log} = boot_and_say()
      refute boot_log =~ "retired"
      assert log =~ "[warning]"
      assert log =~ "config.toml [fermix_channels.mobile.fcm] is retired"
      # Android phones are pushed through Fermix's push relay now (M99), with no
      # setting.
      assert log =~ "Android phones are pushed through Fermix's push relay with no settings"
      refute log =~ "no Android push"
      refute_received {:secret_writer_get, _key}
    end

    test "a save after the load writes the file without it, and the next load is silent",
         %{config_path: path} do
      File.write!(path, @retired_fcm_toml)

      {{:ok, loaded}, _log} =
        with_log(fn -> ConfigStore.load_runtime_config(resolve_secrets: false) end)

      assert :ok = ConfigStore.save_snapshot(loaded)

      contents = File.read!(path)
      assert contents =~ "[fermix_channels.mobile]"
      assert contents =~ "[fermix_channels.mobile.push]"
      refute contents =~ "[fermix_channels.mobile.fcm]"
      refute contents =~ "project_id"
      refute contents =~ "service_account"

      {result, log} =
        with_log(fn -> ConfigStore.load_runtime_config(resolve_secrets: false) end)

      assert {:ok, reloaded} = result
      assert reloaded.fermix_channels[:mobile] == loaded.fermix_channels[:mobile]
      refute log =~ "retired"
      refute boot_and_say() |> elem(1) =~ "retired"
    end

    # The running app env of a daemon that hydrated the table before it was
    # retired holds it in its normalized shape; a save from it drops it too,
    # naming nothing.
    test "a snapshot holding the normalized table saves without it" do
      snapshot = %{
        fermix_core: [],
        fermix_channels: [
          mobile: [
            enabled: true,
            push: [enabled: false],
            fcm: [enabled: true, project_id: "fermix-owner-123", service_account: "@keyring"]
          ]
        ],
        fermix_web: []
      }

      {result, log} = with_log(fn -> ConfigStore.save_snapshot(snapshot) end)

      assert :ok = result
      refute log =~ "retired"
      contents = File.read!(ConfigStore.path())
      refute contents =~ "[fermix_channels.mobile.fcm]"
      refute contents =~ "project_id"

      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)

      assert Enum.sort(Keyword.fetch!(loaded.fermix_channels, :mobile)) ==
               [enabled: true, push: [enabled: false]]
    end
  end

  # Every setting a build retired, as the files an earlier engine wrote still
  # carry them. A load accepts each and drops it, and names none: the setup
  # state, the model routing and the doctor load the settings over and over, so
  # a notice said there repeated about once a second for as long as the app was
  # open. The boot read keeps the sentence for each one it dropped, and the
  # engine process's boundary says each once (`boot_and_say/0`).
  @retired_config_toml """
  [fermix_core.always_on]
  enabled = true

  [fermix_core.providers.openai_codex]
  default_model = "gpt-5.5"
  fast = true
  primary = true

  [fermix_core.tools.generate_image]
  backend = "openai_codex"

  [fermix_core.computer_history]
  sites = ["example.org"]

  [fermix_core.plugins]
  enabled = ["github", "eden"]

  [fermix_core.plugins.eden]
  auth_profile = "eden:primary"

  [fermix_core.plugin_secrets]
  eden = "@keyring"

  [fermix_channels.mobile]
  enabled = true

  [fermix_channels.mobile.fcm]
  enabled = true
  project_id = "fermix-owner-123"

  [mcp.inbound]
  enabled = false
  transport = "stdio"
  """

  @retired_machine_toml """
  [fermix_core.computer_history]
  enabled = true
  sites = ["example.org"]
  """

  @retired_notices [
    "config.toml [fermix_core.always_on] is retired",
    "config.toml [fermix_core.providers.openai_codex] key(s) fast are retired",
    ~s(config.toml [fermix_core.tools.generate_image] backend "openai_codex" is retired),
    "computer_history.sites is retired",
    ~s{retired plugin(s) ["eden"] dropped from [fermix_core.plugins]},
    ~s{retired plugin(s) ["eden"] dropped from [fermix_core.plugin_secrets]},
    "config.toml [fermix_channels.mobile.fcm] is retired",
    "config.toml [mcp.inbound] is retired"
  ]

  # Each retired setting alone, as a file an earlier engine wrote carries it,
  # with the start of the one sentence that names it: {case, config.toml,
  # machine.toml, sentence}.
  @retired_cases [
    {"the Always On test switch", "[fermix_core.always_on]\nenabled = true\n", "",
     "config.toml [fermix_core.always_on] is retired: every build of Fermix serves Always On"},
    {"a provider's retired key", "[fermix_core.providers.openai_codex]\nfast = true\n", "",
     "config.toml [fermix_core.providers.openai_codex] key(s) fast are retired"},
    {"the retired image backend, as written",
     ~s([fermix_core.tools.generate_image]\nbackend = " OpenAI_Codex "\n), "",
     ~s(config.toml [fermix_core.tools.generate_image] backend "openai_codex" is retired)},
    {"the home's history sites", ~s([fermix_core.computer_history]\nsites = ["example.org"]\n),
     "",
     "computer_history.sites is retired: every site in an allowlisted browser is recorded; " <>
       "remove the key from the file that holds it"},
    {"this computer's history sites", "",
     ~s([fermix_core.computer_history]\nsites = ["example.org"]\n),
     "computer_history.sites is retired"},
    {"the switch of the coding summaries", "",
     "[fermix_core.harness]\napproved = false\ncode_briefs = true\n",
     "machine.toml [fermix_core.harness] code_briefs is retired"},
    {"the money limit on a voice call",
     "[fermix_core.realtime]\nmax_estimated_cost_cents_per_session = 250\n", "",
     "config.toml [fermix_core.realtime] max_estimated_cost_cents_per_session is retired: " <>
       "max_session_minutes is the one limit on a voice call"},
    {"a retired plugin enabled", ~s([fermix_core.plugins]\nenabled = [" eden "]\n), "",
     ~s{retired plugin(s) ["eden"] dropped from [fermix_core.plugins]}},
    {"a retired plugin's section",
     ~s([fermix_core.plugins.eden]\nauth_profile = "eden:primary"\n), "",
     ~s{retired plugin(s) ["eden"] dropped from [fermix_core.plugins]}},
    {"a retired plugin's entry",
     ~s([fermix_core.plugins.entries.eden]\nauth_profile = "eden:primary"\n), "",
     ~s{retired plugin(s) ["eden"] dropped from [fermix_core.plugins]}},
    {"a retired plugin's stored key", ~s([fermix_core.plugin_secrets]\neden = "@keyring"\n), "",
     ~s{retired plugin(s) ["eden"] dropped from [fermix_core.plugin_secrets]}},
    {"the FCM table", "[fermix_channels.mobile.fcm]\nenabled = true\n", "",
     "config.toml [fermix_channels.mobile.fcm] is retired"},
    {"the inbound MCP section", "[mcp.inbound]\nenabled = false\n", "",
     "config.toml [mcp.inbound] is retired"}
  ]

  describe "retired settings" do
    setup :isolated_app_env

    setup do
      tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("config-store-retired-settings")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
      System.put_env("FERMIX_HOME", tmp_home)
      File.write!(Path.join(tmp_home, "config.toml"), @retired_config_toml)
      File.write!(Path.join(tmp_home, "machine.toml"), @retired_machine_toml)
      %{home: tmp_home}
    end

    test "loads accept and drop every one and name none, however often they run" do
      {_result, log} =
        with_log(fn ->
          for _load <- 1..3 do
            assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
            refute Keyword.has_key?(loaded.fermix_core, :always_on)
            refute Keyword.has_key?(loaded.fermix_core[:providers][:openai_codex], :fast)
            assert loaded.fermix_core[:plugins][:enabled] == ["github"]
            refute Keyword.has_key?(loaded.fermix_channels[:mobile], :fcm)
            refute Keyword.has_key?(loaded.fermix_core[:computer_history], :sites)
            assert :ok = ConfigStore.apply_mcp_config()
          end
        end)

      for notice <- @retired_notices do
        assert occurrences(log, notice) == 0, "a load named #{inspect(notice)}:\n#{log}"
      end
    end

    test "the boot read names none, and the process boundary names each one once, at warning" do
      {boot_log, log} = boot_and_say()

      for notice <- @retired_notices do
        assert occurrences(boot_log, notice) == 0, "the boot read named #{inspect(notice)}"
        assert occurrences(log, notice) == 1, "#{inspect(notice)} not named once:\n#{log}"
      end

      assert occurrences(log, "[warning]") == length(@retired_notices)
      assert log =~ "the next settings save writes the file without it"
    end

    # The loads a daemon repeats and a settings save neither say what the boot
    # read kept nor add to it, and once the boundary has said it, it is gone.
    test "polled loads and a settings save neither say them nor add to them, and once said they are gone" do
      {booted, _boot_log} =
        with_log(fn -> ConfigStore.bootstrap_runtime_config(supervised: false) end)

      assert booted == :ok
      kept = Application.fetch_env!(:fermix_core, :retired_settings)
      assert length(kept) == length(@retired_notices)

      log =
        capture_log(fn ->
          for _poll <- 1..3 do
            assert {:ok, _loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
          end

          assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
          assert :ok = ConfigStore.save_snapshot(loaded)
        end)

      refute log =~ "retired"
      assert Application.fetch_env!(:fermix_core, :retired_settings) == kept

      said = capture_log(fn -> assert :ok = ConfigStore.say_retired_settings() end)
      assert occurrences(said, "[warning]") == length(@retired_notices)

      refute capture_log(fn -> assert :ok = ConfigStore.say_retired_settings() end) =~ "retired"
      assert Application.fetch_env(:fermix_core, :retired_settings) == :error
    end

    test "a save writes both files without any of them, and the next boot names none",
         %{home: home} do
      {{:ok, loaded}, _log} =
        with_log(fn -> ConfigStore.load_runtime_config(resolve_secrets: false) end)

      assert :ok = ConfigStore.save_snapshot(loaded)

      config = File.read!(Path.join(home, "config.toml"))
      machine = File.read!(Path.join(home, "machine.toml"))

      for gone <- [
            "always_on",
            "fast =",
            ~s(backend = "openai_codex"),
            "eden",
            "fcm",
            "mcp.inbound"
          ] do
        refute config =~ gone, "config.toml still carries #{gone}:\n#{config}"
      end

      refute config =~ "sites"
      refute machine =~ "sites"
      assert config =~ ~s(enabled = ["github"])

      {_boot_log, log} = boot_and_say()
      refute log =~ "retired"
    end

    test "a home with no settings files names nothing" do
      empty_home = FermixTestSupport.SafeRm.make_tmp_dir!("config-store-retired-empty")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(empty_home) end)
      System.put_env("FERMIX_HOME", empty_home)

      {_boot_log, log} = boot_and_say()
      refute log =~ "retired"
    end

    test "each retired setting alone is named in one sentence", %{home: home} do
      for {name, config, machine, sentence} <- @retired_cases do
        File.write!(Path.join(home, "config.toml"), config)
        File.write!(Path.join(home, "machine.toml"), machine)

        {_boot_log, log} = boot_and_say()

        assert occurrences(log, "[warning]") == 1, "#{name}:\n#{log}"
        assert occurrences(log, sentence) == 1, "#{name} not named:\n#{log}"
      end
    end

    # The drift this guards: a retired setting dropped by one reading of the
    # files and named by another, so that a change to one drops it unnamed.
    # Every retired setting its owner lists (a provider descriptor's retired
    # keys, the history section's, the retired plugins) and every retired table
    # is carried here alone; the read that drops it (the save after it writes
    # the files without it) must name it.
    test "no retired setting its owner lists is dropped without being named", %{home: home} do
      for {config, machine, named, gone} <- owned_retired_settings() do
        File.write!(Path.join(home, "config.toml"), config)
        File.write!(Path.join(home, "machine.toml"), machine)

        {_boot_log, log} = boot_and_say()
        assert log =~ named, "#{inspect(named)} dropped without being named:\n#{config}#{machine}"

        assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
        assert :ok = ConfigStore.save_snapshot(loaded)

        saved =
          File.read!(Path.join(home, "config.toml")) <>
            File.read!(Path.join(home, "machine.toml"))

        refute saved =~ gone, "#{inspect(gone)} was not dropped:\n#{saved}"
      end
    end
  end

  # {config.toml, machine.toml, what names it, what is gone once saved}.
  defp owned_retired_settings do
    providers =
      for descriptor <- Descriptor.all(), key <- descriptor.retired_config_keys do
        block = "[fermix_core.providers.#{descriptor.id}]\n#{key} = true\n"
        {block, "", "[fermix_core.providers.#{descriptor.id}] key(s) #{key} are", "#{key} ="}
      end

    history =
      for key <- ComputerHistoryConfig.retired_keys(),
          table = ~s([fermix_core.computer_history]\n#{key} = ["example.org"]\n),
          {config, machine} <- [{table, ""}, {"", table}],
          do: {config, machine, "computer_history.#{key} is retired", "#{key} ="}

    plugins =
      for name <- Retired.names(),
          config <- [
            ~s([fermix_core.plugins]\nenabled = ["#{name}"]\n),
            ~s([fermix_core.plugins.#{name}]\nauth_profile = "#{name}:primary"\n),
            ~s([fermix_core.plugin_secrets]\n#{name} = "@keyring"\n)
          ],
          do: {config, "", ~s{retired plugin(s) ["#{name}"] dropped from}, name}

    harness =
      for key <- HarnessConfig.retired_keys(),
          machine = "[fermix_core.harness]\napproved = false\n#{key} = true\n",
          do: {"", machine, "[fermix_core.harness] #{key} is retired", "#{key} ="}

    realtime =
      for key <- RealtimeConfig.retired_keys(),
          do:
            {"[fermix_core.realtime]\nmax_session_minutes = 20\n#{key} = 250\n", "",
             "[fermix_core.realtime] #{key} is retired", "#{key} ="}

    tables = [
      {"[fermix_core.always_on]\nenabled = true\n", "", "[fermix_core.always_on] is retired",
       "always_on"},
      {~s([fermix_core.tools.generate_image]\nbackend = "openai_codex"\n), "",
       ~s(backend "openai_codex" is retired), "openai_codex"},
      {"[fermix_channels.mobile.fcm]\nenabled = true\n", "",
       "[fermix_channels.mobile.fcm] is retired", "fcm"},
      {"[mcp.inbound]\nenabled = false\n", "", "[mcp.inbound] is retired", "mcp.inbound"}
    ]

    providers ++ history ++ harness ++ realtime ++ plugins ++ tables
  end

  # WP5 A: a home a newer Fermix saved starts on this one, which runs on
  # what it knows, names the rest once, and writes it back unchanged.
  # Every write stamps the file it changes (`Setup.SettingsGeneration`), the
  # writers that change one line in place included, so a key one adds is
  # never read as a typo by an older build, and a newer file keeps its stamp.
  describe "a writer that changes a settings file in place" do
    setup do
      home = FermixTestSupport.SafeRm.make_tmp_dir!("config-store-in-place")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(home) end)
      %{home: home}
    end

    test "stamps the file, and keeps a newer one's stamp", %{home: home} do
      generation = Integer.to_string(SettingsGeneration.generation())
      config = Path.join(home, "config.toml")
      machine = Path.join(home, "machine.toml")
      stamp = &ConfigText.value(File.read!(&1), "fermix_core.settings", "generation")
      File.write!(config, "[fermix_core.agent]\nname = \"Juniper\"\n")
      File.write!(machine, "[fermix_core.accessories]\nenabled = true\n")

      assert :ok = ConfigStore.put_engine_role(home, :device)
      assert stamp.(config) == {:ok, generation}
      assert :ok = ConfigStore.drop_machine_table(home, "fermix_core.accessories")
      assert stamp.(machine) == {:ok, generation}

      newer = Integer.to_string(SettingsGeneration.generation() + 1)
      File.write!(config, "[fermix_core.settings]\ngeneration = #{newer}\n")
      assert :ok = ConfigStore.put_engine_role(home, :primary)
      assert stamp.(config) == {:ok, newer}
    end
  end

  describe "a settings file a newer Fermix saved" do
    setup :isolated_app_env

    setup do
      tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("config-store-newer-generation")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
      System.put_env("FERMIX_HOME", tmp_home)
      newer = SettingsGeneration.generation() + 1
      File.write!(Path.join(tmp_home, "config.toml"), newer_config_toml(newer))
      File.write!(Path.join(tmp_home, "machine.toml"), newer_machine_toml(newer))
      %{home: tmp_home, newer: newer}
    end

    test "loads with what this build knows, and the boot read names the rest once", %{
      newer: newer
    } do
      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      assert loaded.fermix_core[:agent][:name] == "Juniper"
      assert loaded.fermix_core[:providers][:anthropic][:default_model] == "claude-orchard-1"
      assert loaded.fermix_core[:harness][:approved] == true

      {boot_log, log} = boot_and_say()
      refute boot_log =~ "newer Fermix"

      generation = SettingsGeneration.generation()

      assert occurrences(log, "config.toml was saved by a newer Fermix") == 1, log
      assert occurrences(log, "machine.toml was saved by a newer Fermix") == 1, log

      assert log =~
               "config.toml was saved by a newer Fermix (settings generation #{newer}; " <>
                 "this one knows #{generation}). It runs without these settings and keeps " <>
                 "them in the file: [fermix_core.orchard_newer], " <>
                 "[fermix_core.providers.anthropic] lantern, [orchard_newer]."

      assert log =~ "keeps them in the file: [fermix_core.harness] lantern_machine."
      assert occurrences(log, "[warning]") == 2
    end

    test "a save keeps what it does not know, verbatim, under the newer stamp", %{
      home: home,
      newer: newer
    } do
      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      renamed = put_in(loaded, [:fermix_core, :agent, :name], "Rowan")
      assert :ok = ConfigStore.save_snapshot(renamed)

      config = File.read!(Path.join(home, "config.toml"))
      machine = File.read!(Path.join(home, "machine.toml"))

      assert ConfigText.value(config, "fermix_core.agent", "name") == {:ok, ~s("Rowan")}

      assert ConfigText.value(config, "fermix_core.providers.anthropic", "lantern") ==
               {:ok, ~s("kept")}

      assert ConfigText.tables(config, "fermix_core.orchard_newer") ==
               ["[fermix_core.orchard_newer]\nrows = 3\n"]

      assert ConfigText.tables(config, "orchard_newer") ==
               ["[orchard_newer]\nrows = 3\nshade = \"deep\"\n"]

      assert ConfigText.value(machine, "fermix_core.harness", "lantern_machine") ==
               {:ok, ~s("kept")}

      for text <- [config, machine] do
        assert ConfigText.value(text, "fermix_core.settings", "generation") ==
                 {:ok, Integer.to_string(newer)}
      end

      assert {:ok, again} = ConfigStore.load_runtime_config(resolve_secrets: false)
      assert again.fermix_core[:agent][:name] == "Rowan"
    end

    # A newer key hand-written over several lines, as a multi-line string and
    # as an array, survives a save whole and the file still reads back.
    test "a save keeps a newer key written over several lines whole, string and array alike", %{
      home: home,
      newer: newer
    } do
      notes = ~s(lantern_notes = """\nfirst line\nsecond line\n""")
      rows = ~s(lantern_rows = [\n  "north",  # a comment\n  "south",\n])

      File.write!(
        Path.join(home, "config.toml"),
        "[fermix_core.settings]\ngeneration = #{newer}\n\n[fermix_core.agent]\n" <>
          ~s(name = "Juniper"\n) <> notes <> "\n" <> rows <> "\n"
      )

      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      assert loaded.fermix_core[:agent] == [name: "Juniper"]

      assert :ok =
               ConfigStore.save_snapshot(put_in(loaded, [:fermix_core, :agent, :name], "Rowan"))

      config = File.read!(Path.join(home, "config.toml"))
      assert config =~ notes <> "\n"
      assert config =~ rows <> "\n"
      assert ConfigText.value(config, "fermix_core.agent", "name") == {:ok, ~s("Rowan")}

      assert {:ok, again} = ConfigStore.load_runtime_config(resolve_secrets: false)
      assert again.fermix_core[:agent] == [name: "Rowan"]
    end

    # A line inside a value written over several lines is part of that value:
    # one that looks like a header or a setting is read as neither, in a file
    # of this build's own and in a newer one alike.
    test "a line inside a multi-line value is never read as a header or a key", %{
      home: home,
      newer: newer
    } do
      style =
        ~s(communication_style = """\nShort answers.\n[fermix_core.providers.anthropic]\n) <>
          ~s(lantern = "a line of the style, not a setting"\n""")

      own = SettingsGeneration.generation()

      File.write!(
        Path.join(home, "config.toml"),
        "[fermix_core.settings]\ngeneration = #{own}\n\n[fermix_core.personalization]\n" <>
          style <> ~s(\nuser_name = "Juniper"\n)
      )

      File.write!(Path.join(home, "machine.toml"), "")

      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      assert loaded.fermix_core[:personalization][:user_name] == "Juniper"
      assert loaded.fermix_core[:providers][:anthropic] == []

      notes = ~s(lantern_notes = """\nfirst line\n[looks.like.a.table]\ninner = "x"\n""")

      File.write!(
        Path.join(home, "config.toml"),
        "[fermix_core.settings]\ngeneration = #{newer}\n\n[fermix_core.agent]\n" <>
          notes <> ~s(\nname = "Juniper"\n)
      )

      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      assert loaded.fermix_core[:agent] == [name: "Juniper"]

      {_boot_log, log} = boot_and_say()
      assert log =~ "keeps them in the file: [fermix_core.agent] lantern_notes.", log
    end

    # Each file has its own registry: what a newer Fermix moved into
    # machine.toml, which this build reads only from config.toml, is left out
    # of the machine file and kept there, never refused as a typo of it nor
    # dropped on the next save.
    test "a key or table a newer Fermix moved into machine.toml is left out and kept there", %{
      home: home,
      newer: newer
    } do
      File.write!(Path.join(home, "machine.toml"), """
      [fermix_core.settings]
      generation = #{newer}

      [fermix_core.harness]
      approved = true
      default_vendor = "claude"

      [fermix_core.agent]
      name = "Elsewhere"
      """)

      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      assert loaded.fermix_core[:harness][:approved] == true
      assert loaded.fermix_core[:agent][:name] == "Juniper"

      {_boot_log, log} = boot_and_say()

      assert log =~
               "keeps them in the file: [fermix_core.agent], [fermix_core.harness] default_vendor."

      assert :ok = ConfigStore.save_snapshot(loaded)
      machine = File.read!(Path.join(home, "machine.toml"))

      assert ConfigText.value(machine, "fermix_core.harness", "default_vendor") ==
               {:ok, ~s("claude")}

      assert ConfigText.value(machine, "fermix_core.agent", "name") == {:ok, ~s("Elsewhere")}
      refute File.read!(Path.join(home, "config.toml")) =~ "default_vendor"
    end

    # A value a newer Fermix accepts and this build's guard refuses (a new
    # provider, backend, mode or streaming kind) is an unknown key's equal: the
    # boot runs without it, names it once, and a save puts it back. A file of
    # this build's own still refuses it.
    test "a value a guard refuses runs without it, is named once and comes back on save", %{
      home: home,
      newer: newer
    } do
      File.write!(Path.join(home, "config.toml"), refused_values_toml(newer))

      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      assert loaded.fermix_core[:agent] == [name: "Juniper"]
      assert ComputerHistoryConfig.remote_summaries(loaded.fermix_core[:computer_history]) == []

      assert {:error, unchosen} =
               MediaRegistry.active_backend(:image, loaded.fermix_core[:tools][:generate_image])

      assert unchosen =~ "has no configured backend"

      {_boot_log, log} = boot_and_say()
      assert occurrences(log, "config.toml was saved by a newer Fermix") == 1, log

      for named <- refused_values() do
        assert log =~ named, log
      end

      assert :ok = ConfigStore.save_snapshot(loaded)
      config = File.read!(Path.join(home, "config.toml"))

      for {table, key, raw} <- refused_raw() do
        assert ConfigText.value(config, table, key) == {:ok, raw}, "#{table} #{key}\n#{config}"
      end

      for table <- ["fermix_core.harness", "fermix_core.cues", "fermix_core.meetings"],
          do: assert(ConfigText.value(config, table, "enabled") == :absent, config)

      generation = SettingsGeneration.generation()
      File.write!(Path.join(home, "config.toml"), refused_values_toml(generation))

      assert_raise ArgumentError, ~r/"orchard/, fn ->
        ConfigStore.load_runtime_config(resolve_secrets: false)
      end
    end

    # Keys checked against each other (the voice engine against its model,
    # voice and engine-only settings): one refused withholds the group, so
    # none is checked against the default engine, and a save puts the group
    # back as the newer file held it, a key it did not hold left out, with
    # the section's switch.
    test "keys checked against each other are withheld, named and put back together", %{
      home: home,
      newer: newer
    } do
      File.write!(Path.join(home, "config.toml"), """
      [fermix_core.settings]
      generation = #{newer}

      [fermix_core.realtime]
      enabled = true
      engine = "orchard_live"
      voice = "eve"
      camera_share = false
      max_session_minutes = 20
      input_audio_format = "opus"
      persist_audio = true

      [fermix_core.phone_calls]
      engine = "orchard_voice"
      voice = "eve"
      """)

      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      realtime = loaded.fermix_core[:realtime]
      assert realtime[:engine] == "openai_realtime"
      assert realtime[:voice] == "marin"
      assert realtime[:max_session_minutes] == 20
      assert loaded.fermix_core[:phone_calls] == []

      {_boot_log, log} = boot_and_say()

      off = " (the section is off until a Fermix that knows them)"

      assert log =~
               ~s([fermix_core.phone_calls] engine = "orchard_voice", voice = "eve") <>
                 off <>
                 ~s(, [fermix_core.realtime] camera_share = false, engine = "orchard_live", ) <>
                 ~s(voice = "eve") <>
                 off <>
                 ~s(, [fermix_core.realtime] input_audio_format = "opus", ) <>
                 ~s([fermix_core.realtime] persist_audio = true.),
             log

      assert :ok = ConfigStore.save_snapshot(loaded)
      config = File.read!(Path.join(home, "config.toml"))

      for {table, key, raw} <- [
            {"realtime", "enabled", "true"},
            {"realtime", "engine", ~s("orchard_live")},
            {"realtime", "voice", ~s("eve")},
            {"realtime", "camera_share", "false"},
            {"realtime", "max_session_minutes", "20"},
            {"realtime", "input_audio_format", ~s("opus")},
            {"realtime", "persist_audio", "true"},
            {"phone_calls", "engine", ~s("orchard_voice")},
            {"phone_calls", "voice", ~s("eve")}
          ] do
        assert ConfigText.value(config, "fermix_core.#{table}", key) == {:ok, raw}, config
      end

      for key <- ~w(provider model reasoning_effort screen_share),
          do: assert(ConfigText.value(config, "fermix_core.realtime", key) == :absent, config)

      chosen = Keyword.put(realtime, :voice, "cedar")

      assert :ok =
               ConfigStore.save_snapshot(%{
                 loaded
                 | fermix_core: Keyword.put(loaded.fermix_core, :realtime, chosen)
               })

      config = File.read!(Path.join(home, "config.toml"))

      assert ConfigText.value(config, "fermix_core.realtime", "engine") ==
               {:ok, ~s("openai_realtime")}

      assert ConfigText.value(config, "fermix_core.realtime", "voice") == {:ok, ~s("cedar")}
      assert ConfigText.value(config, "fermix_core.realtime", "enabled") == {:ok, "false"}

      assert ConfigText.value(config, "fermix_core.phone_calls", "engine") ==
               {:ok, ~s("orchard_voice")}
    end

    # A withheld value whose default would share more, run unasked or send
    # data where the file did not (another voice engine with the camera and
    # screen shares on, calls answered on another engine, a coding agent or a
    # decision model picked for it) runs its section off: the engine reads
    # the switch off, names the section once, and a save keeps the switch
    # and the values as the file held them.
    test "a withheld value whose default would widen runs its section off", %{
      home: home,
      newer: newer
    } do
      for {section, rows, enabled?} <- off_cases() do
        table = "fermix_core.#{section}"
        written = Enum.map_join(rows, "", fn {key, raw} -> "#{key} = #{raw}\n" end)

        File.write!(
          Path.join(home, "config.toml"),
          "[fermix_core.settings]\ngeneration = #{newer}\n\n[#{table}]\n" <> written
        )

        assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
        {_boot_log, log} = boot_and_say()
        refute enabled?.(), table

        named = for {key, raw} <- rows, raw != "true", do: "#{key} = #{raw}"

        assert log =~
                 "[#{table}] #{Enum.join(named, ", ")} " <>
                   "(the section is off until a Fermix that knows them)",
               log

        assert :ok = ConfigStore.save_snapshot(loaded)
        config = File.read!(Path.join(home, "config.toml"))

        for {key, raw} <- rows,
            do: assert(ConfigText.value(config, table, key) == {:ok, raw}, "#{key}\n#{config}")
      end
    end

    # A section a withheld value turned off, turned back on here, is a
    # choice: it stays on, on this build's default, and the newer value is
    # not put back over it. The save's baseline runs the section off as the
    # read did, so turning it on is what the save sees.
    test "a section turned back on over a withheld value stays on, on this build's default", %{
      home: home,
      newer: newer
    } do
      config = Path.join(home, "config.toml")

      File.write!(config, """
      [fermix_core.settings]
      generation = #{newer}

      [fermix_core.meetings]
      enabled = true
      transcription_backend = "orchard-ear"
      """)

      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      refute loaded.fermix_core[:meetings][:enabled]

      on = update_in(loaded, [:fermix_core, :meetings], &Keyword.put(&1, :enabled, true))
      assert :ok = ConfigStore.save_snapshot(on)
      saved = File.read!(config)
      assert ConfigText.value(saved, "fermix_core.meetings", "enabled") == {:ok, "true"}

      refute ConfigText.value(saved, "fermix_core.meetings", "transcription_backend") ==
               {:ok, ~s("orchard-ear")}

      assert {:ok, reloaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      assert reloaded.fermix_core[:meetings][:enabled] == true
    end

    # A cue source whose kind this build refuses does not run: the whole
    # table is withheld, named once, and put back on save, while the other
    # sources run.
    test "a source a guard refuses is withheld whole while the others run", %{
      home: home,
      newer: newer
    } do
      File.write!(Path.join(home, "config.toml"), """
      [fermix_core.settings]
      generation = #{newer}

      [fermix_core.cues]
      enabled = true

      [fermix_core.cues.sources.orchard-wire]
      kind = "carrier_pigeon"
      url = "https://feeds.example.net/orchard"
      lantern = "kept"

      [fermix_core.cues.sources.meadow-notes]
      preset = "rss"
      url = "https://example.org/meadow.atom"
      interval = 300

      [fermix_core.cues.mandates.orchard-issues]
      job = "orchard_watch_7c2d"
      mode = "delegate"
      """)

      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      cues = loaded.fermix_core[:cues]
      assert Map.keys(cues[:sources]) == ["meadow-notes"]
      assert cues[:mandates]["orchard-issues"] == [job: "orchard_watch_7c2d"]

      {_boot_log, log} = boot_and_say()

      assert log =~
               ~s(keeps them in the file: [fermix_core.cues.mandates.orchard-issues] ) <>
                 ~s(mode = "delegate", [fermix_core.cues.sources.orchard-wire].),
             log

      assert :ok = ConfigStore.save_snapshot(loaded)
      config = File.read!(Path.join(home, "config.toml"))
      wire = "fermix_core.cues.sources.orchard-wire"
      assert ConfigText.value(config, wire, "kind") == {:ok, ~s("carrier_pigeon")}
      assert ConfigText.value(config, wire, "lantern") == {:ok, ~s("kept")}
      assert length(ConfigText.tables(config, wire)) == 1

      assert ConfigText.value(config, "fermix_core.cues.sources.meadow-notes", "preset") ==
               {:ok, ~s("rss")}

      assert ConfigText.value(config, "fermix_core.cues.mandates.orchard-issues", "mode") ==
               {:ok, ~s("delegate")}
    end

    # An env source whose `source` this build does not know has no default
    # that supplies nothing: without it, an allowed name is read from the
    # engine's own environment, a value nobody chose for it. That file still
    # stops the boot, naming the source.
    test "an env source whose source this build does not know still stops the boot", %{
      home: home,
      newer: newer
    } do
      for header <- ["sandbox.env.ORCHARD_TOKEN", "sandbox.env.sources.ORCHARD_TOKEN"] do
        File.write!(Path.join(home, "machine.toml"), """
        [fermix_core.settings]
        generation = #{newer}

        [sandbox.env]
        allow = ["ORCHARD_TOKEN"]

        [#{header}]
        source = "keychain"
        """)

        assert_raise ArgumentError, ~r/invalid sandbox source "keychain"/, fn ->
          ConfigStore.load_runtime_config(resolve_secrets: false)
        end
      end
    end

    # A newer provider's table that names itself the primary is the agent
    # provider chosen another way: run without it, turns would go to the
    # fallback (`PrimaryConfig`: the agent provider, else :openai). The save
    # that wrote it recorded that (`settings_requires/0`), so it stops the
    # boot by name; nothing else in this build matches that shape. One that
    # is not the primary is withheld and put back as before, and a file of
    # this build's own reads as it always has.
    test "a newer provider's table that is the primary stops the boot through the record", %{
      home: home,
      newer: newer
    } do
      config = Path.join(home, "config.toml")
      primary = "[fermix_core.providers.orchard]\nprimary = true\ndefault_model = \"orchard-1\"\n"

      record =
        ~s(requires = [{path = ["fermix_core", "providers", "orchard"], key = "primary", ) <>
          ~s(action = "refuse"}]\n)

      write = fn generation, stamp, table ->
        File.write!(
          config,
          "[fermix_core.settings]\ngeneration = #{generation}\n#{stamp}\n" <> table
        )
      end

      load = fn -> refusal(fn -> ConfigStore.load_runtime_config(resolve_secrets: false) end) end

      write.(newer, record, primary)

      case load.() do
        {:refused, message} ->
          assert message =~ "cannot run without [fermix_core.providers.orchard] primary = true",
                 message

        {:ok, loaded} ->
          core = loaded.fermix_core

          flunk(
            "runs turns on #{inspect(PrimaryConfig.primary_in(core[:providers], core[:agent]))}"
          )
      end

      write.(newer, "", primary)
      assert {:ok, _loaded} = load.()

      write.(newer, "", String.replace(primary, "primary = true\n", ""))
      assert {:ok, loaded} = load.()
      assert :ok = ConfigStore.save_snapshot(loaded)

      assert ConfigText.value(
               File.read!(config),
               "fermix_core.providers.orchard",
               "default_model"
             ) ==
               {:ok, ~s("orchard-1")}

      write.(SettingsGeneration.generation(), record, primary)
      assert {:ok, _loaded} = load.()
    end

    # Every save records the primary provider beside the stamp, so an engine
    # that does not know it stops rather than sending turns elsewhere; a
    # home with none records nothing.
    test "a save records the primary provider beside the stamp, and nothing without one", %{
      home: home
    } do
      config = Path.join(home, "config.toml")

      File.write!(config, """
      [fermix_core.providers.anthropic]
      primary = true
      default_model = "claude-orchard-1"

      [fermix_core.providers.openai]
      primary = false
      default_model = "gpt-orchard-1"
      """)

      File.write!(Path.join(home, "machine.toml"), "")
      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      assert :ok = ConfigStore.save_snapshot(loaded)

      assert ConfigText.value(File.read!(config), "fermix_core.settings", "requires") ==
               {:ok,
                ~s([{path = ["fermix_core", "providers", "anthropic"], key = "primary", ) <>
                  ~s(action = "refuse"}])}

      providers =
        Keyword.update!(loaded.fermix_core[:providers], :anthropic, &Keyword.delete(&1, :primary))

      assert :ok =
               ConfigStore.save_snapshot(
                 Map.update!(loaded, :fermix_core, &Keyword.put(&1, :providers, providers))
               )

      assert ConfigText.value(File.read!(config), "fermix_core.settings", "requires") == :absent
    end

    # A key this build does not know, recorded off, runs its section off
    # (meetings here, on its own switch), is named once, and comes back on
    # save with its switch and its record.
    @orchard_rooms_off ~s([{path = ["fermix_core", "meetings"], key = "orchard_rooms", ) <>
                         ~s(action = "off", switch = "enabled"}])

    test "a key recorded off runs its section off, and a save keeps it with its record", %{
      home: home,
      newer: newer
    } do
      config = Path.join(home, "config.toml")

      File.write!(config, """
      [fermix_core.settings]
      generation = #{newer}
      requires = #{@orchard_rooms_off}

      [fermix_core.meetings]
      enabled = true
      orchard_rooms = ["east"]
      """)

      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      {_boot_log, log} = boot_and_say()
      refute MeetingsConfig.enabled?()

      assert log =~
               "[fermix_core.meetings] orchard_rooms " <>
                 "(the section is off until a Fermix that knows it)",
             log

      assert :ok = ConfigStore.save_snapshot(loaded)
      saved = File.read!(config)

      assert ConfigText.value(saved, "fermix_core.meetings", "orchard_rooms") ==
               {:ok, ~s(["east"])}

      assert ConfigText.value(saved, "fermix_core.meetings", "enabled") == {:ok, "true"}

      assert ConfigText.value(saved, "fermix_core.settings", "requires") ==
               {:ok, @orchard_rooms_off}
    end

    # A withheld choice with no state for none and no switch would run on
    # this build's default: turns on the default provider, voice notes on
    # the default backend, place searches on the backend the home picks. A
    # newer file naming one this build lacks still stops the boot, naming it.
    test "a provider or backend with no state for none still stops the boot", %{
      home: home,
      newer: newer
    } do
      for {table, key, running} <- unchosen_refusals() do
        File.write!(
          Path.join(home, "config.toml"),
          "[fermix_core.settings]\ngeneration = #{newer}\n\n[#{table}]\n#{key} = \"orchard\"\n"
        )

        case refusal(fn -> ConfigStore.load_runtime_config(resolve_secrets: false) end) do
          {:refused, message} ->
            assert message =~ ~s("orchard"), message

          {:ok, loaded} ->
            flunk("[#{table}] #{key} withheld runs on #{inspect(running.(loaded))}")
        end
      end
    end

    # Each kind of guard (a list, keys checked together, a table) withholds
    # only from a newer file: in one of this build's own it refuses as before.
    test "a file of this build's own still refuses each kind of guard's value", %{home: home} do
      generation = SettingsGeneration.generation()

      for {table, rows} <- own_generation_refusals() do
        File.write!(Path.join(home, "config.toml"), """
        [fermix_core.settings]
        generation = #{generation}

        [#{table}]
        #{rows}
        """)

        assert_raise ArgumentError, fn ->
          ConfigStore.load_runtime_config(resolve_secrets: false)
        end
      end
    end

    # A renderer that always writes its key writes this build's default for
    # a value the engine ran without: the save puts the newer value back over
    # it, and keeps a value someone chose on this build instead.
    test "a newer value comes back over the default the save rendered for it", %{
      home: home,
      newer: newer
    } do
      File.write!(Path.join(home, "machine.toml"), """
      [fermix_core.settings]
      generation = #{newer}

      [sandbox.env]
      mode = "orchard"

      [sandbox.commands]
      profile = "orchard"

      [fermix_core.computer_use]
      courtesy = "orchard"
      """)

      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      assert loaded.sandbox.commands.profile == :bare

      {_boot_log, log} = boot_and_say()

      assert log =~
               ~s(keeps them in the file: [fermix_core.computer_use] courtesy = "orchard", ) <>
                 ~s([sandbox.commands] profile = "orchard", [sandbox.env] mode = "orchard".),
             log

      assert :ok = ConfigStore.save_snapshot(loaded)
      machine = File.read!(Path.join(home, "machine.toml"))
      assert ConfigText.value(machine, "sandbox.env", "mode") == {:ok, ~s("orchard")}
      assert ConfigText.value(machine, "sandbox.commands", "profile") == {:ok, ~s("orchard")}

      assert ConfigText.value(machine, "fermix_core.computer_use", "courtesy") ==
               {:ok, ~s("orchard")}

      commands = %{loaded.sandbox.commands | profile: :assistant}

      assert :ok =
               ConfigStore.save_snapshot(%{
                 loaded
                 | sandbox: %{loaded.sandbox | commands: commands}
               })

      machine = File.read!(Path.join(home, "machine.toml"))
      assert ConfigText.value(machine, "sandbox.commands", "profile") == {:ok, ~s("assistant")}
      assert ConfigText.value(machine, "sandbox.env", "mode") == {:ok, ~s("orchard")}
    end

    @probe_shares 4

    # The class a value guard closes, held over every key either settings
    # file holds: a value of a key's own form that this build does not read
    # (a newer backend, mode, level or switch state) is refused at boot,
    # withheld and named (then put back on save), or read as written. A key
    # with a declared domain (`ConfigStore.settings_guards/0`) must do one of
    # those with both probes; any other key must read one of them as written
    # or refuse both. Only a normalizer that maps a value it does not know to
    # absent or a default, with no domain declared, fails here. Each probe is
    # a load and a save, and all of them in one test ran past its time limit
    # on a slow runner, so each of these tests takes its share of the keys.
    for share <- 0..(@probe_shares - 1) do
      test "no reader drops a newer value of a key's own form without a word " <>
             "(share #{share + 1} of #{@probe_shares})",
           %{home: home, newer: newer} do
        probed =
          for {file, path, key} <- probed_keys(unquote(share)) do
            guarded = guarded?(file, path, key)
            outcomes = outcomes(guarded, &probe(home, newer, file, path, key, &1))
            {silent?(guarded, outcomes), {file, Enum.join(path, "."), key, outcomes}}
          end

        silent = for {true, dropped} <- probed, do: dropped

        assert silent == [],
               "a newer value is dropped without a word (declare its domain in a guard):\n" <>
                 Enum.map_join(silent, "\n", &inspect/1)
      end
    end

    test "a port write keeps the newer file's own tables instead of refusing them", %{
      home: home,
      newer: newer
    } do
      assert :ok = ConfigStore.put_web_port(home, 4_197)

      config = File.read!(Path.join(home, "config.toml"))
      assert ConfigText.value(config, "fermix_web", "port") == {:ok, "4197"}
      assert ConfigText.tables(config, "orchard_newer") != []

      assert ConfigText.value(config, "fermix_core.settings", "generation") ==
               {:ok, Integer.to_string(newer)}
    end

    # The registry holds every key this build writes: a newer copy of the
    # round-trip gate's whole file reads back the same, with nothing left out.
    test "a newer copy of everything this build writes loses nothing on the way in", %{
      home: home,
      newer: newer
    } do
      File.write!(Path.join(home, "config.toml"), @roundtrip_toml)
      File.write!(Path.join(home, "machine.toml"), "")
      assert :ok = ConfigStore.migrate_machine_file(home, server?: false)
      assert {:ok, first} = ConfigStore.load_runtime_config(resolve_secrets: false)
      assert :ok = ConfigStore.save_snapshot(first)

      for file <- ["config.toml", "machine.toml"] do
        path = Path.join(home, file)
        text = File.read!(path)
        File.write!(path, ConfigText.put(text, "fermix_core.settings", "generation", "#{newer}"))
      end

      assert {:ok, read} = ConfigStore.load_runtime_config(resolve_secrets: false)
      assert read == first
    end

    test "a file at this build's generation still refuses a key it does not know", %{home: home} do
      generation = SettingsGeneration.generation()
      File.write!(Path.join(home, "config.toml"), newer_config_toml(generation))
      File.write!(Path.join(home, "machine.toml"), "")

      assert_raise ArgumentError,
                   ~r/\[fermix_core.providers.anthropic\] has unknown key\(s\): lantern/,
                   fn -> ConfigStore.load_runtime_config(resolve_secrets: false) end
    end

    test "a save stamps both files with this build's generation", %{home: home} do
      File.write!(Path.join(home, "config.toml"), "")
      File.write!(Path.join(home, "machine.toml"), "")

      assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
      assert :ok = ConfigStore.save_snapshot(loaded)

      generation = Integer.to_string(SettingsGeneration.generation())

      for file <- ["config.toml", "machine.toml"] do
        text = File.read!(Path.join(home, file))
        assert ConfigText.value(text, "fermix_core.settings", "generation") == {:ok, generation}
      end
    end
  end

  # The two newer values each key is probed with: a word, and a list of one
  # (an absolute path, so a key that expands a path reads it as written).
  defp probes, do: [~s("/orchard-probe"), ~s(["/orchard-probe"])]

  # What comes of each probe. One read as written is all a key without a
  # declared domain must show, so its second is probed only without that.
  defp outcomes(true, probe), do: Enum.map(probes(), probe)

  defp outcomes(false, probe) do
    [word, list] = probes()

    case probe.(word) do
      :kept -> [:kept]
      other -> [other, probe.(list)]
    end
  end

  defp probed_keys(share) do
    all =
      for file <- SettingsRegistry.files(),
          {path, keys} <- SettingsRegistry.tables(file),
          is_list(keys),
          key <- keys,
          probed_key?(file, path, key),
          do: {file, path, key}

    all |> Enum.drop(share) |> Enum.take_every(@probe_shares)
  end

  # A setting the newer-value probe reads past, each for its reason: a
  # retired key (accepted, dropped and named once), an older spelling of a
  # key the save writes under its own name, a key no build writes (each a
  # round trip of its own, outside the rule), the stamp, and a key that
  # names a table.
  @written_elsewhere %{
    "sandbox.commands" => ["enabled_presets"],
    "sandbox.commands.explicit.*" => :every,
    "sandbox.env.sources.*" => :every,
    "sandbox" => ["home", "os_home"],
    "fermix_core.realtime" => ["transcription_model"]
  }

  defp probed_key?(file, path, key) do
    table = Enum.join(path, ".")
    elsewhere = Map.get(@written_elsewhere, table, [])

    table != "fermix_core.settings" and elsewhere != :every and key not in elsewhere and
      key not in retired_setting_keys(table) and
      not names_table?(SettingsRegistry.tables(file), path ++ [key])
  end

  defp names_table?(tables, prefix),
    do: Enum.any?(Map.keys(tables), &(Enum.take(&1, length(prefix)) == prefix))

  defp retired_setting_keys("fermix_core.computer_history"),
    do: Enum.map(ComputerHistoryConfig.retired_keys(), &Atom.to_string/1)

  defp retired_setting_keys("fermix_core.harness"),
    do: Enum.map(HarnessConfig.retired_keys(), &Atom.to_string/1)

  defp retired_setting_keys("fermix_core.realtime"),
    do: Enum.map(RealtimeConfig.retired_keys(), &Atom.to_string/1)

  defp retired_setting_keys("fermix_core.providers." <> id) do
    case Enum.find(Descriptor.all(), &(Atom.to_string(&1.id) == id)) do
      nil -> []
      descriptor -> Enum.map(descriptor.retired_config_keys, &Atom.to_string/1)
    end
  end

  defp retired_setting_keys(_table), do: []

  defp guarded?(file, path, key) do
    file
    |> SettingsRegistry.guards()
    |> Map.get(path, [])
    |> Enum.any?(fn guard -> Map.has_key?(elem(guard, 1), key) end)
  end

  # A declared domain withholds or refuses what it does not take, so no probe
  # may vanish; any other key reads one probe as written, or refuses both.
  defp silent?(true, outcomes), do: :dropped in outcomes
  defp silent?(false, outcomes), do: :kept not in outcomes and outcomes != [:refused, :refused]

  # A newer pair of files, one key of `path` set to `raw` in `file`, loaded
  # and saved: `:refused`, `:kept` (read as written, put back, or moved to
  # the keyring as a secret is), or `:dropped`.
  defp probe(home, newer, file, path, key, raw) do
    table = Enum.map_join(path, ".", &probe_instance(path, &1))
    baseline = probe_baseline(newer)
    texts = Map.update!(baseline, file, &ConfigText.put(&1, table, key, raw))
    for {name, text} <- texts, do: File.write!(Path.join(home, name), text)

    case probe_load() do
      :refused -> :refused
      {:ok, loaded} -> saved_probe(home, file, table, key, raw, loaded)
    end
  end

  # Whatever a normalizer raises stops the boot out loud, the one outcome the
  # probe needs from it.
  defp probe_load do
    ConfigStore.load_runtime_config(resolve_secrets: false)
  rescue
    _stopped_the_boot -> :refused
  end

  defp saved_probe(home, file, table, key, raw, loaded) do
    :ok = ConfigStore.save_snapshot(loaded)

    case ConfigText.value(File.read!(Path.join(home, file)), table, key) do
      {:ok, ^raw} -> :kept
      {:ok, sentinel} when sentinel in [~s("@keyring"), ~s("@file")] -> :kept
      _gone -> :dropped
    end
  end

  # A valid pair of newer files with one of each table a wildcard names, so
  # a probe into one is read in a table that otherwise loads.
  defp probe_baseline(newer) do
    stamp = "[fermix_core.settings]\ngeneration = #{newer}\n\n"
    %{"config.toml" => stamp <> probe_config(), "machine.toml" => stamp <> probe_machine()}
  end

  defp probe_config do
    """
    [fermix_core.agent]
    name = "Juniper"

    [fermix_core.cues]
    enabled = true

    [fermix_core.cues.sources.orchard-feed]
    preset = "rss"
    url = "https://example.org/releases.atom"
    interval = 300

    [fermix_core.cues.mandates.orchard-issues]
    job = "release_watch_4b1e"
    mode = "approve"
    approve_within = "30m"
    tools = ["github_create_issue"]
    """
  end

  defp probe_machine do
    """
    [sandbox.env.ORCHARD_TOKEN]
    source = "env"
    name = "ORCHARD_SOURCE"

    [sandbox.env.sources.ORCHARD_KEY]
    source = "env"
    name = "ORCHARD_SOURCE"

    [sandbox.commands.orchard]
    command = "/bin/echo"

    [sandbox.commands.explicit.lantern]
    command = "/bin/echo"
    """
  end

  defp probe_instance(["fermix_core", "cues", "sources", "*"], "*"), do: "orchard-feed"
  defp probe_instance(["fermix_core", "cues", "mandates", "*"], "*"), do: "orchard-issues"
  defp probe_instance(["sandbox", "env", "*"], "*"), do: "ORCHARD_TOKEN"
  defp probe_instance(["sandbox", "env", "sources", "*"], "*"), do: "ORCHARD_KEY"
  defp probe_instance(["sandbox", "commands", "*"], "*"), do: "orchard"
  defp probe_instance(["sandbox", "commands", "explicit", "*"], "*"), do: "lantern"
  defp probe_instance(_path, name), do: name

  # One value each value guard refuses, as the file holds it.
  defp refused_raw do
    [
      {"fermix_core.meetings", "transcription_backend", ~s("orchard-ear")},
      {"fermix_core.tools.generate_image", "backend", ~s("orchard-paint")},
      {"fermix_core.compaction", "reasoning_effort", ~s("orchard")},
      {"fermix_channels.slack", "mode", ~s("orchard")},
      {"fermix_channels.telegram", "streaming", ~s("orchard")},
      {"fermix_channels.imessage", "streaming", ~s("draft")},
      {"fermix_channels.mobile", "mode", ~s("orchard")},
      {"fermix_channels.mobile.push", "environment", ~s("orchard")},
      {"fermix_core.harness", "default_vendor", ~s("orchard")},
      {"fermix_core.cues", "screen", ~s("orchard")},
      {"fermix_core.cues", "decision_provider", ~s("orchard")},
      {"fermix_core.snapshots", "s3_credentials", ~s("orchard")},
      {"fermix_core.computer_history", "remote_summaries", ~s(["openai", "orchard"])},
      {"fermix_core.tools.web_search", "backend", ~s("orchard")},
      {"fermix_core.tools.tool_search", "enabled", ~s("orchard")},
      {"fermix_channels.whatsapp", "mode", ~s("orchard")},
      {"fermix_core.jobs", "default_delivery_mode", ~s("orchard")},
      {"fermix_core.jobs", "confirm_sign_in_jobs", ~s("orchard")},
      {"fermix_core.jobs", "network_readiness_enabled", ~s("orchard")},
      {"fermix_core.providers.openai", "reasoning_effort", ~s("orchard")},
      {"fermix_core.providers.openai", "fast", ~s("orchard")},
      {"fermix_core.transcription", "local_offered", ~s("orchard")},
      {"fermix_core.meetings", "announce", ~s("orchard")},
      {"fermix_core.meetings", "retain_audio", ~s("orchard")}
    ]
  end

  # One refused value per kind of guard, each a table of its own.
  defp own_generation_refusals do
    [
      {"fermix_core.computer_history", ~s(remote_summaries = ["openai", "orchard"])},
      {"fermix_core.realtime", ~s(engine = "orchard_live")},
      {"fermix_core.cues.sources.orchard-wire", ~s(kind = "carrier_pigeon")}
    ]
  end

  # Per section, a newer value whose default would widen, with the
  # section's switch on, as the file holds them, and the engine's reading of
  # that switch.
  defp off_cases do
    [
      {:realtime,
       [{"enabled", "true"}, {"engine", ~s("orchard_live")}, {"screen_share", "false"}],
       &RealtimeConfig.enabled?/0},
      {:phone_calls, [{"enabled", "true"}, {"engine", ~s("orchard_voice")}],
       &PhoneCallsConfig.enabled?/0},
      {:harness, [{"default_vendor", ~s("orchard")}, {"enabled", "true"}],
       &HarnessConfig.enabled?/0},
      {:cues, [{"enabled", "true"}, {"screen", ~s("orchard")}], &CuesConfig.enabled?/0},
      {:cues, [{"decision_provider", ~s("orchard")}, {"enabled", "true"}],
       &CuesConfig.enabled?/0},
      {:meetings, [{"enabled", "true"}, {"transcription_backend", ~s("orchard-ear")}],
       &MeetingsConfig.enabled?/0},
      {:meetings, [{"enabled", ~s("orchard")}], &MeetingsConfig.enabled?/0}
    ]
  end

  # Per choice with no state for none and no switch, what the engine runs
  # on without it: the provider turns go to, the backend voice notes go to,
  # the place search section the home then decides for.
  defp unchosen_refusals do
    [
      {"fermix_core.agent", "provider",
       &PrimaryConfig.primary_in(&1.fermix_core[:providers] || [], &1.fermix_core[:agent] || [])},
      {"fermix_core.transcription", "backend",
       &(:fermix_core
         |> Application.get_env(:transcription, [])
         |> Keyword.merge(&1.fermix_core[:transcription] || [])
         |> Keyword.get(:backend))},
      {"fermix_core.tools.place_search", "backend",
       &PlaceSearchConfig.normalize(&1.fermix_core[:tools][:place_search])},
      {"fermix_core.providers.anthropic", "primary",
       &PrimaryConfig.primary_in(&1.fermix_core[:providers] || [], &1.fermix_core[:agent] || [])},
      {"fermix_core.providers.xai", "auth_mode",
       &Keyword.get(
         &1.fermix_core[:providers][:xai] || [],
         :auth_mode,
         Descriptor.default_auth_mode(Descriptor.fetch!(:xai))
       )}
    ]
  end

  defp refusal(load) do
    load.()
  rescue
    error in ArgumentError -> {:refused, Exception.message(error)}
  end

  defp refused_values do
    for {table, key, raw} <- refused_raw(), do: "[#{table}] #{key} = #{raw}"
  end

  defp refused_values_toml(generation) do
    tables =
      [{"fermix_core.agent", "name", ~s("Juniper")} | refused_raw()]
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.sort()
      |> Enum.map_join("\n", fn {table, rows} ->
        "[#{table}]\n" <> Enum.map_join(rows, "", fn {_t, key, raw} -> "#{key} = #{raw}\n" end)
      end)

    "[fermix_core.settings]\ngeneration = #{generation}\n\n" <> tables
  end

  defp newer_config_toml(generation) do
    """
    [fermix_core.settings]
    generation = #{generation}

    [fermix_core.agent]
    name = "Juniper"

    [fermix_core.providers.anthropic]
    default_model = "claude-orchard-1"
    lantern = "kept"

    [fermix_core.orchard_newer]
    rows = 3

    [orchard_newer]
    rows = 3
    shade = "deep"
    """
  end

  defp newer_machine_toml(generation) do
    """
    [fermix_core.settings]
    generation = #{generation}

    [fermix_core.harness]
    approved = true
    lantern_machine = "kept"
    """
  end

  # What the engine process names for the home on disk: the boot read keeps
  # what it dropped, and the process's boundary says it
  # (`ConfigStore.bootstrap_runtime_config/1`, then `say_retired_settings/0`).
  # The boot read's own log comes back apart, so a test can show it names
  # nothing.
  defp boot_and_say do
    {booted, boot_log} =
      with_log(fn -> ConfigStore.bootstrap_runtime_config(supervised: false) end)

    assert booted == :ok
    {boot_log, capture_log(fn -> assert :ok = ConfigStore.say_retired_settings() end)}
  end

  # The boot read applies every setting it reads to the application
  # environment; a test that runs it puts the environment back as it found it,
  # the keys it added gone.
  defp isolated_app_env(_context) do
    core = Application.get_all_env(:fermix_core)
    channels = Application.get_all_env(:fermix_channels)

    on_exit(fn ->
      restore_app_env(:fermix_core, core)
      restore_app_env(:fermix_channels, channels)
    end)
  end

  defp occurrences(text, fragment), do: length(String.split(text, fragment)) - 1

  test "mobile config rejects unsafe ports, modes, media caps, and push environments" do
    invalid_configs = [
      {[port: 0], ~r/mobile.port/},
      {[mode: :gateway], ~r/mobile.mode/},
      {[iroh: "yes"], ~r/mobile.iroh/},
      {[bind: "0.0.0"], ~r/mobile.bind/},
      {[bind: "localhost"], ~r/mobile.bind/},
      {[max_media_bytes: -1], ~r/mobile.max_media_bytes/},
      {[media_store_max_bytes: 0], ~r/mobile.media_store_max_bytes/},
      {[push: [environment: "staging"]], ~r/mobile.push.environment/}
    ]

    for {mobile, message} <- invalid_configs do
      snapshot = %{fermix_core: [], fermix_channels: [mobile: mobile], fermix_web: []}
      assert_raise ArgumentError, message, fn -> ConfigStore.persistable_snapshot(snapshot) end
    end
  end

  test "apply_snapshot merges mobile settings over compile defaults" do
    Application.put_env(:fermix_channels, :mobile,
      enabled: false,
      mode: :listener,
      port: 4_031,
      streaming: "draft"
    )

    assert :ok =
             ConfigStore.apply_snapshot(%{
               fermix_core: [],
               fermix_channels: [mobile: [enabled: true, port: 4_032]],
               fermix_web: []
             })

    mobile = Application.fetch_env!(:fermix_channels, :mobile)
    assert mobile[:enabled] == true
    assert mobile[:port] == 4_032
    assert mobile[:mode] == :listener
    assert mobile[:streaming] == "draft"
  end

  describe "[fermix_channels.imessage] (M54 §11)" do
    setup do
      previous = Application.fetch_env(:fermix_channels, :imessage)
      tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("config-store-imessage")
      System.put_env("FERMIX_HOME", tmp_home)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:fermix_channels, :imessage, value)
          :error -> Application.delete_env(:fermix_channels, :imessage)
        end

        FermixTestSupport.SafeRm.rm_rf!(tmp_home)
      end)

      %{home: tmp_home}
    end

    test "a full section loads with every handle normalized", %{home: home} do
      write_config!(home, """
      [fermix_channels.imessage]
      enabled = true
      owner_user_id = "+1 (555) 123-4567"
      allowed_sender_ids = ["Friend@Example.com"]
      command_allowlist = ["+15551234567"]
      streaming = "block"
      """)

      assert {:ok, loaded} = ConfigStore.load_runtime_config(macos?: true)

      assert Keyword.fetch!(loaded.fermix_channels, :imessage) == [
               enabled: true,
               owner_user_id: "+15551234567",
               allowed_sender_ids: ["friend@example.com"],
               command_allowlist: ["+15551234567"],
               streaming: "block"
             ]
    end

    test "an absent section is no override at all", %{home: home} do
      write_config!(home, "[fermix_core.agent]\nname = \"fermix\"\n")

      assert {:ok, loaded} = ConfigStore.load_runtime_config()
      assert Keyword.fetch!(loaded.fermix_channels, :imessage) == []
    end

    # The helper derives the account when the recipients are confirmed, so the
    # key an older build wrote is refused by name rather than silently ignored.
    test "a posture key is refused as no longer used", %{home: home} do
      for posture <- ["dedicated_account", "own_account"] do
        write_config!(home, """
        [fermix_channels.imessage]
        enabled = true
        posture = "#{posture}"
        owner_user_id = "+15551234567"
        """)

        assert_raise ArgumentError,
                     ~r/fermix_channels\.imessage\.posture is no longer used/,
                     fn ->
                       ConfigStore.load_runtime_config(macos?: true)
                     end
      end
    end

    test "an enabled section needs no account choice, and guests load beside any owner", %{
      home: home
    } do
      write_config!(home, """
      [fermix_channels.imessage]
      enabled = true
      owner_user_id = "me@example.com"
      allowed_sender_ids = ["friend@example.com"]
      """)

      assert {:ok, loaded} = ConfigStore.load_runtime_config(macos?: true)

      assert Keyword.fetch!(loaded.fermix_channels, :imessage) == [
               enabled: true,
               owner_user_id: "me@example.com",
               allowed_sender_ids: ["friend@example.com"]
             ]
    end

    test "every silent misconfiguration refuses the load and names its key", %{home: home} do
      refusals = [
        # M53 OWN-2: an unquoted number is a TOML integer and has already lost
        # its `+`; it refuses rather than being stringified.
        {~s(owner_user_id = 15551234567),
         ~r/fermix_channels\.imessage\.owner_user_id must be a quoted string/},
        {~s(allowed_sender_ids = [15551234567]),
         ~r/fermix_channels\.imessage\.allowed_sender_ids/},
        # iMessage cannot edit a sent message, so there is no draft to stream.
        {~s(streaming = "draft"), ~r/fermix_channels\.imessage\.streaming/},
        {~s(enabled = "yes"), ~r/fermix_channels\.imessage\.enabled/}
      ]

      for {body, message} <- refusals do
        write_config!(home, "[fermix_channels.imessage]\n" <> body <> "\n")

        assert_raise ArgumentError, message, fn ->
          ConfigStore.load_runtime_config(macos?: true)
        end
      end
    end

    # M97 §6.4: a home that moved to a server keeps its iMessage section, and
    # runs it through the Mac that carries Messages.
    test "an enabled section loads off a Mac, owner and guests kept", %{home: home} do
      write_config!(home, """
      [fermix_channels.imessage]
      enabled = true
      owner_user_id = "+15551234567"
      allowed_sender_ids = ["friend@example.com"]
      """)

      assert {:ok, loaded} = ConfigStore.load_runtime_config(macos?: false)
      section = Keyword.fetch!(loaded.fermix_channels, :imessage)
      assert section[:enabled] == true
      assert section[:owner_user_id] == "+15551234567"
      assert section[:allowed_sender_ids] == ["friend@example.com"]
    end

    test "a disabled section loads off a Mac", %{home: home} do
      write_config!(home, """
      [fermix_channels.imessage]
      enabled = false
      owner_user_id = "+15551234567"
      """)

      assert {:ok, loaded} = ConfigStore.load_runtime_config(macos?: false)
      assert Keyword.fetch!(loaded.fermix_channels, :imessage)[:enabled] == false
    end

    # The config round-trips rule: seeded with the normalized app-env shapes,
    # the normalized handles and the streaming word, saved as setup saves,
    # loaded back.
    test "save→load round-trips the normalized app-env shapes", %{home: home} do
      section = [
        enabled: true,
        owner_user_id: "+15551234567",
        allowed_sender_ids: ["friend@example.com"],
        command_allowlist: [],
        streaming: "block"
      ]

      snapshot = %{fermix_core: [], fermix_channels: [imessage: section], fermix_web: []}

      assert :ok = ConfigStore.save_snapshot(snapshot)
      contents = File.read!(Path.join(home, "config.toml"))
      assert contents =~ "[fermix_channels.imessage]"
      refute File.read!(Path.join(home, "machine.toml")) =~ "[fermix_channels.imessage]"
      refute contents =~ "posture"
      refute contents =~ ~r/\[fermix_channels\.imessage\][^\[]*mode =/

      assert {:ok, loaded} = ConfigStore.load_runtime_config(macos?: true)
      assert Keyword.fetch!(loaded.fermix_channels, :imessage) == section
    end

    test "apply_snapshot puts the section into the live snapshot" do
      Application.put_env(:fermix_channels, :imessage, enabled: false)

      assert :ok =
               ConfigStore.apply_snapshot(%{
                 fermix_core: [],
                 fermix_channels: [
                   imessage: [owner_user_id: "me@example.com"]
                 ],
                 fermix_web: []
               })

      live = Keyword.fetch!(ConfigStore.current_snapshot().fermix_channels, :imessage)
      assert live[:enabled] == false
      refute Keyword.has_key?(live, :posture)
      assert live[:owner_user_id] == "me@example.com"
    end

    # This Mac's own section (M97 §4).
    # The home's section (M97 §4): that the home uses iMessage, its owner
    # and its guests travel with it.
    defp write_config!(home, contents), do: File.write!(Path.join(home, "config.toml"), contents)
  end

  # `[fermix_channels.accessories]` (M91 Phase A): one switch, off when the
  # file says nothing. Seeded with the app-env shapes a save starts from, never
  # the file's spelling (the config round-trip pitfall). A load applies the
  # whole snapshot, so every key of the three apps it writes is restored.
  describe "[fermix_channels.accessories] (M91)" do
    setup do
      envs =
        Map.new([:fermix_core, :fermix_channels, :fermix_web], &{&1, Application.get_all_env(&1)})

      tmp_home = FermixTestSupport.SafeRm.make_tmp_dir!("config-store-accessories")
      System.put_env("FERMIX_HOME", tmp_home)

      on_exit(fn ->
        Enum.each(envs, fn {app, env} -> restore_app_env(app, env) end)
        FermixTestSupport.SafeRm.rm_rf!(tmp_home)
      end)

      # This computer's own section (M97 §4).
      %{config: Path.join(tmp_home, "machine.toml")}
    end

    test "save/load round-trips the switch, applies it, and clears it when turned off", ctx do
      unset = %{fermix_core: [agent: [name: "aira"]], fermix_channels: [], fermix_web: []}
      assert :ok = ConfigStore.save_snapshot(unset)
      refute File.read!(ctx.config) =~ "fermix_channels.accessories"
      assert {:ok, loaded} = ConfigStore.load_runtime_config()
      assert Keyword.fetch!(loaded.fermix_channels, :accessories) == []

      on = %{fermix_core: [], fermix_channels: [accessories: [enabled: true]], fermix_web: []}
      assert :ok = ConfigStore.save_snapshot(on)
      contents = File.read!(ctx.config)
      assert contents =~ "[fermix_channels.accessories]\nenabled = true\n"
      assert {:ok, loaded} = ConfigStore.load_runtime_config()
      assert Keyword.fetch!(loaded.fermix_channels, :accessories) == [enabled: true]
      assert :ok = ConfigStore.apply_snapshot(loaded)
      assert Application.get_env(:fermix_channels, :accessories) == [enabled: true]

      # A second save from the live snapshot, as setup makes it, is a fixed point.
      assert :ok = ConfigStore.save_snapshot(ConfigStore.current_snapshot())
      assert File.read!(ctx.config) =~ "[fermix_channels.accessories]\nenabled = true\n"
      assert {:ok, reloaded} = ConfigStore.load_runtime_config()
      assert Keyword.fetch!(reloaded.fermix_channels, :accessories) == [enabled: true]

      # Off is the default, so the file loses the section, and the apply
      # replaces application environment rather than merging into it: a merge
      # would leave the earlier `enabled: true` running.
      off = %{fermix_core: [], fermix_channels: [accessories: [enabled: false]], fermix_web: []}
      assert :ok = ConfigStore.save_snapshot(off)
      refute File.read!(ctx.config) =~ "fermix_channels.accessories"
      assert {:ok, loaded} = ConfigStore.load_runtime_config()
      assert Keyword.fetch!(loaded.fermix_channels, :accessories) == []
      assert :ok = ConfigStore.apply_snapshot(loaded)
      assert Application.get_env(:fermix_channels, :accessories) == []
    end

    test "a switch that is not true or false refuses the load by name", ctx do
      for value <- [~s("yes"), ~s("true"), "1"] do
        File.write!(ctx.config, "[fermix_channels.accessories]\nenabled = #{value}\n")

        assert_raise ArgumentError,
                     ~r/fermix_channels\.accessories\.enabled must be true or false/,
                     fn -> ConfigStore.load_runtime_config() end
      end
    end

    # A key a later phase adds must not refuse an older daemon's boot after a
    # rollback.
    test "a key this build does not know is ignored", ctx do
      File.write!(ctx.config, "[fermix_channels.accessories]\nenabled = true\nport = 4100\n")

      assert {:ok, loaded} = ConfigStore.load_runtime_config()
      assert Keyword.fetch!(loaded.fermix_channels, :accessories) == [enabled: true]
    end

    # The default lives in `Accessories.Config`, never in a compiled config: a
    # base pin would be what every environment and every save sees (the
    # env-gate pitfall).
    test "no compiled environment pins the section" do
      for env <- [:dev, :prod] do
        compiled =
          "../../../../../config/config.exs"
          |> Path.expand(__DIR__)
          |> Config.Reader.read!(env: env, target: :host)

        refute Keyword.has_key?(Keyword.get(compiled, :fermix_channels, []), :accessories),
               inspect(env)
      end
    end

    defp restore_app_env(app, env) do
      for {key, _value} <- Application.get_all_env(app),
          not Keyword.has_key?(env, key),
          do: Application.delete_env(app, key)

      Enum.each(env, fn {key, value} -> Application.put_env(app, key, value) end)
    end
  end

  test "channel streaming survives the load normalizers for every channel" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_channels.telegram]
    streaming = "block"

    [fermix_channels.whatsapp]
    streaming = "off"

    [fermix_channels.signal]
    streaming = "draft"
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config()

    telegram = Keyword.get(loaded.fermix_channels, :telegram, [])
    assert Keyword.get(telegram, :streaming) == "block"

    whatsapp = Keyword.get(loaded.fermix_channels, :whatsapp, [])
    assert Keyword.get(whatsapp, :streaming) == "off"

    signal = Keyword.get(loaded.fermix_channels, :signal, [])
    assert Keyword.get(signal, :streaming) == "draft"
  end

  test "load_runtime_config rejects an invalid channel streaming value from hand-edited TOML" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_channels.telegram]
    streaming = "blast"
    """)

    assert_raise ArgumentError, ~r/streaming/, fn ->
      ConfigStore.load_runtime_config()
    end
  end

  test "apply_snapshot writes personalization and agent into Application env" do
    Application.put_env(:fermix_core, :personalization, [])
    Application.put_env(:fermix_core, :agent, [])
    Application.put_env(:fermix_core, :compaction, [])

    ConfigStore.apply_snapshot(%{
      fermix_core: [
        personalization: [
          user_name: "Sujeeth",
          timezone: "Asia/Singapore",
          communication_style: "blunt"
        ],
        agent: [name: "aira"],
        compaction: [enabled: false, threshold: 0.5]
      ],
      fermix_channels: [],
      fermix_web: []
    })

    personalization = Application.get_env(:fermix_core, :personalization, [])
    agent = Application.get_env(:fermix_core, :agent, [])
    compaction = Application.get_env(:fermix_core, :compaction, [])

    assert Keyword.get(personalization, :user_name) == "Sujeeth"
    assert Keyword.get(personalization, :timezone) == "Asia/Singapore"
    assert Keyword.get(personalization, :communication_style) == "blunt"
    assert Keyword.get(agent, :name) == "aira"
    assert Keyword.get(compaction, :enabled) == false
    assert Keyword.get(compaction, :threshold) == 0.5
  end

  test "bootstrap_runtime_config hydrates Application env from the persisted TOML" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    Application.put_env(:fermix_core, :personalization, [])
    Application.put_env(:fermix_core, :agent, [])
    Application.put_env(:fermix_core, :jobs, [])
    Application.put_env(:fermix_channels, :telegram, [])

    :ok =
      ConfigStore.save_snapshot(%{
        fermix_core: [
          providers: [openai: [auth_mode: :api_key, api_key: "sk-x"]],
          personalization: [
            user_name: "Sujeeth",
            timezone: "Asia/Singapore",
            communication_style: "blunt"
          ],
          agent: [name: "aira"],
          jobs: [
            default_delivery_mode: "channel",
            default_delivery_target: [platform: "telegram", chat_id: "8217352118"]
          ]
        ],
        fermix_channels: [telegram: [enabled: true, mode: :webhook, bot_token: "bot-token"]],
        fermix_web: []
      })

    Application.put_env(:fermix_core, :personalization, [])
    Application.put_env(:fermix_core, :agent, [])
    Application.put_env(:fermix_core, :jobs, [])
    Application.put_env(:fermix_channels, :telegram, [])

    assert :ok = ConfigStore.bootstrap_runtime_config()

    personalization = Application.get_env(:fermix_core, :personalization, [])
    agent = Application.get_env(:fermix_core, :agent, [])
    jobs = Application.get_env(:fermix_core, :jobs, [])
    telegram = Application.get_env(:fermix_channels, :telegram, [])

    assert Keyword.get(personalization, :user_name) == "Sujeeth"
    assert Keyword.get(personalization, :timezone) == "Asia/Singapore"
    assert Keyword.get(personalization, :communication_style) == "blunt"
    assert Keyword.get(agent, :name) == "aira"
    assert Keyword.get(jobs, :default_delivery_mode) == "channel"

    assert Keyword.get(jobs, :default_delivery_target) == [
             platform: "telegram",
             chat_id: "8217352118"
           ]

    assert Keyword.get(telegram, :bot_token) == "bot-token"
    assert Keyword.get(telegram, :enabled) == true
  end

  test "save/load round-trips cron job default delivery config" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        providers: [openai: []],
        agent: [name: "fermix", provider: :openai_codex],
        jobs: [
          default_delivery_mode: "channel",
          default_delivery_target: [
            platform: "telegram",
            chat_id: "8217352118",
            thread_ts: "42"
          ],
          delivery_channels: %{"telegram" => FermixChannels.Channels.Telegram}
        ]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.jobs]"
    assert contents =~ ~s(default_delivery_mode = "channel")
    assert contents =~ "[fermix_core.jobs.default_delivery_target]"
    assert contents =~ ~s(platform = "telegram")
    assert contents =~ ~s(chat_id = "8217352118")
    assert contents =~ ~s(thread_ts = "42")
    refute contents =~ "delivery_channels"

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    jobs = Keyword.get(loaded.fermix_core, :jobs, [])

    assert Keyword.get(jobs, :default_delivery_mode) == "channel"

    assert Keyword.get(jobs, :default_delivery_target) == [
             platform: "telegram",
             chat_id: "8217352118",
             thread_ts: "42"
           ]
  end

  test "save/load round-trips the network readiness job flag" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        providers: [openai: []],
        agent: [name: "fermix"],
        jobs: [network_readiness_enabled: false]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "network_readiness_enabled = false"

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    jobs = Keyword.get(loaded.fermix_core, :jobs, [])

    assert Keyword.get(jobs, :network_readiness_enabled) == false
  end

  test "save/load round-trips the question about jobs that sign in" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    for value <- [false, true] do
      snapshot = %{
        fermix_core: [
          providers: [openai: []],
          agent: [name: "fermix"],
          jobs: [default_delivery_mode: "origin", confirm_sign_in_jobs: value]
        ],
        fermix_channels: [],
        fermix_web: []
      }

      assert :ok = ConfigStore.save_snapshot(snapshot)

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ "confirm_sign_in_jobs = #{value}"

      assert {:ok, loaded} = ConfigStore.load_runtime_config()
      jobs = Keyword.get(loaded.fermix_core, :jobs, [])

      assert Keyword.get(jobs, :confirm_sign_in_jobs) == value
      assert Keyword.get(jobs, :default_delivery_mode) == "origin"
    end
  end

  test "a home that never set the question about jobs that sign in loads without it" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.jobs]
    default_delivery_mode = "origin"
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    refute Keyword.has_key?(Keyword.get(loaded.fermix_core, :jobs, []), :confirm_sign_in_jobs)
  end

  test "save/load round-trips the setting for jobs with every tool" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    for value <- ["refuse", "ask"] do
      snapshot = %{
        fermix_core: [
          providers: [openai: []],
          agent: [name: "fermix"],
          jobs: [default_delivery_mode: "origin", every_tool_jobs: value]
        ],
        fermix_channels: [],
        fermix_web: []
      }

      assert :ok = ConfigStore.save_snapshot(snapshot)

      contents = File.read!(Path.join(tmp_home, "config.toml"))
      assert contents =~ ~s(every_tool_jobs = "#{value}")

      assert {:ok, loaded} = ConfigStore.load_runtime_config()
      jobs = Keyword.get(loaded.fermix_core, :jobs, [])

      assert Keyword.get(jobs, :every_tool_jobs) == value
      assert Keyword.get(jobs, :default_delivery_mode) == "origin"
    end
  end

  test "a home that never set jobs with every tool loads without the setting" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.jobs]
    default_delivery_mode = "origin"
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    refute Keyword.has_key?(Keyword.get(loaded.fermix_core, :jobs, []), :every_tool_jobs)
  end

  test "save/load round-trips per-channel command authorization config" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [providers: [openai: []], agent: [name: "fermix"]],
      fermix_channels: [
        telegram: [
          enabled: true,
          mode: :webhook,
          owner_user_id: "111",
          command_allowlist: ["222", "333"]
        ],
        signal: [owner_user_id: "+15550001111", command_allowlist: ["+15552223333"]]
      ],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ ~s(owner_user_id = "111")
    assert contents =~ ~s(command_allowlist = ["222", "333"])

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    channels = loaded.fermix_channels

    assert Keyword.get(channels[:telegram], :owner_user_id) == "111"
    assert Keyword.get(channels[:telegram], :command_allowlist) == ["222", "333"]
    assert Keyword.get(channels[:signal], :owner_user_id) == "+15550001111"
    assert Keyword.get(channels[:signal], :command_allowlist) == ["+15552223333"]
  end

  test "load preserves absent ingress allowlists for owner-user defaults" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_channels.telegram]
    enabled = true
    owner_user_id = "111"
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    telegram = loaded.fermix_channels[:telegram]

    refute Keyword.has_key?(telegram, :allowed_user_ids)
    assert Keyword.get(telegram, :owner_user_id) == "111"
  end

  test "bootstrap_runtime_config is a no-op when no TOML exists" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    System.put_env("FERMIX_HOME", tmp_home)

    Application.put_env(:fermix_core, :personalization, user_name: "preserved")

    assert :ok = ConfigStore.bootstrap_runtime_config()

    personalization = Application.get_env(:fermix_core, :personalization, [])
    assert Keyword.get(personalization, :user_name) == "preserved"
  end

  test "bootstrap_runtime_config persists provider selection under :agent" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    Application.put_env(:fermix_core, :agent, [])

    :ok =
      ConfigStore.save_snapshot(%{
        fermix_core: [
          providers: [openai: []],
          agent: [name: "fermix", provider: :openai_codex]
        ],
        fermix_channels: [],
        fermix_web: []
      })

    Application.put_env(:fermix_core, :agent, [])

    assert :ok = ConfigStore.bootstrap_runtime_config()

    agent = Application.get_env(:fermix_core, :agent, [])
    assert Keyword.get(agent, :provider) == :openai_codex
    assert Keyword.get(agent, :name) == "fermix"

    # And the openai block does NOT carry the provider key.
    openai = Application.get_env(:fermix_core, :providers, []) |> Keyword.get(:openai, [])
    refute Keyword.has_key?(openai, :provider)
  end

  test "save/load round-trips default_model and reasoning_effort across all three provider blocks" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        providers: [
          openai: [
            auth_mode: :api_key,
            api_key: "sk-x",
            default_model: "gpt-5.5",
            reasoning_effort: :high
          ],
          openai_codex: [
            default_model: "gpt-5.5",
            reasoning_effort: :xhigh,
            fast: true,
            store: true
          ],
          anthropic: [auth_mode: :api_key, api_key: "sk-ant", default_model: "claude-opus-4-8"]
        ],
        agent: [name: "fermix", provider: :openai_codex]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ "[fermix_core.providers.openai]"
    assert contents =~ ~s(default_model = "gpt-5.5")
    assert contents =~ ~s(reasoning_effort = "high")
    assert contents =~ "[fermix_core.providers.openai_codex]"
    assert contents =~ ~s(reasoning_effort = "xhigh")
    refute contents =~ "fast ="
    refute contents =~ "store ="
    assert contents =~ "[fermix_core.providers.anthropic]"
    assert contents =~ ~s(default_model = "claude-opus-4-8")

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    providers = Keyword.get(loaded.fermix_core, :providers, [])

    openai = Keyword.get(providers, :openai, [])
    assert Keyword.get(openai, :default_model) == "gpt-5.5"
    assert Keyword.get(openai, :reasoning_effort) == :high

    openai_codex = Keyword.get(providers, :openai_codex, [])
    assert Keyword.get(openai_codex, :default_model) == "gpt-5.5"
    assert Keyword.get(openai_codex, :reasoning_effort) == :xhigh
    refute Keyword.has_key?(openai_codex, :fast)
    refute Keyword.has_key?(openai_codex, :store)

    anthropic = Keyword.get(providers, :anthropic, [])
    assert Keyword.get(anthropic, :default_model) == "claude-opus-4-8"
    assert Keyword.get(anthropic, :api_key) == "sk-ant"
  end

  test "save/load round-trips auth_mode = :oauth for xai and anthropic" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    snapshot = %{
      fermix_core: [
        providers: [
          anthropic: [auth_mode: :oauth, default_model: "claude-opus-4-8"],
          xai: [auth_mode: :oauth, default_model: "grok-4.3"]
        ],
        agent: [name: "fermix", provider: :xai]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(snapshot)

    # OAuth mode must survive serialization (the snapshot is normalized on save).
    contents = File.read!(Path.join(tmp_home, "config.toml"))
    assert contents =~ ~s(auth_mode = "oauth")

    # ...and survive parsing back, so RouteResolver/doctor use the OAuth profile
    # instead of silently demanding an API key.
    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    providers = Keyword.get(loaded.fermix_core, :providers, [])

    assert providers |> Keyword.get(:anthropic, []) |> Keyword.get(:auth_mode) == :oauth
    assert providers |> Keyword.get(:xai, []) |> Keyword.get(:auth_mode) == :oauth
  end

  test "load_runtime_config migrates a persisted reasoning_effort = \"minimal\" to :low" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.providers.openai]
    reasoning_effort = "minimal"
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    openai = loaded.fermix_core |> Keyword.get(:providers, []) |> Keyword.get(:openai, [])
    assert Keyword.get(openai, :reasoning_effort) == :low
  end

  test "save_snapshot preserves dormant provider blocks when only one provider is updated" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)

    # Initial: all three providers configured.
    initial = %{
      fermix_core: [
        providers: [
          openai: [auth_mode: :api_key, api_key: "sk-x", default_model: "gpt-5.5"],
          openai_codex: [default_model: "gpt-5.5", reasoning_effort: :high],
          anthropic: [auth_mode: :api_key, api_key: "sk-ant", default_model: "claude-opus-4-8"]
        ],
        agent: [name: "fermix", provider: :openai]
      ],
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(initial)

    # User switches to anthropic. The save must keep openai + openai_codex blocks intact.
    {:ok, current} = ConfigStore.load_runtime_config()
    providers = Keyword.get(current.fermix_core, :providers, [])

    updated_anthropic =
      Keyword.put(Keyword.get(providers, :anthropic, []), :default_model, "claude-haiku-4-5")

    next_providers = Keyword.put(providers, :anthropic, updated_anthropic)

    next = %{
      fermix_core:
        Keyword.merge(
          current.fermix_core,
          providers: next_providers,
          agent: [name: "fermix", provider: :anthropic]
        ),
      fermix_channels: [],
      fermix_web: []
    }

    assert :ok = ConfigStore.save_snapshot(next)

    {:ok, reloaded} = ConfigStore.load_runtime_config()
    providers = Keyword.get(reloaded.fermix_core, :providers, [])

    # Anthropic was updated.
    assert Keyword.get(providers, :anthropic, [])[:default_model] == "claude-haiku-4-5"

    # Openai and openai_codex still intact.
    assert Keyword.get(providers, :openai, [])[:default_model] == "gpt-5.5"
    assert Keyword.get(providers, :openai, [])[:api_key] == "sk-x"
    assert Keyword.get(providers, :openai_codex, [])[:reasoning_effort] == :high
  end

  test "normalize_openai silently drops invalid reasoning_effort from hand-edited TOML" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.providers.openai]
    api_key = "sk-x"
    reasoning_effort = "absurd"
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config()

    openai =
      loaded.fermix_core
      |> Keyword.get(:providers, [])
      |> Keyword.get(:openai, [])

    refute Keyword.has_key?(openai, :reasoning_effort)
    assert Keyword.get(openai, :api_key) == "sk-x"
  end

  test "openrouter and ollama blocks round-trip through dump -> parse -> normalize" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.providers.openrouter]
    api_key = "sk-or-disk"
    base_url = "https://proxy.example/api/v1"
    default_model = "z-ai/glm-5.1"
    primary = true

    [fermix_core.providers.ollama]
    base_url = "http://localhost:11434/v1"
    default_model = "qwen3:32b"
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    providers = Keyword.get(loaded.fermix_core, :providers, [])

    assert Keyword.get(providers[:openrouter], :api_key) == "sk-or-disk"
    assert Keyword.get(providers[:openrouter], :base_url) == "https://proxy.example/api/v1"
    assert Keyword.get(providers[:openrouter], :primary) == true
    assert Keyword.get(providers[:ollama], :base_url) == "http://localhost:11434/v1"
    assert Keyword.get(providers[:ollama], :default_model) == "qwen3:32b"

    # Idempotent round-trip: save the loaded snapshot and reload byte-stable
    # provider blocks (secure_secrets: false keeps the plaintext fixture).
    assert :ok = ConfigStore.save_snapshot(loaded, secure_secrets: false)
    assert {:ok, reloaded} = ConfigStore.load_runtime_config()

    assert Keyword.get(reloaded.fermix_core, :providers) ==
             Keyword.get(loaded.fermix_core, :providers)
  end

  # `fermix setup --openai-base-url` and its two siblings write `base_url` into
  # the three hosted providers' blocks. Seeded with the shape a running daemon
  # holds (the atoms the loader makes), saved and read back unchanged.
  test "the openai, anthropic and xai blocks round-trip a base_url from the app-env shape" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    providers = Application.get_env(:fermix_core, :providers)
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    on_exit(fn -> restore_env(:fermix_core, :providers, providers) end)
    System.put_env("FERMIX_HOME", tmp_home)

    Application.put_env(:fermix_core, :providers,
      openai: [
        base_url: "http://127.0.0.1:18081/v1",
        default_model: "gpt-5.5",
        reasoning_effort: :high
      ],
      anthropic: [
        auth_mode: :api_key,
        base_url: "http://127.0.0.1:18080/v1",
        default_model: "claude-sonnet-5-5",
        reasoning_effort: :high,
        primary: true
      ],
      xai: [auth_mode: :oauth, base_url: "http://127.0.0.1:18082/v1", default_model: "grok-4.3"]
    )

    current = ConfigStore.current_snapshot()
    assert :ok = ConfigStore.save_snapshot(current)
    assert {:ok, loaded} = ConfigStore.load_runtime_config(resolve_secrets: false)
    providers = Keyword.fetch!(loaded.fermix_core, :providers)

    assert providers == Keyword.fetch!(current.fermix_core, :providers)
    assert providers[:openai][:base_url] == "http://127.0.0.1:18081/v1"
    assert providers[:anthropic][:base_url] == "http://127.0.0.1:18080/v1"
    assert providers[:xai][:base_url] == "http://127.0.0.1:18082/v1"
  end

  @config_exs Path.expand("../../../../../config/config.exs", __DIR__)

  # A compiled default under a persisted key would be written into every
  # config.toml by the next save, so the shipped openai block carries none.
  test "the shipped openai block seeds no base_url, so a save from it writes none" do
    shipped_openai =
      @config_exs
      |> Config.Reader.read!(env: :prod, target: :host)
      |> Keyword.fetch!(:fermix_core)
      |> Keyword.fetch!(:providers)
      |> Keyword.fetch!(:openai)

    persisted =
      ConfigStore.persistable_snapshot(%{
        fermix_core: [providers: [openai: shipped_openai]],
        fermix_channels: [],
        fermix_web: []
      })

    refute Keyword.has_key?(persisted.fermix_core[:providers][:openai], :base_url)
  end

  test "a venice block round-trips through dump -> parse -> normalize" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.providers.venice]
    api_key = "vk-disk"
    base_url = "https://api.venice.ai/api/v1"
    default_model = "grok-4-6"
    primary = true
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    providers = Keyword.get(loaded.fermix_core, :providers, [])

    assert Keyword.get(providers[:venice], :api_key) == "vk-disk"
    assert Keyword.get(providers[:venice], :base_url) == "https://api.venice.ai/api/v1"
    assert Keyword.get(providers[:venice], :default_model) == "grok-4-6"
    assert Keyword.get(providers[:venice], :primary) == true

    assert :ok = ConfigStore.save_snapshot(loaded, secure_secrets: false)
    assert {:ok, reloaded} = ConfigStore.load_runtime_config()

    assert Keyword.get(reloaded.fermix_core, :providers) ==
             Keyword.get(loaded.fermix_core, :providers)
  end

  test "a vercel block round-trips through dump -> parse -> normalize" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.providers.vercel]
    api_key = "vck-disk"
    base_url = "https://ai-gateway.vercel.sh/v1"
    default_model = "spacexai/grok-4.7"
    primary = true
    """)

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    providers = Keyword.get(loaded.fermix_core, :providers, [])

    assert Keyword.get(providers[:vercel], :api_key) == "vck-disk"
    assert Keyword.get(providers[:vercel], :base_url) == "https://ai-gateway.vercel.sh/v1"
    assert Keyword.get(providers[:vercel], :default_model) == "spacexai/grok-4.7"
    assert Keyword.get(providers[:vercel], :primary) == true

    assert :ok = ConfigStore.save_snapshot(loaded, secure_secrets: false)
    assert {:ok, reloaded} = ConfigStore.load_runtime_config()

    assert Keyword.get(reloaded.fermix_core, :providers) ==
             Keyword.get(loaded.fermix_core, :providers)
  end

  test "rejects an api_key in the keyless ollama block from hand-edited TOML" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.providers.ollama]
    api_key = "nonsense"
    """)

    assert_raise ArgumentError, ~r/unknown key\(s\): api_key/, fn ->
      ConfigStore.load_runtime_config()
    end
  end

  test "rejects an unknown legacy agent provider from hand-edited TOML" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.agent]
    provider = "gemini"
    """)

    # M12 §2.3-1: an unknown provider used to silently normalize to nil and
    # boot on the default provider — the worst silent failure on record.
    assert_raise ArgumentError, ~r/provider = "gemini" is unknown/, fn ->
      ConfigStore.load_runtime_config()
    end
  end

  test "rejects unknown keys (auth_mode) in the openai block from hand-edited TOML" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.providers.openai]
    auth_mode = "oauth"
    api_key = "sk-x"
    """)

    # M12 §4: user-authored keys outside the descriptor allowlist raise at
    # the parse boundary instead of being silently dropped.
    assert_raise ArgumentError, ~r/unknown key\(s\): auth_mode/, fn ->
      ConfigStore.load_runtime_config()
    end
  end

  test "load_runtime_config rejects invalid compaction values from hand-edited TOML" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.compaction]
    enabled = "true"
    threshold = 1.2
    """)

    assert_raise ArgumentError, ~r/compaction/, fn ->
      ConfigStore.load_runtime_config()
    end
  end

  test "apply_snapshot puts all three provider blocks into Application env" do
    Application.put_env(:fermix_core, :providers, [])

    on_exit(fn -> Application.put_env(:fermix_core, :providers, []) end)

    ConfigStore.apply_snapshot(%{
      fermix_core: [
        providers: [
          openai: [auth_mode: :api_key, api_key: "sk-x", default_model: "gpt-5.5"],
          openai_codex: [default_model: "gpt-5.5", reasoning_effort: :high],
          anthropic: [auth_mode: :api_key, api_key: "sk-ant"]
        ]
      ],
      fermix_channels: [],
      fermix_web: []
    })

    providers = Application.get_env(:fermix_core, :providers, [])
    assert Keyword.get(providers, :openai, [])[:default_model] == "gpt-5.5"
    assert Keyword.get(providers, :openai_codex, [])[:reasoning_effort] == :high
    assert Keyword.get(providers, :anthropic, [])[:api_key] == "sk-ant"
  end

  test "bootstrap_runtime_config raises on legacy c4f02a4 layout (provider under [providers.openai])" do
    tmp_home =
      Path.join(System.tmp_dir!(), "fermix-config-store-#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(tmp_home) end)
    System.put_env("FERMIX_HOME", tmp_home)
    File.mkdir_p!(tmp_home)

    # Hand-write a TOML in the old c4f02a4 shape so we can prove the loader refuses it.
    File.write!(Path.join(tmp_home, "config.toml"), """
    [fermix_core.providers.openai]
    auth_mode = "oauth"
    provider = "openai_codex"
    """)

    err =
      assert_raise RuntimeError, fn ->
        ConfigStore.bootstrap_runtime_config()
      end

    assert err.message =~ "[fermix_core.providers.openai]"
    assert err.message =~ "[fermix_core.agent]"
  end
end
