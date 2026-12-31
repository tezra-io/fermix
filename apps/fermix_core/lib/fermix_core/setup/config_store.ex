defmodule FermixCore.Setup.ConfigStore do
  @moduledoc """
  Thin persisted setup store shared by web and CLI onboarding.

  Persists the runtime snapshot to `config.toml` under `FERMIX_HOME` (or the
  default `~/.fermix`), and this computer's own settings to `machine.toml`
  beside it (`Setup.MachineFile`), and owns the local workspace layout used by
  setup, health reporting, traces, and logs.
  """

  alias FermixCore.Accessories.Config, as: AccessoriesConfig
  alias FermixCore.Browser.Config, as: BrowserConfig
  alias FermixCore.BuildInfo
  alias FermixCore.Capabilities.MCP.Config, as: McpConfig
  alias FermixCore.Capabilities.MCP.OAuth.Grant, as: McpGrant
  alias FermixCore.Capabilities.MCP.Secrets, as: McpSecrets
  alias FermixCore.Capabilities.MCP.Supervisor, as: McpSupervisor
  alias FermixCore.Coding.Home.Service, as: CodingService
  alias FermixCore.ComputerHistory.Config, as: ComputerHistoryConfig
  alias FermixCore.Computers.Switches, as: ComputerSwitches
  alias FermixCore.ComputerUse.Config, as: ComputerUseConfig
  alias FermixCore.Cues.Config, as: CuesConfig
  alias FermixCore.Cues.SourceManager
  alias FermixCore.Harness.Config, as: HarnessConfig
  alias FermixCore.Home.Archive.ConfigText
  alias FermixCore.Home.Candidate
  alias FermixCore.Home.DesktopLink
  alias FermixCore.Home.Role
  alias FermixCore.Home.ServerSandbox
  alias FermixCore.Home.Snapshot.Config, as: SnapshotConfig
  alias FermixCore.IMessage
  alias FermixCore.Meetings.Config, as: MeetingsConfig
  alias FermixCore.Memory.CompactionConfig
  alias FermixCore.Net.Egress
  alias FermixCore.OpenLoops.Config, as: OpenLoopsConfig
  alias FermixCore.PhoneCalls.Config, as: PhoneCallsConfig
  alias FermixCore.Plugins.Dist.Lock
  alias FermixCore.Plugins.Registry, as: PluginRegistry
  alias FermixCore.Plugins.Retired
  alias FermixCore.Providers.Descriptor
  alias FermixCore.Providers.ReasoningEffort
  alias FermixCore.Realtime.Config, as: RealtimeConfig
  alias FermixCore.Sandbox.Config, as: SandboxConfig
  alias FermixCore.Sandbox.EnvHealth
  alias FermixCore.Setup.EngineOwner
  alias FermixCore.Setup.MachineFile
  alias FermixCore.Setup.RestartState
  alias FermixCore.Setup.SecretStore
  alias FermixCore.Setup.SecretWriter
  alias FermixCore.Setup.SettingsGeneration
  alias FermixCore.Setup.WebListener
  alias FermixCore.SkillCuration.Config, as: SkillCurationConfig
  alias FermixCore.Tools.Media.Registry, as: MediaRegistry
  alias FermixCore.Tools.PlaceSearch.Config, as: PlaceSearchConfig
  alias FermixCore.Trace.RetentionConfig, as: TraceRetentionConfig
  alias FermixCore.Transcription.Local.Packs, as: SpeechPacks
  alias FermixCore.Transcription.Registry, as: TranscriptionRegistry

  require Logger

  @workspace_dirs [
    workspace: "workspace",
    grants: "grants",
    bootstrap: "bootstrap",
    skills: "skills",
    plugins: "plugins",
    browser: "browser",
    journals: "journals",
    realtime: "realtime",
    mobile: "mobile",
    traces: "traces",
    logs: "logs"
  ]

  @dynamic_section_fields %{
    "auth_profile" => :auth_profile,
    "client_id" => :client_id,
    "client_secret" => :client_secret,
    "client_type" => :client_type,
    "enabled" => :enabled,
    "redirect_host" => :redirect_host,
    "redirect_port" => :redirect_port,
    "redirect_uri" => :redirect_uri,
    "region" => :region,
    "scope_profile" => :scope_profile,
    "unsupported" => :unsupported
  }

  @mobile_keys ~w(enabled iroh mode port bind advertise_mdns streaming max_media_bytes media_store_max_bytes push)
  @mobile_push_keys ~w(enabled team_id key_id key topic environment)
  # Always On's retired test switch (`retired_always_on/1`).
  @always_on ~w(fermix_core always_on)
  # The iMessage key an earlier build wrote, refused by name (`normalize_imessage/1`).
  @imessage_posture :posture
  # The values each value guard accepts (`settings_guards/0`): a channel's
  # streaming opt-in, the one iMessage refuses, Slack's and the phone
  # channel's modes, and the push environment.
  @streaming_values ~w(off draft block)
  @imessage_streaming_refused "draft"
  @slack_modes ~w(webhook socket)
  @mobile_modes ~w(listener)
  @push_environments ~w(development production)
  # The lists the lax readers read, which leave out a value they do not take
  # rather than refuse it: the same lists are their guards' domains, so a
  # newer file's value outside one is named and kept, never dropped unsaid.
  @web_search_backends ~w(duckduckgo tavily exa parallel brave perplexity firecrawl)a
  @channel_modes ~w(polling webhook gateway subprocess listener)a
  @delivery_modes ~w(none origin channel local)
  @auth_modes ~w(api_key oauth)a
  @booleans [true, false]
  @boolean_words ~w(true false)

  # What a writer that re-renders the file from its own parse says when the
  # file carries a section the renderer would drop.
  @web_port_remedy "Set the web listener port by editing config.toml."
  @mcp_remedy "Remove that section from config.toml, then change the server again."

  @type runtime_config :: %{
          fermix_core: keyword(),
          sandbox: keyword(),
          fermix_channels: keyword(),
          fermix_web: keyword()
        }

  @spec fermix_home() :: String.t()
  def fermix_home do
    # An empty string is truthy, so a bare `|| default` would NOT fall back —
    # it would leave fermix_home as "" and make every workspace path
    # cwd-relative (e.g. ./skills). Treat blank as unset.
    case System.get_env("FERMIX_HOME") do
      home when is_binary(home) and home != "" -> home
      _ -> Path.join(System.user_home!(), ".fermix")
    end
  end

  @spec path() :: String.t()
  def path, do: Path.join(fermix_home(), "config.toml")

  @spec workspace_paths() :: %{
          workspace: String.t(),
          grants: String.t(),
          bootstrap: String.t(),
          skills: String.t(),
          plugins: String.t(),
          browser: String.t(),
          journals: String.t(),
          realtime: String.t(),
          mobile: String.t(),
          traces: String.t(),
          logs: String.t()
        }
  def workspace_paths do
    Enum.into(@workspace_dirs, %{}, fn {name, dir} ->
      {name, Path.join(fermix_home(), dir)}
    end)
  end

  @spec memory_paths() :: %{database_path: String.t(), prompt_base_dir: String.t()}
  def memory_paths do
    %{
      database_path: Path.join(fermix_home(), "memory.db"),
      prompt_base_dir: Path.join(fermix_home(), "memory")
    }
  end

  @spec current_snapshot() :: runtime_config()
  def current_snapshot do
    providers = Application.get_env(:fermix_core, :providers, [])

    %{
      fermix_core: [
        providers: Enum.map(Descriptor.ids(), fn id -> {id, Keyword.get(providers, id, [])} end),
        personalization: Application.get_env(:fermix_core, :personalization, []),
        agent: Application.get_env(:fermix_core, :agent, []),
        jobs: Application.get_env(:fermix_core, :jobs, []),
        routing: Application.get_env(:fermix_core, :routing, []),
        compaction: Application.get_env(:fermix_core, :compaction, []),
        network: Application.get_env(:fermix_core, :network, []),
        harness: Application.get_env(:fermix_core, :harness, []),
        browser: Application.get_env(:fermix_core, :browser, []),
        skill_curation: Application.get_env(:fermix_core, :skill_curation, []),
        open_loops: Application.get_env(:fermix_core, :open_loops, []),
        trace_retention: Application.get_env(:fermix_core, :trace_retention, []),
        cues: Application.get_env(:fermix_core, :cues, []),
        memory: Application.get_env(:fermix_core, :memory, []),
        realtime: Application.get_env(:fermix_core, :realtime, []),
        phone_calls: Application.get_env(:fermix_core, :phone_calls, []),
        computer_use: Application.get_env(:fermix_core, :computer_use, []),
        computer_history: Application.get_env(:fermix_core, :computer_history, []),
        transcription: Application.get_env(:fermix_core, :transcription, []),
        meetings: Application.get_env(:fermix_core, :meetings, []),
        tools: Application.get_env(:fermix_core, :tools, []),
        plugins: Application.get_env(:fermix_core, :plugins, []),
        oauth: Application.get_env(:fermix_core, :oauth, %{}),
        plugin_secrets: Application.get_env(:fermix_core, :plugin_secrets, %{}),
        profile: Application.get_env(:fermix_core, :profile, "general"),
        secret_store: Application.get_env(:fermix_core, :secret_store, :keyring),
        engine: Application.get_env(:fermix_core, :engine, []),
        snapshots: Application.get_env(:fermix_core, :snapshots, []),
        computer: Application.get_env(:fermix_core, :computer, [])
      ],
      sandbox: Application.get_env(:fermix_core, :sandbox, SandboxConfig.default()),
      fermix_channels: [
        telegram: Application.get_env(:fermix_channels, :telegram, []),
        whatsapp: Application.get_env(:fermix_channels, :whatsapp, []),
        discord: Application.get_env(:fermix_channels, :discord, []),
        slack: Application.get_env(:fermix_channels, :slack, []),
        signal: Application.get_env(:fermix_channels, :signal, []),
        acp: Application.get_env(:fermix_channels, :acp, []),
        mobile: Application.get_env(:fermix_channels, :mobile, []),
        imessage: Application.get_env(:fermix_channels, :imessage, []),
        accessories: Application.get_env(:fermix_channels, :accessories, [])
      ],
      fermix_web: Application.get_env(:fermix_web, :listener, [])
    }
    |> persistable_snapshot()
  end

  @doc """
  Reads and normalizes the settings file and the machine file beside it, each
  setting from its own file only (`MachineFile.join/2`).

  A value a normalizer refuses raises with the key named. An enabled
  `[fermix_channels.imessage]` loads on any host (M97 §6.4): a home that moved
  to a server keeps it there and runs it through the Mac that carries
  Messages, and the channel registry decides whether this engine can run it.
  """
  @spec load_runtime_config(keyword()) :: {:ok, runtime_config()} | {:error, term()}
  def load_runtime_config(opts \\ []) do
    with {:ok, snapshot, _retired} <- read_runtime_config(opts), do: {:ok, snapshot}
  end

  # The settings as `load_runtime_config/1` reads them, with the sentence for
  # each setting a build retired that the files carried: the normalizer that
  # drops one names it, as data (`normalize_document/1`). Only the boot read
  # keeps them (`bootstrap_runtime_config/1`); every other load, the ones the
  # setup state, the model routing and the doctor repeat on every poll among
  # them, names nothing.
  defp read_runtime_config(opts) do
    with {:ok, config} <- read_named(path()),
         {:ok, machine} <- read_named(MachineFile.path(fermix_home())) do
      loaded(config, machine, opts)
    end
  end

  @doc """
  Names, once each at warning, the settings this build retired that the boot
  read found in the settings files and dropped (`bootstrap_runtime_config/1`),
  and those a newer Fermix wrote that it ran without
  (`SettingsGeneration.notice/3`), and forgets them, so a second call names
  nothing. No load names them. Each engine process calls it once, where its logging is
  in place: an app engine or a source boot once its tree has started
  (`FermixCore.Application`), and every process of a packaged binary in
  `Fermix.CLI.main/1`, after a verb's tree where it starts one. It reads no
  file, so it cannot fail.
  """
  @spec say_retired_settings() :: :ok
  def say_retired_settings do
    retired = Application.get_env(:fermix_core, :retired_settings, [])
    Application.delete_env(:fermix_core, :retired_settings)
    Enum.each(retired, &Logger.warning/1)
  end

  # The settings are two files, so one that cannot be read is named
  # (`{:config, file, reason}`, `load_error_sentence/1`).
  defp read_named(file) do
    case read_settings(file) do
      {:error, reason} -> {:error, {:config, file, reason}}
      read -> read
    end
  end

  # Neither file: the in-memory defaults of a home nobody set up.
  defp loaded(:absent, :absent, _opts), do: {:ok, empty_runtime_config(), []}

  # `join/2` takes only this machine's keys from the machine file, so the
  # machine file's own coding-agent and browser tables are checked here (M98
  # D5, M97 D28d): any other key there would otherwise be dropped without a
  # word. The `[mcp.*]` blocks have their own reader, which drops a retired
  # one and names it from the same text (`McpConfig.retired_notices/1`).
  defp loaded(config, machine, opts) do
    {machine, machine_newer} = known_document(text(machine), "machine.toml")
    {home, home_newer} = known_document(text(config), "config.toml")
    harness = get_in(machine, ["fermix_core", "harness"])
    :ok = HarnessConfig.machine_file!(harness)
    :ok = BrowserConfig.machine_file!(get_in(machine, ["fermix_core", "browser"]))
    document = MachineFile.join(home, machine)
    {snapshot, retired} = normalize_document(document)
    snapshot = if new?(home), do: with_new_home(snapshot), else: snapshot
    {snapshot, machine_retired} = with_machine_history(snapshot, machine)
    newer = Enum.reject([home_newer, machine_newer], &is_nil/1)
    machine_retired = machine_retired ++ HarnessConfig.retired_notices("machine.toml", harness)
    retired = newer ++ retired ++ machine_retired ++ McpConfig.retired_notices(text(config))

    with {:ok, checked} <- platform_checked(snapshot, opts),
         do: {:ok, checked, Enum.uniq(retired)}
  end

  # What the settings of a new home start with, also where a switch of this
  # computer's was written alone already (`put_machine_table/4`).
  defp with_new_home(snapshot) do
    harness = Keyword.merge(HarnessConfig.new_home(), core_section(snapshot, :harness))
    put_core(snapshot, :harness, harness)
  end

  @doc """
  Whether the home at `home` is new: whether it holds no setting anybody chose yet,
  the first of which its engine's first start saves (`Setup.HomeSeeder`). Its
  `config.toml` is not there, or holds only what comes there without one: the port of a
  service install (`put_web_port/2`, whose renderer adds the voice section's
  defaults) and the role of a join that was cancelled (`put_engine_role/2`). A
  computer whose home is on its server has no new home. A file that does not
  decode raises.
  """
  @spec new_home?(Path.t()) :: {:ok, boolean()} | {:error, term()}
  def new_home?(home) when is_binary(home) and home != "" do
    with {:ok, contents} <- read_named(home_document_path(home)),
         do: {:ok, contents |> text() |> decode_document() |> new?()}
  end

  defp new?(config) when is_map(config) do
    {core, others} = Map.pop(config, "fermix_core", %{})
    core = Map.drop(core, ["settings", "realtime"])
    core = if core["engine"] == %{"role" => "primary"}, do: Map.delete(core, "engine"), else: core
    core == %{} and Map.delete(others, "fermix_web") == %{}
  end

  # The machine file's own `[fermix_core.computer_history]` (M97 §4): its keys
  # checked, and its `summarizer`, which says only "local", held beside the
  # home's route as `machine_summarizer` (`ComputerHistoryConfig.machine_file/1`),
  # with the sentence for each retired key it carried, which that drops.
  defp with_machine_history(snapshot, machine) do
    table = get_in(machine, ["fermix_core", "computer_history"])
    own = ComputerHistoryConfig.machine_file(table)

    snapshot =
      update_in(
        snapshot,
        [:fermix_core, :computer_history],
        &ComputerHistoryConfig.normalize(&1 ++ own)
      )

    {snapshot, ComputerHistoryConfig.retired_notices(table)}
  end

  # A settings file as this build reads it (`SettingsGeneration.known/3`):
  # what a newer Fermix wrote taken out, with the sentence naming it (nil for
  # none), which only the boot read keeps.
  defp known_document(contents, file) do
    document = decode_document(contents)
    {known, left} = SettingsGeneration.known(document, file)
    {known, SettingsGeneration.notice(file, SettingsGeneration.stamp(document), left)}
  end

  defp read_settings(file) do
    case File.read(file) do
      {:ok, contents} -> {:ok, contents}
      {:error, :enoent} -> {:ok, :absent}
      {:error, reason} -> {:error, reason}
    end
  end

  defp text(:absent), do: ""
  defp text(contents) when is_binary(contents), do: contents

  @doc """
  Moves this computer's own settings out of `home`'s `config.toml` into its
  `machine.toml` (M97 §4, `MachineFile.migration/3`): the machine file is
  written first and `config.toml` loses them after, each write atomic, under
  the config lock. Run at every boot before any setting is read
  (`bootstrap_runtime_config/1`, which `config/runtime.exs` calls for the
  daemon and every CLI verb alike), so a boot stopped between the writes is
  finished by the next. A home that is not there yet has nothing to move,
  and neither has one whose `config.toml` or `machine.toml` a newer Fermix
  saved (stamped above `SettingsGeneration.generation/0`): that Fermix placed
  each key where it reads it, and this build reads both files as they are.
  The machine file's write also rewrites this computer's switches where an
  engine before M97 D27 wrote them (`Computers.Switches.upgrade/2`), once,
  and logs it once; an old key whose value is not a boolean stops the boot
  by name, with nothing written.

  A home the Mac app manages (its `engine-owner.json` names the app, whose
  bundle is still there: `EngineOwner.app_managed_marker?/1`) is migrated by
  an app engine only: there the app's own engine moves the settings, at its
  first start on a release that reads `machine.toml`. Any other engine (a
  formula binary, a source checkout) refuses by name a migration that would
  write anything there, `{:app_managed, home}`, and takes no lock; one with
  nothing to move goes on. `opts`: `:server?`, whether this machine is an
  Always On server, in place of `Home.Candidate.server?/1`, `:app_engine?`
  in place of `BuildInfo.app_engine?/0`, and `:bundle_exists?` for the
  marker (tests).
  """
  @spec migrate_machine_file(Path.t(), keyword()) :: :ok | {:error, term()}
  def migrate_machine_file(home, opts \\ [])
      when is_binary(home) and home != "" and is_list(opts) do
    if File.dir?(home), do: migrate_home(home, opts), else: :ok
  end

  defp migrate_home(home, opts) do
    server? = Keyword.get_lazy(opts, :server?, fn -> Candidate.server?(home) end)

    if app_managed_elsewhere?(home, opts),
      do: refuse_if_pending(home, server?),
      else: with_config_lock(home, fn -> migrate_locked(home, server?) end)
  end

  @doc """
  Whether a boot of the Mix environment `env` may name its home as
  `fermix_home` (`FERMIX_HOME`, nil or blank when unset) says: a source
  checkout (`:dev`) never falls back to the installed home, so it needs the
  variable, and refuses with the sentence that says so; every other build
  defaults as `fermix_home/0` does. `config/runtime.exs` asks before the
  configuration is read or anything is written.
  """
  @spec source_home(atom(), String.t() | nil) :: :ok | {:error, String.t()}
  def source_home(:dev, fermix_home) when fermix_home in [nil, ""],
    do:
      {:error,
       "this is a Fermix source checkout, which never uses the installed home by default. " <>
         "Set FERMIX_HOME to the home it should use: a new temporary folder, or " <>
         "~/.fermix-dev for the development daemon."}

  def source_home(env, fermix_home)
      when is_atom(env) and (is_nil(fermix_home) or is_binary(fermix_home)),
      do: :ok

  defp app_managed_elsewhere?(home, opts) do
    not Keyword.get_lazy(opts, :app_engine?, &BuildInfo.app_engine?/0) and
      EngineOwner.app_managed_marker?([home: home] ++ Keyword.take(opts, [:bundle_exists?]))
  end

  # What the migration would write, read without the lock: nothing, or a
  # refusal naming the home the app's engine migrates.
  defp refuse_if_pending(home, server?) do
    with {:ok, config} <- read_named(home_document_path(home)),
         {:ok, machine} <- read_named(MachineFile.path(home)) do
      if newer_settings?(config, machine),
        do: :ok,
        else: refuse_pending(home, text(config), machine, server?)
    end
  end

  defp refuse_pending(home, config, machine, server?) do
    homeward = MachineFile.homeward(config, machine)
    machine = homeward.machine || machine
    plan = MachineFile.migration(homeward.config || config, machine, server?)

    with {:ok, switches} <- upgraded_switches(home, plan.machine || machine) do
      writes = [homeward.config, homeward.machine, plan.machine, plan.config, switches.machine]
      if Enum.all?(writes, &is_nil/1), do: :ok, else: {:error, {:app_managed, home}}
    end
  end

  defp migrate_locked(home, server?) do
    with {:ok, config} <- read_named(home_document_path(home)),
         {:ok, machine} <- read_named(MachineFile.path(home)) do
      if newer_settings?(config, machine),
        do: :ok,
        else: move_locked(home, text(config), machine, server?)
    end
  end

  defp move_locked(home, config, machine, server?) do
    with {:ok, config, machine} <- homeward(home, config, machine),
         plan = MachineFile.migration(config, machine, server?),
         {:ok, switches} <- upgraded_switches(home, plan.machine || machine),
         :ok <- write_moved(MachineFile.path(home), switches.machine || plan.machine),
         :ok <- write_moved(home_document_path(home), plan.config),
         :ok <- record_server_sandbox(home, plan) do
      log_notice(switches.notice)
      log_notice(MachineFile.notice(plan))
    end
  end

  # A file a newer Fermix stamped holds each key where that Fermix reads it,
  # so the boot moves nothing while either file is newer: this build then
  # reads both as the settings generation says (`SettingsGeneration.known/2`),
  # running without what it does not hold in each, and the newer engine finds
  # every key where it left it.
  defp newer_settings?(config, machine) do
    Enum.any?([config, machine], fn contents ->
      SettingsGeneration.stamp(decode_document(text(contents))) > SettingsGeneration.generation()
    end)
  end

  # This computer's switches as an engine before M97 D27 wrote them,
  # rewritten in the machine file's one write (`Computers.Switches.upgrade/2`),
  # which treats a computer linked to its server (its link file present)
  # apart from one that is its own home.
  defp upgraded_switches(home, machine) do
    case ComputerSwitches.upgrade(machine, File.regular?(DesktopLink.path(home))) do
      {:error, sentence} -> {:error, {:config, MachineFile.path(home), sentence}}
      plan -> {:ok, plan}
    end
  end

  # The home's tables an earlier engine wrote into the machine file go back
  # to config.toml, which is written first (`MachineFile.homeward/2`).
  defp homeward(home, config, machine) do
    plan = MachineFile.homeward(config, machine)

    with :ok <- write_moved(home_document_path(home), plan.config),
         :ok <- write_moved(MachineFile.path(home), plan.machine) do
      if notice = MachineFile.homeward_notice(plan.moved), do: Logger.info(notice)
      {:ok, plan.config || config, plan.machine || machine}
    end
  end

  # A server that left out the settings it inherited records it once, for
  # its summary's notice (`Home.ServerSandbox`).
  defp record_server_sandbox(home, %{server_default?: true, removed: [_ | _]}),
    do: ServerSandbox.record(home, DateTime.utc_now())

  defp record_server_sandbox(_home, _plan), do: :ok

  # The migration moves keys from one file to the other, so each file it
  # writes is stamped as a save stamps it (`SettingsGeneration.stamped/3`):
  # with this build's generation, since it moves nothing out of a newer file
  # (`newer_settings?/2`).
  defp write_moved(_file, nil), do: :ok

  defp write_moved(file, text),
    do: write_atomic(file, SettingsGeneration.stamped(text, %{}, Path.basename(file)))

  defp log_notice(nil), do: :ok
  defp log_notice({:info, sentence}), do: Logger.info(sentence)
  defp log_notice({:warning, sentence}), do: Logger.warning(sentence)

  @doc """
  The machine settings `home`'s `config.toml` holds, by name
  (`MachineFile.strip/1`): ones written there by hand since the boot moved
  them, which no load reads (`MachineFile.join/2`). Only named, for a reload
  to say (`MachineFile.misplaced_notice/1`); `[]` when it holds none or does
  not exist.
  """
  @spec misplaced_machine_settings(Path.t()) ::
          {:ok, [String.t()]} | {:error, {:config, Path.t(), term()}}
  def misplaced_machine_settings(home) when is_binary(home) and home != "" do
    file = home_document_path(home)

    case read_settings(file) do
      {:ok, contents} -> {:ok, contents |> text() |> MachineFile.strip() |> elem(1)}
      {:error, reason} -> {:error, {:config, file, reason}}
    end
  end

  # Written beside the file and renamed over it, mode `0600`; a write that
  # fails removes what it left.
  defp write_atomic(file, text) do
    tmp = file <> ".tmp"

    with :ok <- File.write(tmp, text),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.rename(tmp, file) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(tmp)
        {:error, {:file, file, reason}}
    end
  end

  @doc """
  The `[fermix_core.engine]` section of the settings file under `home`, decoded
  with the file's own decoder and normalised alone (`Role.normalize/1`), so a
  bad value in any other section does not stop a caller that needs only the
  role: `[]` when the file does not exist, `{:config, path, reason}` when it
  cannot be read or its engine section cannot be decoded. For a caller that
  boots no engine (`FermixCore.Home.Role.admit_configured/1`).
  """
  @spec engine_config(Path.t()) :: {:ok, keyword()} | {:error, {:config, Path.t(), term()}}
  def engine_config(home) when is_binary(home) and home != "" do
    file = Path.join(home, "config.toml")

    case File.read(file) do
      {:ok, contents} -> decode_engine(contents, file)
      {:error, :enoent} -> {:ok, []}
      {:error, reason} -> {:error, {:config, file, reason}}
    end
  end

  # The decoder raises `BadMapError` for a key under a path that already holds a
  # value, and `Role.normalize/1` raises `ArgumentError` for an engine section it
  # refuses. Both are this file's fault, so both are named, never raised here.
  defp decode_engine(contents, file),
    do: decode_section(contents, file, "engine", &Role.normalize/1)

  @doc """
  The `[fermix_core.snapshots]` section of the settings file under `home`,
  decoded and normalised alone (`Snapshot.Config.normalize/1`), as
  `engine_config/1` reads the engine section: for `fermix home status` when no
  engine runs.
  """
  @spec snapshots_config(Path.t()) :: {:ok, keyword()} | {:error, {:config, Path.t(), term()}}
  def snapshots_config(home) when is_binary(home) and home != "" do
    file = Path.join(home, "config.toml")

    case File.read(file) do
      {:ok, contents} -> decode_section(contents, file, "snapshots", &SnapshotConfig.normalize/1)
      {:error, :enoent} -> {:ok, []}
      {:error, reason} -> {:error, {:config, file, reason}}
    end
  end

  @doc """
  What the settings file under `home` says of the owner and the agent, which
  a seed repeats in memory (`Prompt.SetupSeeder.setting_memories/2`): the
  `[fermix_core.personalization]` section as a map (`user_name`, `timezone`,
  `communication_style`) and `[fermix_core.agent] name`, each decoded and
  normalised alone, as `engine_config/1` reads the engine section; none of
  either when the file does not exist. For `FermixCore.Home.Join`, which may
  run with no engine.
  """
  @spec personalization_config(Path.t()) ::
          {:ok, %{personalization: map(), agent_name: String.t() | nil}}
          | {:error, {:config, Path.t(), term()}}
  def personalization_config(home) when is_binary(home) and home != "" do
    file = Path.join(home, "config.toml")

    case File.read(file) do
      {:ok, contents} -> decode_personalization(contents, file)
      {:error, :enoent} -> {:ok, %{personalization: %{}, agent_name: nil}}
      {:error, reason} -> {:error, {:config, file, reason}}
    end
  end

  defp decode_personalization(contents, file) do
    with {:ok, personalization} <-
           decode_section(contents, file, "personalization", &normalize_personalization/1),
         {:ok, agent} <- decode_section(contents, file, "agent", &normalize_agent/1) do
      {:ok, %{personalization: Map.new(personalization), agent_name: Keyword.get(agent, :name)}}
    end
  end

  @doc """
  One table of `home`'s `machine.toml` (`MachineFile`), decoded with the
  file's own decoder and not normalized: the table's string-keyed map, nil
  when the file or the table is absent, `{:config, path, reason}` when the
  file cannot be read. For a reader of one machine section with no engine
  tree, or of another home (`Computers.Switches.read/1`).
  """
  @spec machine_table(Path.t(), String.t()) ::
          {:ok, map() | nil} | {:error, {:config, Path.t(), term()}}
  def machine_table(home, table)
      when is_binary(home) and home != "" and is_binary(table) and table != "" do
    file = MachineFile.path(home)

    case File.read(file) do
      {:ok, contents} ->
        {:ok, contents |> known_table("machine.toml") |> get_in(String.split(table, "."))}

      {:error, :enoent} ->
        {:ok, nil}

      {:error, reason} ->
        {:error, {:config, file, reason}}
    end
  end

  @doc """
  Sets each `{key, raw}` of `pairs` in `table` of `home`'s `machine.toml`
  (`raw` the value's TOML text): in place, every other line of the file kept
  (`Home.Archive.ConfigText.put/4`), the file created with its header when it
  does not exist. Under the config lock, like every writer of the settings;
  written to a temporary file and renamed, mode `0600`, and this VM's own
  write to its own home is the new baseline (`save_snapshot/2`). A pair of
  `lacking` is set only where the table has no such key at the write.
  """
  @spec put_machine_table(Path.t(), String.t(), [pair], [pair]) :: :ok | {:error, term()}
        when pair: {String.t(), String.t()}
  def put_machine_table(home, table, pairs, lacking \\ [])
      when is_binary(home) and home != "" and is_binary(table) and table != "" and
             is_list(pairs) and is_list(lacking) do
    with_config_lock(home, fn -> write_machine_table(home, table, pairs, lacking) end)
  end

  @doc """
  Removes `table`, and every table beneath it, from `home`'s `machine.toml`,
  every other line of the file kept; a file or a table that is absent has
  nothing to remove. Under the config lock, as `put_machine_table/3`.
  """
  @spec drop_machine_table(Path.t(), String.t()) :: :ok | {:error, term()}
  def drop_machine_table(home, table)
      when is_binary(home) and home != "" and is_binary(table) and table != "" do
    with_config_lock(home, fn -> remove_machine_table(home, table) end)
  end

  defp remove_machine_table(home, table) do
    file = MachineFile.path(home)

    case File.read(file) do
      {:ok, text} ->
        dropped = ConfigText.drop_tables(text, table)

        with :ok <-
               write_atomic(
                 file,
                 SettingsGeneration.stamped(dropped, decode_document(text), "machine.toml")
               ),
             do: persisted_baseline(home)

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        {:error, {:config_unreadable, file, reason}}
    end
  end

  defp write_machine_table(home, table, pairs, lacking) do
    file = MachineFile.path(home)

    contents =
      case File.read(file) do
        {:ok, text} -> {:ok, text}
        {:error, :enoent} -> {:ok, MachineFile.header() <> "\n"}
        {:error, reason} -> {:error, {:config_unreadable, file, reason}}
      end

    with {:ok, text} <- contents,
         missing = Enum.filter(lacking, &(ConfigText.value(text, table, elem(&1, 0)) == :absent)),
         put =
           Enum.reduce(missing ++ pairs, text, fn {key, raw}, acc ->
             ConfigText.put(acc, table, key, raw)
           end),
         :ok <-
           write_atomic(
             file,
             SettingsGeneration.stamped(put, decode_document(text), "machine.toml")
           ) do
      persisted_baseline(home)
    end
  end

  defp decode_section(contents, file, section, normalize) do
    {:ok,
     contents |> known_table("config.toml") |> get_in(["fermix_core", section]) |> normalize.()}
  rescue
    error in [ArgumentError, BadMapError] -> {:error, {:config, file, Exception.message(error)}}
  end

  @doc """
  The sentence a load refusal is reported with: a file of the settings that
  could not be read, by its path and why; any other reason as its term.
  """
  @spec load_error_sentence(term()) :: String.t()
  def load_error_sentence({:config, file, reason}) when is_binary(file) and is_atom(reason),
    do: "#{file} could not be read: #{:file.format_error(reason)}."

  def load_error_sentence({:config, file, sentence})
      when is_binary(file) and is_binary(sentence),
      do: "#{file} could not be read: #{sentence} Fix it and start Fermix again."

  def load_error_sentence({:app_managed, home}) when is_binary(home),
    do:
      "#{home} is managed by Fermix.app, so only the app's engine moves this computer's " <>
        "settings into its machine.toml. Open Fermix.app, or set FERMIX_HOME to another home."

  def load_error_sentence(reason), do: inspect(reason)

  defp platform_checked(snapshot, opts), do: {:ok, maybe_resolve_keyring(snapshot, opts)}

  @spec realtime_configured?() :: boolean()
  def realtime_configured? do
    case File.read(path()) do
      {:ok, contents} -> section_present?(contents, ["fermix_core", "realtime"])
      {:error, _reason} -> false
    end
  end

  @doc """
  Writes the snapshot to the settings file and records it as this VM's baseline.

  The baseline is recorded HERE, not in the callers, because every writer is a
  write by this VM and the external-change comparison exists to name writes by
  something else. Two in-tree writers reach this function without going through
  a setup tail — the model-routing tool and the `/history` channel command — and
  a baseline recorded only in the tails made both of them look like an outside
  edit, which then refused every settings, secret, primary and plugin write in
  both doors until a reload.

  Recording is not gating: it changes what a later comparison is against, and
  never decides whether this write may happen. In a tree-less process there is
  no `RestartState` and the call is a no-op, so an out-of-process write is still
  detected by the daemon that did not make it.

  The `[mcp.*]` blocks are not in the snapshot: the file owns them (M74 §4), so
  they are read from the file this write replaces and written back with every
  key they held, except a retired `[mcp.inbound*]` block, which has no reader
  and is dropped (M73). A file that exists and cannot be read is refused rather
  than replaced, because replacing it would drop whatever it held.

  The whole read, change and write runs under the config lock, which every
  writer of the file takes, so a save never lands between an MCP server write's
  read and its write, whichever VM made either.

  This computer's own settings are written to `machine.toml` (`MachineFile`),
  first and atomically, and every other setting to `config.toml`. One of them no
  save changes: `claude_terminal_requests` of `[fermix_core.harness]` stays what
  the file says, whatever the snapshot holds, since its switch alone writes it.
  """
  @spec save_snapshot(runtime_config(), keyword()) :: :ok | {:error, term()}
  def save_snapshot(snapshot, opts \\ []) do
    with_config_lock(fermix_home(), fn -> write_snapshot(snapshot, opts) end)
  end

  @doc """
  `save_snapshot/2` for a save built on `base`, a snapshot read earlier, as a
  setup page's is, which may have gone stale while this computer's own
  settings changed elsewhere (M97 §4, §7.2): under the config lock, each
  machine table the save did not change (the same in `snapshot` and `base`)
  is taken from `machine.toml` as it is at the write, so a save writes only
  the machine tables it changed and never turns a switch back, loosens the
  sandbox or starts the recorder. Answers the snapshot it wrote, which is
  what the caller applies.
  """
  @spec save_changes(runtime_config(), runtime_config(), keyword()) ::
          {:ok, runtime_config()} | {:error, term()}
  def save_changes(snapshot, base, opts \\ [])
      when is_map(snapshot) and is_map(base) and is_list(opts) do
    with_config_lock(fermix_home(), fn ->
      with {:ok, current} <- load_runtime_config(resolve_secrets: false),
           written = machine_rebased(snapshot, base, current),
           :ok <- write_snapshot(written, opts) do
        {:ok, written}
      end
    end)
  end

  # The machine tables `dump_machine/1` writes, each as a snapshot holds it.
  @machine_parts [
    :sandbox,
    :computer_use,
    :computer_history,
    :computer,
    :harness,
    :browser,
    :dev_local,
    :accessories
  ]

  defp machine_rebased(snapshot, base, current) do
    Enum.reduce(@machine_parts, snapshot, fn part, acc ->
      if machine_part(snapshot, part) == machine_part(base, part),
        do: put_machine_part(acc, part, machine_part(current, part)),
        else: acc
    end)
  end

  defp machine_part(snapshot, :sandbox), do: Map.get(snapshot, :sandbox)

  defp machine_part(snapshot, :dev_local),
    do: snapshot |> core_section(:plugins) |> Keyword.get(:dev_local)

  defp machine_part(snapshot, :accessories),
    do: snapshot |> Map.get(:fermix_channels, []) |> Keyword.get(:accessories)

  # The history section is split by key: its machine keys are every one the
  # home's are not (`ComputerHistoryConfig.home_keyword/1`).
  defp machine_part(snapshot, :computer_history) do
    block = core_section(snapshot, :computer_history)
    home = Keyword.keys(ComputerHistoryConfig.home_keyword(block))
    Enum.reject(block, fn {key, _value} -> key in home end)
  end

  # The coding agents' table is split by key too (M98 D5), and compared as
  # the machine file holds it: an approval no page gave is off, so a form
  # that clears the key is no change.
  defp machine_part(snapshot, :harness),
    do: snapshot |> core_section(:harness) |> HarnessConfig.machine_keyword()

  # The browser's table is this machine's whole (M97 D28d), compared as the
  # machine file holds it: how tasks run, when no page set it, is the default
  # the file writes, so a form that leaves it out is no change.
  defp machine_part(snapshot, :browser),
    do: snapshot |> core_section(:browser) |> BrowserConfig.to_keyword()

  defp machine_part(snapshot, key), do: snapshot |> Map.get(:fermix_core, []) |> Keyword.get(key)

  defp put_machine_part(snapshot, :sandbox, nil), do: Map.delete(snapshot, :sandbox)
  defp put_machine_part(snapshot, :sandbox, value), do: Map.put(snapshot, :sandbox, value)

  defp put_machine_part(snapshot, :dev_local, value) do
    plugins = snapshot |> core_section(:plugins) |> put_or_delete(:dev_local, value)
    put_core(snapshot, :plugins, plugins)
  end

  defp put_machine_part(snapshot, :accessories, value) do
    channels = snapshot |> Map.get(:fermix_channels, []) |> put_or_delete(:accessories, value)
    Map.put(snapshot, :fermix_channels, channels)
  end

  defp put_machine_part(snapshot, :computer_history, machine) do
    home = ComputerHistoryConfig.home_keyword(core_section(snapshot, :computer_history))
    put_core(snapshot, :computer_history, home ++ machine)
  end

  defp put_machine_part(snapshot, :harness, machine) do
    home = HarnessConfig.home_keyword(core_section(snapshot, :harness))
    put_core(snapshot, :harness, home ++ machine)
  end

  defp put_machine_part(snapshot, key, value),
    do:
      Map.put(
        snapshot,
        :fermix_core,
        put_or_delete(Map.get(snapshot, :fermix_core, []), key, value)
      )

  defp core_section(snapshot, key),
    do: snapshot |> Map.get(:fermix_core, []) |> Keyword.get(key, [])

  defp put_core(snapshot, key, value),
    do:
      Map.put(
        snapshot,
        :fermix_core,
        Keyword.put(Map.get(snapshot, :fermix_core, []), key, value)
      )

  defp put_or_delete(keyword, key, nil), do: Keyword.delete(keyword, key)
  defp put_or_delete(keyword, key, value), do: Keyword.put(keyword, key, value)

  defp write_snapshot(snapshot, opts) do
    with {:ok, contents} <- read_home_document(fermix_home()),
         {:ok, machine} <- read_machine_document(fermix_home()),
         mcp = mcp_document(contents),
         {_home_only, dropped} = MachineFile.strip(contents),
         {:ok, persisted} <- persisted_snapshot(snapshot, opts),
         persisted = with_harness_switches(persisted, machine),
         :ok <- File.mkdir_p(fermix_home()),
         :ok <- ensure_workspace(),
         :ok <-
           write_atomic(
             MachineFile.path(fermix_home()),
             carried(dump_machine(persisted), machine, "machine.toml")
           ),
         :ok <-
           File.write(
             path(),
             carried(dump_snapshot(Map.put(persisted, :mcp, mcp)), contents, "config.toml")
           ) do
      :ok = said_dropped(dropped)
      RestartState.record_persisted_baseline()
    end
  end

  # A harness's switch, such as whether a terminal's Claude Code asks Fermix for an
  # approval too, is its own process's alone to write (`HarnessConfig.switch_keys/0`),
  # and a snapshot may be older than that process's last write: a save writes back what
  # the file it replaces says.
  defp with_harness_switches(persisted, machine) do
    table = known_table(machine, "machine.toml")

    harness =
      for key <- HarnessConfig.switch_keys(), reduce: core_section(persisted, :harness) do
        block ->
          stored = get_in(table, ["fermix_core", "harness", Atom.to_string(key)])
          put_or_delete(block, key, stored)
      end

    put_core(persisted, :harness, harness)
  end

  # A file a save renders, `file` by name, with what a newer Fermix wrote in
  # the file it replaces kept and the generation stamped
  # (`SettingsGeneration.carried/5`), against what this build renders for
  # that file unchanged.
  defp carried(rendered, previous, file) do
    SettingsGeneration.carried(
      rendered,
      previous,
      decode_document(previous),
      fn -> unchanged(previous, file) end,
      file
    )
  end

  # A settings file as a save that changed nothing renders it again.
  defp unchanged(previous, "config.toml"),
    do: render_document(parse_document(previous), McpConfig.document(previous))

  defp unchanged(previous, "machine.toml"),
    do: previous |> parse_machine() |> persistable_snapshot() |> dump_machine()

  # The machine file a save replaces, "" when there is none. One that cannot
  # be read is refused rather than replaced, as `config.toml` is.
  defp read_machine_document(home) do
    file = MachineFile.path(home)

    case File.read(file) do
      {:ok, contents} -> {:ok, contents}
      {:error, :enoent} -> {:ok, ""}
      {:error, reason} -> {:error, {:config_unreadable, file, reason}}
    end
  end

  # Machine settings written into config.toml by hand: the write above takes
  # this computer's settings from what runs, so it dropped them, and says so
  # as a start does (`MachineFile.dropped_notice/1`).
  defp said_dropped([]), do: :ok
  defp said_dropped(names), do: log_notice(MachineFile.dropped_notice(names))

  @spec apply_snapshot(runtime_config()) :: :ok
  @spec apply_snapshot(runtime_config(), keyword()) :: :ok
  def apply_snapshot(snapshot, opts \\ []) do
    persisted =
      snapshot
      |> persistable_snapshot()
      |> SecretStore.resolve_sentinels(
        [warn_plaintext: false] ++ Keyword.take(opts, [:supervised])
      )

    providers = Keyword.get(persisted.fermix_core, :providers, [])

    Enum.each(Descriptor.ids(), fn id ->
      apply_provider_config(id, Keyword.get(providers, id, []))
    end)

    apply_personalization_config(Keyword.get(persisted.fermix_core, :personalization, []))
    apply_agent_config(Keyword.get(persisted.fermix_core, :agent, []))
    apply_jobs_config(Keyword.get(persisted.fermix_core, :jobs, []))
    apply_routing_config(Keyword.get(persisted.fermix_core, :routing, []))
    apply_compaction_config(Keyword.get(persisted.fermix_core, :compaction, []))
    apply_network_config(Keyword.get(persisted.fermix_core, :network, []))
    apply_harness_config(Keyword.get(persisted.fermix_core, :harness, []))
    apply_browser_config(Keyword.get(persisted.fermix_core, :browser, []))
    apply_skill_curation_config(Keyword.get(persisted.fermix_core, :skill_curation, []))
    apply_open_loops_config(Keyword.get(persisted.fermix_core, :open_loops, []))
    apply_trace_retention_config(Keyword.get(persisted.fermix_core, :trace_retention, []))
    apply_cues_config(Keyword.get(persisted.fermix_core, :cues, []))
    apply_memory_config(Keyword.get(persisted.fermix_core, :memory, []))
    apply_realtime_config(Keyword.get(persisted.fermix_core, :realtime, []))
    apply_phone_calls_config(Keyword.get(persisted.fermix_core, :phone_calls, []))
    apply_computer_use_config(Keyword.get(persisted.fermix_core, :computer_use, []))

    apply_computer_history_config(
      Keyword.get(persisted.fermix_core, :computer_history, []),
      Keyword.get(persisted.fermix_core, :engine, [])
    )

    apply_transcription_config(Keyword.get(persisted.fermix_core, :transcription, []))
    apply_meetings_config(Keyword.get(persisted.fermix_core, :meetings, []))
    apply_tools_config(Keyword.get(persisted.fermix_core, :tools, []))
    apply_plugins_config(Keyword.get(persisted.fermix_core, :plugins, []))
    apply_oauth_config(Keyword.get(persisted.fermix_core, :oauth, %{}))
    apply_plugin_secrets_config(Keyword.get(persisted.fermix_core, :plugin_secrets, %{}))
    apply_profile_config(Keyword.get(persisted.fermix_core, :profile, "general"))
    apply_secret_store_config(Keyword.get(persisted.fermix_core, :secret_store, :keyring))
    apply_engine_config(Keyword.get(persisted.fermix_core, :engine, []))
    apply_snapshots_config(Keyword.get(persisted.fermix_core, :snapshots, []))
    apply_computer_config(Keyword.get(persisted.fermix_core, :computer, []))
    apply_sandbox_config(Map.get(persisted, :sandbox, SandboxConfig.default()))

    apply_channel_config(:telegram, Keyword.get(persisted.fermix_channels, :telegram, []))
    apply_channel_config(:whatsapp, Keyword.get(persisted.fermix_channels, :whatsapp, []))
    apply_channel_config(:discord, Keyword.get(persisted.fermix_channels, :discord, []))
    apply_channel_config(:slack, Keyword.get(persisted.fermix_channels, :slack, []))
    apply_channel_config(:signal, Keyword.get(persisted.fermix_channels, :signal, []))
    apply_channel_config(:acp, Keyword.get(persisted.fermix_channels, :acp, []))
    apply_channel_config(:mobile, Keyword.get(persisted.fermix_channels, :mobile, []))
    apply_channel_config(:imessage, Keyword.get(persisted.fermix_channels, :imessage, []))
    apply_accessories_config(Keyword.get(persisted.fermix_channels, :accessories, []))
    apply_web_config(Map.get(persisted, :fermix_web, []))
  end

  # Re-normalized on the way in, so application environment holds exactly one
  # shape whether the snapshot came from the boot parse or from a live save.
  defp apply_web_config(web_config) do
    merged =
      Application.get_env(:fermix_web, :listener, [])
      |> Keyword.merge(normalize_web(web_config))

    Application.put_env(:fermix_web, :listener, merged)
    :ok
  end

  @doc """
  Removes one value from live application environment.

  `apply_snapshot/2` merges, so a key deleted from the document survives in
  memory until the daemon restarts. That is right for a save (an absent key
  means "unchanged"), and wrong for a deliberate forget: the runtime would keep
  using a credential the operator removed while every surface reported it gone.
  The path is a `SecretPaths` path, so this reaches the same value the snapshot
  writers do.
  """
  @spec forget_value([atom() | String.t()]) :: :ok
  def forget_value([app, key | rest]) when is_atom(app) and is_atom(key) and rest != [] do
    current = Application.get_env(app, key, [])
    Application.put_env(app, key, SecretStore.delete_snapshot_value(current, rest))
    :ok
  end

  @doc """
  Hydrates Application env from the persisted runtime snapshot.

  Single entry point for boot-time config loading: `runtime.exs` calls this
  before layering env-var overrides on top. Any key added to
  `persistable_snapshot/1` and `apply_snapshot/1` is automatically
  propagated to Application env at boot — no per-key wiring in
  `runtime.exs` is required.

  Missing TOML returns `:ok` (the in-memory defaults from
  `empty_runtime_config/0` apply, which normalize to no-op merges).
  Malformed TOML returns `{:error, reason}` so boot can surface the
  problem rather than silently start with stale defaults. This computer's
  own settings are moved into `machine.toml` first
  (`migrate_machine_file/2`, given `opts`' `:server?`).

  The sentence for each setting a build retired that the read dropped is
  kept beside the settings it applied, as `:retired_settings`, until the
  engine process names it (`say_retired_settings/0`).
  """
  @spec bootstrap_runtime_config() :: :ok | {:error, term()}
  @spec bootstrap_runtime_config(keyword()) :: :ok | {:error, term()}
  def bootstrap_runtime_config(opts \\ []) do
    with :ok <- migrate_machine_file(fermix_home(), Keyword.take(opts, [:server?])),
         {:ok, snapshot, retired} <-
           read_runtime_config(Keyword.take(opts, [:supervised, :macos?])),
         :ok <- apply_snapshot(snapshot, opts),
         :ok <- remember_retired(retired),
         # This is the boot read of the file, which is what the external-change
         # baseline means: the values in application environment now came from
         # the document on disk. A no-op before the tree starts, and the whole
         # point after a re-bootstrap.
         :ok <- RestartState.record_persisted_baseline() do
      apply_mcp_config()
    end
  end

  # The boot read runs in `config/runtime.exs`, before any process or log
  # handler that could hold or say what it dropped, so the sentences go where
  # the same read puts every setting it applied: application environment,
  # which is what crosses from that evaluation into the started system. Only
  # this read writes the key, and it puts the list rather than adding to it:
  # the loads a daemon repeats and a settings save leave it alone, and
  # `say_retired_settings/0` takes it out once said.
  defp remember_retired(retired) when is_list(retired),
    do: Application.put_env(:fermix_core, :retired_settings, retired)

  @doc """
  The `:fermix_core` environment the boot hydration wrote, as configuration.

  `config/runtime.exs` restates every entry here as `config :fermix_core, key,
  value` once `bootstrap_runtime_config/1` has run. The release's config
  provider reads that file and then re-applies sys.config over the application
  environment (`reboot_system_after_config` is false), so a value written with
  `put_env` alone survives the boot only where sys.config carries no default for
  its key. A section with a compile-time default and no restatement reset to that
  default on every release boot while every runtime save applied it:
  `[fermix_core.meetings] enabled = true` read back as false after each restart
  of the app engine and the formula binary, and the same held for
  `transcription` and `jobs`. Mix loads `runtime.exs` on its own, so a daemon
  run from source never showed it.

  The key set is the snapshot's own plus the three the boot writes beside it, so
  a section added to `apply_snapshot/2` is restated without a second list to
  keep in step. A key with no value in the environment is not restated.
  """
  @spec hydrated_environment() :: keyword()
  def hydrated_environment do
    for key <- hydrated_keys(),
        value = Application.get_env(:fermix_core, key),
        value != nil,
        do: {key, value}
  end

  # Every `:fermix_core` key the boot writes: the snapshot's sections, the sandbox
  # (carried at the snapshot's top level), the MCP key `apply_mcp_config/0`
  # reads straight from the file, and the retired settings the read dropped
  # (`remember_retired/1`).
  defp hydrated_keys do
    Keyword.keys(empty_runtime_config().fermix_core) ++
      [:sandbox, :mcp_servers, :retired_settings]
  end

  @spec apply_mcp_config() :: :ok | {:error, term()}
  def apply_mcp_config do
    case File.read(path()) do
      {:ok, contents} ->
        servers = McpConfig.from_toml(contents)
        Application.put_env(:fermix_core, :mcp_servers, servers)
        warn_unread_mcp_keys(contents)
        warn_mcp_rule_breaks(servers)
        :ok

      {:error, :enoent} ->
        Application.put_env(:fermix_core, :mcp_servers, [])
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A key the reader does not read stays in the file and is said each time the
  # servers are applied (the boot, an MCP write, a plugin apply), never a
  # refusal: refusing would turn a hand-written server that carries one into a
  # daemon that does not boot (M74 E2).
  defp warn_unread_mcp_keys(contents) do
    case McpConfig.unread_keys(contents) do
      [] ->
        :ok

      keys ->
        Logger.warning(
          "config.toml MCP keys Fermix does not read, kept as written: " <> Enum.join(keys, ", ")
        )
    end
  end

  # The name rules bind a server being added; a file that already breaks them
  # loads as it did before them, and the load says once what it breaks.
  defp warn_mcp_rule_breaks(servers) do
    case McpConfig.rule_breaks(servers) do
      [] ->
        :ok

      breaks ->
        Logger.warning(
          "config.toml MCP servers Fermix loaded as before but would not add today: " <>
            Enum.join(breaks, "; ")
        )
    end
  end

  @doc """
  Adds MCP server `name`, its `[mcp.servers.<name>]` keys from `attrs`, and
  applies it (M74 E2). A name the file already holds is refused under the
  same lock as the write, so two adds of one name never merge.
  `McpConfig.add_server/4` decides what is refused, as `{:invalid_params,
  field, sentence}`.
  """
  @spec add_mcp_server(String.t(), %{String.t() => term()}, keyword()) :: :ok | {:error, term()}
  def add_mcp_server(name, attrs, opts \\ [])
      when is_binary(name) and is_map(attrs) and is_list(opts) do
    write_mcp(opts, fn servers ->
      with {:ok, plugins} <- PluginRegistry.list() do
        McpConfig.add_server(servers, name, attrs, Enum.map(plugins, & &1.name))
      end
    end)
  end

  @doc """
  Changes MCP server `name` by `attrs`, merged over what it holds, `nil`
  removing a key, and applies it (M74 E2). `McpConfig.put_server/3` decides
  what is refused, a name the file does not hold included.
  """
  @spec put_mcp_server(String.t(), %{String.t() => term()}, keyword()) :: :ok | {:error, term()}
  def put_mcp_server(name, attrs, opts \\ [])
      when is_binary(name) and is_map(attrs) and is_list(opts) do
    write_mcp(opts, &McpConfig.put_server(&1, name, attrs))
  end

  @doc """
  Removes MCP server `name` and applies it. The values it declares are deleted
  from the secret store first, by its declared names, and its sign-in grant
  from the auth store, so a refused delete keeps the block that names what is
  left.
  """
  @spec delete_mcp_server(String.t(), keyword()) :: :ok | {:error, term()}
  def delete_mcp_server(name, opts \\ []) when is_binary(name) and is_list(opts) do
    write_mcp(opts, fn servers ->
      with {:ok, rest, server} <- McpConfig.delete_server(servers, name),
           :ok <- McpSecrets.delete_declared(server),
           :ok <- McpGrant.delete(name) do
        {:ok, rest}
      end
    end)
  end

  @doc """
  Switches one tool of MCP server `name` on or off and applies it. The switch
  is not in the server's child identity, so the server keeps running and only
  its tools register again (`McpSupervisor.reload/0`).
  """
  @spec put_mcp_tool(String.t(), String.t(), boolean(), keyword()) :: :ok | {:error, term()}
  def put_mcp_tool(name, tool, enabled?, opts \\ [])
      when is_binary(name) and is_binary(tool) and is_boolean(enabled?) and is_list(opts) do
    write_mcp(opts, &McpConfig.put_tool(&1, name, tool, enabled?))
  end

  # The one write path (M74 E2), in this order, all but the apply under the
  # config lock: the outside-edit guard a settings save also asks, asked under
  # the lock so a write that just landed is never taken for an outside edit; the
  # read, the edit and the write, rendered by the settings renderer; the
  # baseline, or the next save would read this write as an outside edit; then
  # the apply, whose reload restarts only the server whose spec changed.
  # `:mcp_supervisor` names the module that reloads, for a test.
  defp write_mcp(opts, edit) do
    home = fermix_home()

    with :ok <- with_config_lock(home, fn -> guarded_commit_mcp(home, edit) end),
         :ok <- apply_mcp_config(),
         {:ok, _summary} <- Keyword.get(opts, :mcp_supervisor, McpSupervisor).reload() do
      :ok
    end
  end

  defp guarded_commit_mcp(home, edit) do
    with :ok <- RestartState.writable(), do: commit_mcp(home, edit)
  end

  defp commit_mcp(home, edit) do
    with {:ok, contents} <- read_home_document(home),
         :ok <- renderable_document(contents, @mcp_remedy),
         {:ok, servers} <- edit.(McpConfig.document(contents)),
         :ok <-
           File.write(
             home_document_path(home),
             carried(render_document(parse_document(contents), servers), contents, "config.toml")
           ) do
      RestartState.record_persisted_baseline()
    end
  end

  # The one config lock: every writer of `config.toml` holds it from its read to
  # its write, and a CLI VM's `fermix setup` takes the same lockfile, so no two
  # writes interleave. It is not reentrant, so nothing under it writes the file
  # through another entry point.
  defp with_config_lock(home, fun) do
    with :ok <- File.mkdir_p(home) do
      home
      |> Path.join("config.toml.lock")
      |> Lock.with_lock(fn -> {:locked, fun.()} end)
      |> unlocked()
    end
  end

  # `fun`'s result is wrapped, so an error it returns is never taken for the
  # lock's own.
  defp unlocked({:locked, result}), do: result
  defp unlocked({:error, reason}), do: {:error, reason}

  @spec persistable_snapshot(runtime_config()) :: runtime_config()
  def persistable_snapshot(snapshot) do
    providers =
      snapshot
      |> Map.get(:fermix_core, [])
      |> Keyword.get(:providers, [])

    %{
      fermix_core: [
        providers:
          Enum.map(Descriptor.all(), fn descriptor ->
            {descriptor.id,
             providers |> Keyword.get(descriptor.id, []) |> normalize_provider_block(descriptor)}
          end),
        personalization:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:personalization, [])
          |> normalize_personalization(),
        agent:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:agent, [])
          |> normalize_agent(),
        jobs:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:jobs, [])
          |> normalize_jobs(),
        routing:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:routing, [])
          |> normalize_routing(),
        compaction:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:compaction, [])
          |> normalize_compaction(),
        network:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:network, [])
          |> normalize_network(),
        harness:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:harness, [])
          |> normalize_harness(),
        browser:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:browser, [])
          |> normalize_browser(),
        skill_curation:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:skill_curation, [])
          |> normalize_skill_curation(),
        open_loops:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:open_loops, [])
          |> normalize_open_loops(),
        trace_retention:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:trace_retention, [])
          |> normalize_trace_retention(),
        cues:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:cues, [])
          |> normalize_cues()
          |> CuesConfig.to_keyword(),
        memory:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:memory, [])
          |> normalize_memory(),
        realtime:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:realtime, [])
          |> normalize_realtime(),
        phone_calls:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:phone_calls, [])
          |> normalize_phone_calls(),
        computer_use:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:computer_use, [])
          |> normalize_computer_use(),
        computer_history:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:computer_history, [])
          |> normalize_computer_history(ComputerHistoryConfig.env_keys(), "the settings")
          |> section()
          |> ComputerHistoryConfig.to_keyword(),
        transcription:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:transcription, [])
          |> normalize_transcription(),
        meetings:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:meetings, [])
          |> normalize_meetings(),
        tools:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:tools, [])
          |> normalize_tools()
          |> section(),
        plugins:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:plugins, [])
          |> normalize_plugins()
          |> section(),
        oauth:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:oauth, %{})
          |> normalize_oauth(),
        plugin_secrets:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:plugin_secrets, %{})
          |> normalize_plugin_secrets()
          |> section(),
        profile:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:profile, "general")
          |> normalize_profile(),
        secret_store:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:secret_store, :keyring)
          |> normalize_secret_store(),
        engine:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:engine, [])
          |> Role.to_keyword(),
        snapshots:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:snapshots, [])
          |> SnapshotConfig.to_keyword(),
        computer:
          snapshot
          |> Map.get(:fermix_core, [])
          |> Keyword.get(:computer, [])
          |> ComputerSwitches.to_keyword()
      ],
      sandbox:
        snapshot
        |> Map.get(:sandbox, SandboxConfig.default())
        |> SandboxConfig.to_keyword(),
      fermix_channels: [
        telegram:
          snapshot
          |> Map.get(:fermix_channels, [])
          |> Keyword.get(:telegram, [])
          |> normalize_telegram(),
        whatsapp:
          snapshot
          |> Map.get(:fermix_channels, [])
          |> Keyword.get(:whatsapp, [])
          |> normalize_whatsapp(),
        discord:
          snapshot
          |> Map.get(:fermix_channels, [])
          |> Keyword.get(:discord, [])
          |> normalize_discord(),
        slack:
          snapshot
          |> Map.get(:fermix_channels, [])
          |> Keyword.get(:slack, [])
          |> normalize_slack(),
        signal:
          snapshot
          |> Map.get(:fermix_channels, [])
          |> Keyword.get(:signal, [])
          |> normalize_signal(),
        acp:
          snapshot
          |> Map.get(:fermix_channels, [])
          |> Keyword.get(:acp, [])
          |> normalize_acp(),
        mobile:
          snapshot
          |> Map.get(:fermix_channels, [])
          |> Keyword.get(:mobile, [])
          |> normalize_mobile()
          |> section(),
        imessage:
          snapshot
          |> Map.get(:fermix_channels, [])
          |> Keyword.get(:imessage, [])
          |> normalize_imessage(),
        accessories:
          snapshot
          |> Map.get(:fermix_channels, [])
          |> Keyword.get(:accessories, [])
          |> normalize_accessories()
      ],
      fermix_web: snapshot |> Map.get(:fermix_web, []) |> normalize_web() |> web_to_keyword()
    }
  end

  # A snapshot's section from a normalizer that also names the retired settings
  # it dropped (`{normalized, retired}`). A snapshot holds the running settings,
  # which the boot read already took its retired settings out of and named, so
  # only the section is kept: saving one names nothing.
  defp section({normalized, retired}) when is_list(retired), do: normalized

  @spec ensure_workspace() :: :ok | {:error, term()}
  def ensure_workspace do
    with :ok <- File.mkdir_p(fermix_home()) do
      _ = restrict_home_permissions()
      with :ok <- mkdir_workspace_paths(), do: restrict_mobile_dir()
    end
  end

  defp mkdir_workspace_paths do
    Enum.reduce_while(Map.values(workspace_paths()), :ok, fn path, :ok ->
      case File.mkdir_p(path) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # `mobile/` holds the phone channel's trust store, which reads only a 0700
  # directory, so it is created that way, and one an earlier boot left at the
  # umask's mode is repaired. Best-effort like the home's own mode: a failure
  # is logged, and the trust store names what it refuses. A symlink is left as
  # it is: the trust store refuses it, and the directory it points at is not
  # this boot's to change.
  defp restrict_mobile_dir do
    dir = workspace_paths().mobile

    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory}} -> restrict_dir(dir)
      {:ok, %File.Stat{}} -> :ok
      {:error, reason} -> log_unrestricted(dir, reason)
    end
  end

  defp restrict_dir(dir) do
    case File.chmod(dir, 0o700) do
      :ok -> :ok
      {:error, reason} -> log_unrestricted(dir, reason)
    end
  end

  defp log_unrestricted(dir, reason) do
    Logger.error("could not restrict #{dir} to 0700: #{inspect(reason)}")
    :ok
  end

  @doc """
  Restrict `FERMIX_HOME` to `0700`, reporting rather than raising on failure.

  The home holds `memory.db` (full conversation text), `config.toml` and every
  trace file; only `auth.json` carries its own `0600`. Running from
  `ensure_workspace/0` means this applies on every daemon boot and every
  snapshot save, so it also self-heals an install created before the mode was
  enforced.

  Deliberately best-effort. `Application.start/2` matches `:ok =
  ensure_workspace()`, so returning an error here would take down the
  supervision tree, and `save_snapshot/1` would stop the setup wizard from
  saving. Trading a world-readable directory for an unbootable daemon is a bad
  trade — a failure is logged loudly and surfaced by `fermix doctor`, following
  the precedent already set for `auth.json` permissions.
  """
  @spec restrict_home_permissions() :: :ok | {:error, File.posix()}
  def restrict_home_permissions do
    home = fermix_home()

    case File.chmod(home, 0o700) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error("could not restrict #{home} to 0700: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # Chat and jobs may start coding agents in a new home, and its first save writes
  # that down (`Harness.Config.new_home/0`).
  defp empty_runtime_config do
    %{
      fermix_core: [
        providers: Enum.map(Descriptor.ids(), &{&1, []}),
        personalization: [user_name: nil, timezone: nil, communication_style: nil],
        agent: [name: "fermix"],
        jobs: [],
        routing: [],
        compaction: [],
        network: [],
        harness: HarnessConfig.new_home(),
        browser: [],
        skill_curation: [],
        open_loops: [],
        trace_retention: [],
        cues: [],
        memory: [],
        realtime: [],
        phone_calls: [],
        computer_use: [],
        computer_history: [],
        transcription: [],
        meetings: [],
        tools: [],
        plugins: [],
        oauth: %{},
        plugin_secrets: %{},
        profile: "general",
        secret_store: :keyring,
        engine: [],
        snapshots: [],
        computer: []
      ],
      sandbox: SandboxConfig.default(),
      fermix_channels: [
        telegram: [],
        whatsapp: [],
        discord: [],
        slack: [],
        signal: [],
        acp: [],
        mobile: [],
        imessage: [],
        accessories: []
      ],
      fermix_web: []
    }
  end

  @doc """
  The `[fermix_web] port` recorded in one home's settings file, or `nil`.

  Named rather than derived from `FERMIX_HOME`, because `fermix service status`
  and `fermix service install` run in a CLI whose own home is not necessarily
  the one the background service is bound to (M38 §4.7). An absent file is
  `{:ok, nil}` — "nothing is configured" is a state, not a fault — and an
  unreadable one is an error rather than a silent default.
  """
  @spec web_port(Path.t()) :: {:ok, pos_integer() | nil} | {:error, term()}
  def web_port(home) when is_binary(home) do
    case read_home_document(home) do
      {:ok, contents} -> {:ok, contents |> parse_document() |> get_in([:fermix_web, :port])}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Sets `[fermix_core.engine] role` in one home's settings file (M75 §7.2: the
  move hands a primary to the device role; `FermixCore.Home.Move`).

  Unlike a settings save it rewrites only that one line
  (`Home.Archive.ConfigText.put/4`) and the stamp
  (`Setup.SettingsGeneration.stamped/3`): every other byte, comments and
  sections this module does not render included, stays as it was, so a file
  any engine role can boot from is never re-rendered on the way. A file that does not
  exist is created with the one section. Under the config lock, like every
  writer of the file; written to a temporary file and renamed, mode `0600`.
  """
  @spec put_engine_role(Path.t(), Role.role()) :: :ok | {:error, term()}
  def put_engine_role(home, role)
      when is_binary(home) and home != "" and role in [:primary, :device, :candidate] do
    with_config_lock(home, fn -> write_engine_role(home, role) end)
  end

  defp write_engine_role(home, role) do
    file = home_document_path(home)
    tmp = file <> ".role.tmp"

    contents =
      case File.read(file) do
        {:ok, text} -> {:ok, text}
        {:error, :enoent} -> {:ok, ""}
        {:error, reason} -> {:error, {:config_unreadable, file, reason}}
      end

    with {:ok, old} <- contents,
         text = ConfigText.put(old, "fermix_core.engine", "role", ~s("#{role}")),
         text = SettingsGeneration.stamped(text, decode_document(old), Path.basename(file)),
         :ok <- File.write(tmp, text),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.rename(tmp, file) do
      persisted_baseline(home)
    else
      {:error, _reason} = error ->
        _ = File.rm(tmp)
        error
    end
  end

  # This VM's own write to the home it runs is the new baseline (`save_snapshot/2`);
  # a write to another home changes nothing this VM compares.
  defp persisted_baseline(home) do
    if Path.expand(home) == Path.expand(fermix_home()),
      do: RestartState.record_persisted_baseline(),
      else: :ok
  end

  @doc """
  Records the `[fermix_web] port` in one home's settings file.

  A read, one key changed, and the shared renderer: every unrelated setting is
  carried through the same parse and dump a setup save uses, `@keyring`
  sentinels included, and no secret is read to write a port. An unreadable file
  refuses rather than being replaced by a fresh one, because overwriting a
  settings file nobody could parse is how a recoverable fault becomes data loss.

  The renderer emits the sections this module owns and the `[mcp.servers.*]`
  blocks their own reader returns. A settings file carrying any other section
  would lose it in a re-render, so this write **refuses** it and names the
  section instead, unless a newer Fermix saved the file: what that one wrote
  is put back as it was (`SettingsGeneration.carried/5`). It runs under the
  config lock, like every writer of the file.
  """
  @spec put_web_port(Path.t(), pos_integer()) :: :ok | {:error, term()}
  def put_web_port(home, port) when is_binary(home) and is_integer(port) do
    with :ok <- validate_web_port(port) do
      with_config_lock(home, fn -> write_web_port(home, port) end)
    end
  end

  defp write_web_port(home, port) do
    with {:ok, contents} <- read_home_document(home),
         :ok <- renderable_document(contents, @web_port_remedy) do
      document = contents |> parse_document() |> Map.put(:fermix_web, port: port)

      File.write(
        home_document_path(home),
        carried(render_document(document, McpConfig.document(contents)), contents, "config.toml")
      )
    end
  end

  # One settings document with its `[mcp.servers.*]` blocks, through the one
  # renderer every save uses.
  defp render_document(document, servers) do
    document |> persistable_snapshot() |> Map.put(:mcp, %{servers: servers}) |> dump_snapshot()
  end

  defp validate_web_port(port) do
    if WebListener.valid_configured_port?(port),
      do: :ok,
      else: {:error, {:invalid_port, WebListener.invalid_port_sentence(port)}}
  end

  # The top-level section names `dump_snapshot/1` can produce. A document
  # carrying anything else is one this renderer cannot round-trip.
  @renderable_sections ~w(fermix_core sandbox fermix_channels fermix_web mcp)

  defp renderable_document(contents, remedy) do
    case unrenderable_sections(contents) do
      [] -> :ok
      [name | _rest] -> {:error, {:unrenderable_settings, unrenderable_sentence(name, remedy)}}
    end
  end

  # A newer Fermix's file keeps the tables this build cannot render
  # (`carried/2`), so only this build's own file is refused one.
  defp unrenderable_sections(contents) do
    if SettingsGeneration.stamp(decode_document(contents)) > SettingsGeneration.generation(),
      do: [],
      else: contents |> section_names() |> Enum.reject(&(&1 in @renderable_sections))
  end

  defp unrenderable_sentence(name, remedy) do
    "the settings file carries a [#{name}] section this command cannot rewrite " <>
      "without dropping it. " <> remedy
  end

  defp section_names(contents) do
    ~r/^\s*\[\[?([A-Za-z0-9_-]+)/m
    |> Regex.scan(contents)
    |> Enum.map(fn [_line, name] -> name end)
    |> Enum.uniq()
  end

  defp read_home_document(home) do
    case File.read(home_document_path(home)) do
      {:ok, contents} -> {:ok, contents}
      {:error, :enoent} -> {:ok, ""}
      {:error, reason} -> {:error, reason}
    end
  end

  defp home_document_path(home), do: Path.join(home, "config.toml")

  # The whole `[fermix_web]` section: one bounded integer, refused loudly when
  # it is anything else. A hand-edited port that cannot bind is a named parse
  # refusal the operator can act on, never a daemon quietly listening elsewhere.
  defp normalize_web(nil), do: []

  defp normalize_web(config) when is_map(config) or is_list(config),
    do: read_fields(config, web_fields())

  defp normalize_web(_other), do: []

  defp web_fields, do: [port: &validated_web_port!/1]

  defp validated_web_port!(nil), do: nil

  defp validated_web_port!(port) do
    if WebListener.valid_configured_port?(port) do
      port
    else
      raise ArgumentError, "[fermix_web] " <> WebListener.invalid_port_sentence(port)
    end
  end

  # The inverse of `normalize_web/1`, per the round-trip rule every normalizing
  # section owes: the persisted spelling of an integer is the integer, so this
  # is the identity — and it is written down, and tested, so the next key added
  # to this section cannot quietly skip it.
  defp web_to_keyword([]), do: []
  defp web_to_keyword(port: port), do: [port: port]

  defp maybe_resolve_keyring(snapshot, opts) do
    if Keyword.get(opts, :resolve_secrets, true) do
      SecretStore.resolve_sentinels(
        snapshot,
        [warn_plaintext: true] ++ Keyword.take(opts, [:supervised])
      )
    else
      snapshot
    end
  end

  defp persisted_snapshot(snapshot, opts) do
    persistable = persistable_snapshot(snapshot)

    if Keyword.get(opts, :secure_secrets, true) do
      SecretStore.secure_snapshot(
        persistable,
        [previous: existing_persisted_snapshot()] ++ Keyword.take(opts, [:supervised])
      )
    else
      {:ok, persistable}
    end
  end

  defp existing_persisted_snapshot do
    case load_runtime_config(resolve_secrets: false) do
      {:ok, persisted} -> persisted
      {:error, _reason} -> nil
    end
  end

  defp apply_provider_config(provider, config) do
    providers = Application.get_env(:fermix_core, :providers, [])
    merged = Keyword.merge(Keyword.get(providers, provider, []), config)
    Application.put_env(:fermix_core, :providers, Keyword.put(providers, provider, merged))
    :ok
  end

  defp apply_personalization_config(personalization_config) do
    merged =
      Application.get_env(:fermix_core, :personalization, [])
      |> Keyword.merge(personalization_config)

    Application.put_env(:fermix_core, :personalization, merged)
    :ok
  end

  defp apply_profile_config(profile) do
    Application.put_env(:fermix_core, :profile, normalize_profile(profile))
    :ok
  end

  # The keys of the `[fermix_core]` table itself; each always has a value.
  defp root_fields, do: [profile: &normalize_profile/1, secret_store: &normalize_secret_store/1]

  # The profile names the secret namespace (keychain prefix). "general" (the
  # default and the unconfigured case) keeps the legacy bare `fermix:<ENV>`
  # entries, so existing installs need no migration; a named profile isolates
  # its secrets. Blank collapses to "general".
  defp normalize_profile(value) when is_binary(value) do
    case String.trim(value) do
      "" -> "general"
      name -> name
    end
  end

  defp normalize_profile(_value), do: "general"

  defp profile_render(profile) when profile in [nil, "", "general"], do: []
  defp profile_render(profile) when is_binary(profile), do: [profile: profile]

  defp apply_secret_store_config(store) do
    Application.put_env(:fermix_core, :secret_store, normalize_secret_store(store))
    :ok
  end

  # Replace (not merge): the section has no compile-time baseline. Re-normalized
  # on the way in, because the persisted snapshot holds `Role.to_keyword/1`'s
  # strings and application environment holds `Role.normalize/1`'s atoms. The
  # role a running engine has is the one `Role.remember!/2` read at boot; a
  # change here takes effect at the next start.
  defp apply_engine_config(engine_config) do
    Application.put_env(:fermix_core, :engine, Role.normalize(engine_config))
    :ok
  end

  # Replace (not merge), re-normalized on the way in like the engine section:
  # the persisted snapshot holds `SnapshotConfig.to_keyword/1`'s strings. The
  # snapshot scheduler reads it at every run, so a change applies at the next.
  defp apply_snapshots_config(snapshots_config) do
    Application.put_env(:fermix_core, :snapshots, SnapshotConfig.normalize(snapshots_config))
    :ok
  end

  # What Fermix on the server may use on this computer (M97 §7.2), read at
  # each request and by the offers reporter, so it is live.
  defp apply_computer_config(computer_config) do
    Application.put_env(:fermix_core, :computer, ComputerSwitches.normalize(computer_config))
  end

  # Where new secrets are written: the OS keyring (the default and the
  # unconfigured case) or the file store under the Fermix home. An unknown
  # value is refused by name rather than read as the keyring, because a
  # secret written to a store nobody chose is a secret nobody will find.
  defp normalize_secret_store(value) do
    case SecretWriter.parse_store(value) do
      {:ok, store} -> store
      {:error, sentence} -> raise ArgumentError, sentence
    end
  end

  defp secret_store_render(:keyring), do: []
  defp secret_store_render(:file), do: [secret_store: "file"]

  defp apply_agent_config(agent_config) do
    merged =
      Application.get_env(:fermix_core, :agent, [])
      |> Keyword.merge(agent_config)

    Application.put_env(:fermix_core, :agent, merged)
    :ok
  end

  defp apply_jobs_config(jobs_config) do
    merged =
      Application.get_env(:fermix_core, :jobs, [])
      |> Keyword.merge(jobs_config)

    Application.put_env(:fermix_core, :jobs, merged)
    :ok
  end

  defp apply_routing_config(routing_config) do
    Application.put_env(:fermix_core, :routing, routing_config)
    :ok
  end

  defp apply_compaction_config(compaction_config) do
    Application.put_env(:fermix_core, :compaction, compaction_config)
    :ok
  end

  # Replace (not merge): the section has no compile-time baseline, so a proxy
  # removed from the file must be removed here too. This is the persisted
  # setting; the egress a running daemon dials through is the one
  # `Egress.activate/0` recorded at boot, and changes only on a restart.
  defp apply_network_config(network_config) do
    Application.put_env(:fermix_core, :network, network_config)
    :ok
  end

  # Replace (not merge): the harness section has no compile-time baseline, so the
  # persisted keyword — already fully normalized by persistable_snapshot — is the
  # complete intended state (same rationale as routing/computer_use). But for a
  # harness's switch: a snapshot says what it was built on, so only the file
  # says whether it is on (`with_harness_switches/2`).
  defp apply_harness_config(harness_config) do
    applied = Keyword.drop(harness_config, HarnessConfig.switch_keys())
    Application.put_env(:fermix_core, :harness, applied)
    unless HarnessConfig.enabled?(harness_config), do: CodingService.disable()
    :ok
  end

  # Replace (not merge), same rationale as harness: the section has no
  # compile-time baseline, so the persisted keyword is the complete intended
  # state. `Browser.Config` supplies every default the section omits.
  defp apply_browser_config(browser_config) do
    Application.put_env(:fermix_core, :browser, browser_config)
    :ok
  end

  # Replace (not merge), same rationale as harness.
  defp apply_skill_curation_config(skill_curation_config) do
    Application.put_env(:fermix_core, :skill_curation, skill_curation_config)
    :ok
  end

  # Replace (not merge), same rationale as harness.
  defp apply_open_loops_config(open_loops_config) do
    Application.put_env(:fermix_core, :open_loops, open_loops_config)
    :ok
  end

  # Replace (not merge), same rationale as harness. Trace reads it at its next
  # retention pass, so the switch is in force without a restart.
  defp apply_trace_retention_config(trace_retention_config) do
    Application.put_env(:fermix_core, :trace_retention, trace_retention_config)
    :ok
  end

  # Replace (not merge): the section has no compile-time baseline. Re-normalized
  # on the way in, because the persisted snapshot holds `to_keyword/1`'s
  # spellings and application environment holds `normalize/1`'s atoms, on
  # every path (the "Config round-trips" rule). Then the source workers are
  # matched to the new sources (M60 §6.3); a no-op where no cue tree runs
  # (boot before the tree, a tree-less process, cues off).
  defp apply_cues_config(cues_config) do
    Application.put_env(:fermix_core, :cues, CuesConfig.normalize(cues_config))
    SourceManager.reconcile()
  end

  # Memory uses merge (not put) so other in-process keys (extraction_enabled,
  # agent_id, prompt_*_token_cap, loop_detection_*) survive partial TOML edits.
  defp apply_memory_config(memory_config) do
    merged =
      Application.get_env(:fermix_core, :memory, [])
      |> Keyword.merge(memory_config)

    Application.put_env(:fermix_core, :memory, merged)
    :ok
  end

  # Replace (not merge) for the same reason computer use does below, plus one of
  # its own: the voice engine decides which keys are legal, so a switch to Live
  # DROPS the Realtime-only settings. Merging left the dropped `reasoning_effort`
  # in application environment, where the very next `Realtime.Config.current/0`
  # raised on the pair it had just written — a poisoned live configuration under
  # a save that persisted a correct file. The section is fully normalized by
  # `persistable_snapshot/1`, so the persisted keyword is the complete state.
  defp apply_realtime_config(realtime_config) do
    Application.put_env(:fermix_core, :realtime, realtime_config)
    :ok
  end

  # Replace (not merge): the section has no compile-time baseline, and
  # `to_keyword/1` leaves out an off switch, so a merge would keep an earlier
  # `enabled: true` after a save that turned phone calls off. The section is
  # fully normalized by `persistable_snapshot/1`. Live, not boot-bound: the off
  # switch takes effect without a restart (M94 §12).
  defp apply_phone_calls_config(phone_calls_config) do
    Application.put_env(:fermix_core, :phone_calls, phone_calls_config)
    :ok
  end

  # Replace (not merge) so a disabled snapshot can't leave a stale `enabled: true`
  # behind — the computer-use section is fully normalized by persistable_snapshot,
  # so the persisted keyword is the complete intended state.
  defp apply_computer_use_config(computer_use_config) do
    Application.put_env(:fermix_core, :computer_use, computer_use_config)
    :ok
  end

  # Replace (not merge): the computer-history section has no compile-time baseline
  # (MILESTONE_32 §9.4, config.ex), so the persisted keyword is the complete
  # intended consent state.
  # Re-normalize whichever shape arrives — parse_document's atoms (boot) or
  # persistable_snapshot's TOML strings (save/apply) — so the app env holds
  # exactly one shape (normalized atoms) on every path. normalize/1 is
  # idempotent over its own output by contract (config_test).
  # On a computer whose home is elsewhere (the role its `engine` section
  # names), the home's keys are left out (M97 §4, `for_role/2`): its
  # config.toml may still carry the route and grants from before its move,
  # and a computer never acts on them; its next save writes them no more.
  defp apply_computer_history_config(computer_history_config, engine_config) do
    role = engine_config |> Role.normalize() |> Keyword.get(:role, :primary)

    Application.put_env(
      :fermix_core,
      :computer_history,
      computer_history_config
      |> ComputerHistoryConfig.normalize()
      |> ComputerHistoryConfig.for_role(role)
    )

    :ok
  end

  # Merge (not replace) so the compile-time transcription baseline (backend +
  # model + max_file_mb from config.exs) survives a partial TOML edit that omits
  # some keys — same rationale as memory/realtime. But `model` is a single shared
  # key whose baseline value is backend-specific (the OpenAI-shaped default):
  # when a hand-edited TOML selects a DIFFERENT backend and pins no model, the
  # stale baseline model must NOT bleed onto it, or Deepgram would 400 on an
  # OpenAI model id (and the modelless xai backend must not carry a stale model
  # either). Drop the baseline model in that case so the backend's own default
  # applies — the same coherence snap the wizard makes (M21 §5.4).
  # `dictation_backend` has no baseline, and its absence is a choice: the same
  # backend as voice notes'.
  defp apply_transcription_config(transcription_config) do
    merged =
      Application.get_env(:fermix_core, :transcription, [])
      |> Keyword.delete(:dictation_backend)
      |> drop_incoherent_baseline_model(transcription_config)
      |> Keyword.merge(transcription_config)

    Application.put_env(:fermix_core, :transcription, merged)
    :ok
  end

  defp drop_incoherent_baseline_model(baseline, incoming) do
    if backend_switched?(baseline, incoming) and not Keyword.has_key?(incoming, :model) do
      Keyword.delete(baseline, :model)
    else
      baseline
    end
  end

  defp backend_switched?(baseline, incoming) do
    case Keyword.get(incoming, :backend) do
      nil -> false
      backend -> backend != Keyword.get(baseline, :backend)
    end
  end

  # Replace (not merge): a blank is a real value here — clearing `announce_message`
  # means "use the built-in consent line", and clearing a Zoom credential means
  # "un-configure the RTMS lane". `normalize_meetings/1` drops blanks, so a merge
  # would keep the old live value and the notetaker would keep announcing a line
  # the operator deleted. `Meetings.Config.load/0` supplies every default an absent
  # key needs, so nothing depends on the compile-time baseline surviving here.
  defp apply_meetings_config(meetings_config) do
    Application.put_env(:fermix_core, :meetings, meetings_config)
    :ok
  end

  defp apply_tools_config(tools_config) do
    Application.put_env(:fermix_core, :tools, tools_config)
    :ok
  end

  defp apply_plugins_config(plugins_config) do
    Application.put_env(:fermix_core, :plugins, plugins_config)
    :ok
  end

  defp apply_oauth_config(oauth_config) do
    Application.put_env(:fermix_core, :oauth, oauth_config)
    :ok
  end

  defp apply_plugin_secrets_config(secrets) do
    Application.put_env(:fermix_core, :plugin_secrets, secrets)
    :ok
  end

  # A newly allowed name is probed as soon as it is applied, so readiness says
  # it cannot be read before the first command finds out. A no-op in a
  # tree-less process, where the record does not exist.
  defp apply_sandbox_config(sandbox_config) do
    Application.put_env(:fermix_core, :sandbox, SandboxConfig.normalize(sandbox_config))
    EnvHealth.refresh()
  end

  defp apply_channel_config(channel, channel_config) do
    merged =
      Application.get_env(:fermix_channels, channel, [])
      |> Keyword.merge(channel_config)

    Application.put_env(:fermix_channels, channel, merged)
    :ok
  end

  # Replace (not merge), re-normalized on the way in: the section has no
  # compile-time baseline, and the off default is omitted from the keyword, so
  # a merge would keep an earlier `enabled: true` running after a save that
  # turned the link off.
  defp apply_accessories_config(accessories_config) do
    Application.put_env(:fermix_channels, :accessories, normalize_accessories(accessories_config))
    :ok
  end

  defp dump_snapshot(snapshot) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    providers = Keyword.get(fermix_core, :providers, [])
    personalization = Keyword.get(fermix_core, :personalization, [])
    agent = Keyword.get(fermix_core, :agent, [])
    jobs = Keyword.get(fermix_core, :jobs, [])
    routing = Keyword.get(fermix_core, :routing, [])
    compaction = Keyword.get(fermix_core, :compaction, [])
    network = Keyword.get(fermix_core, :network, [])
    harness = Keyword.get(fermix_core, :harness, [])
    skill_curation = Keyword.get(fermix_core, :skill_curation, [])
    open_loops = Keyword.get(fermix_core, :open_loops, [])
    trace_retention = Keyword.get(fermix_core, :trace_retention, [])
    cues = Keyword.get(fermix_core, :cues, [])
    memory = Keyword.get(fermix_core, :memory, [])
    realtime = Keyword.get(fermix_core, :realtime, [])
    phone_calls = Keyword.get(fermix_core, :phone_calls, [])
    computer_history = Keyword.get(fermix_core, :computer_history, [])
    transcription = Keyword.get(fermix_core, :transcription, [])
    meetings = Keyword.get(fermix_core, :meetings, [])
    tools = Keyword.get(fermix_core, :tools, [])
    plugins = Keyword.get(fermix_core, :plugins, [])
    oauth = Keyword.get(fermix_core, :oauth, %{})
    plugin_secrets = Keyword.get(fermix_core, :plugin_secrets, %{})
    profile = Keyword.get(fermix_core, :profile, "general")
    secret_store = fermix_core |> Keyword.get(:secret_store, :keyring) |> normalize_secret_store()
    engine = Keyword.get(fermix_core, :engine, [])
    snapshots = Keyword.get(fermix_core, :snapshots, [])
    channels = Map.get(snapshot, :fermix_channels, [])
    web = snapshot |> Map.get(:fermix_web, []) |> normalize_web() |> web_to_keyword()

    [
      "# Managed by Fermix: the app, the setup page, fermix setup and fermix settings " <>
        "rewrite this file.",
      "# Built-in tools ship inside Fermix and are always available when registered.",
      "# Skills are separate SKILL.md directories in the skills folder beside this file " <>
        "and in plugin roots.",
      render_section(
        ["fermix_core"],
        profile_render(profile) ++ secret_store_render(secret_store)
      ),
      render_section(["fermix_core", "engine"], engine),
      render_section(["fermix_core", "snapshots"], snapshots),
      render_section(["fermix_core", "agent"], agent),
      Enum.map(Descriptor.ids(), fn id ->
        render_section(
          ["fermix_core", "providers", Atom.to_string(id)],
          Keyword.get(providers, id, [])
        )
      end),
      render_section(["fermix_core", "personalization"], personalization),
      render_section(["fermix_core", "jobs"], Keyword.drop(jobs, [:default_delivery_target])),
      render_section(
        ["fermix_core", "jobs", "default_delivery_target"],
        Keyword.get(jobs, :default_delivery_target, [])
      ),
      render_section(["fermix_core", "routing"], routing),
      render_section(["fermix_core", "compaction"], compaction),
      render_section(["fermix_core", "network"], network),
      # The home's coding keys; this computer's are in machine.toml (M98 D5).
      render_section(["fermix_core", "harness"], HarnessConfig.home_keyword(harness)),
      # The browser's keys are all this computer's, in machine.toml (M97 D28d).
      render_section(["fermix_core", "skill_curation"], skill_curation),
      render_section(["fermix_core", "open_loops"], open_loops),
      render_section(["fermix_core", "trace_retention"], trace_retention),
      render_cues(cues),
      render_section(["fermix_core", "memory"], memory),
      render_section(["fermix_core", "realtime"], realtime),
      render_section(["fermix_core", "phone_calls"], phone_calls),
      # The home's history keys: the route it summarizes on and its grants (M97 §4).
      render_section(
        ["fermix_core", "computer_history"],
        ComputerHistoryConfig.home_keyword(computer_history)
      ),
      render_section(["fermix_core", "transcription"], transcription),
      render_section(["fermix_core", "meetings"], meetings),
      render_section(["fermix_core", "tools", "web_search"], Keyword.get(tools, :web_search, [])),
      render_section(
        ["fermix_core", "tools", "place_search"],
        Keyword.get(tools, :place_search, [])
      ),
      render_section(
        ["fermix_core", "tools", "tool_search"],
        Keyword.get(tools, :tool_search, [])
      ),
      render_section(
        ["fermix_core", "tools", "generate_image"],
        Keyword.get(tools, :generate_image, [])
      ),
      render_plugins(plugins),
      render_oauth(oauth),
      render_plugin_secrets(plugin_secrets),
      render_section(["fermix_channels", "telegram"], Keyword.get(channels, :telegram, [])),
      render_section(["fermix_channels", "whatsapp"], Keyword.get(channels, :whatsapp, [])),
      render_section(["fermix_channels", "discord"], Keyword.get(channels, :discord, [])),
      render_section(["fermix_channels", "slack"], Keyword.get(channels, :slack, [])),
      render_section(["fermix_channels", "signal"], Keyword.get(channels, :signal, [])),
      # The home uses iMessage, with its owner and guests (M97 §4).
      render_section(["fermix_channels", "imessage"], Keyword.get(channels, :imessage, [])),
      render_section(["fermix_channels", "acp"], Keyword.get(channels, :acp, [])),
      render_mobile(Keyword.get(channels, :mobile, [])),
      render_section(["fermix_web"], web),
      render_mcp(Map.fetch!(snapshot, :mcp))
    ]
    |> List.flatten()
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n")
    |> Kernel.<>("\n")
  end

  # `machine.toml`: this computer's own settings (`MachineFile`), which
  # `dump_snapshot/1` leaves out, through the same renderers.
  defp dump_machine(snapshot) do
    fermix_core = Map.get(snapshot, :fermix_core, [])
    channels = Map.get(snapshot, :fermix_channels, [])
    dev_local = fermix_core |> Keyword.get(:plugins, []) |> Keyword.take([:dev_local])

    [
      MachineFile.header(),
      render_sandbox(Map.get(snapshot, :sandbox, [])),
      render_section(
        ["fermix_core", "computer_use"],
        Keyword.get(fermix_core, :computer_use, [])
      ),
      # This machine's history keys: whether it records, its apps, and
      # `summarizer = "local"` where it makes its own notes (M97 §4).
      render_section(
        ["fermix_core", "computer_history"],
        ComputerHistoryConfig.machine_keyword(Keyword.get(fermix_core, :computer_history, []))
      ),
      render_section(
        ["fermix_core", "computer"],
        ComputerSwitches.to_keyword(Keyword.get(fermix_core, :computer, []))
      ),
      # Whether coding agents may run here and where they keep their sign-ins
      # (M98 D5), `approved` always written: the table marks the file as one
      # that holds them (`MachineFile`).
      render_section(
        ["fermix_core", "harness"],
        HarnessConfig.machine_keyword(Keyword.get(fermix_core, :harness, []))
      ),
      # This computer's browser (M97 D28d), `default_profile` always written:
      # the table marks the file as one that holds its keys (`MachineFile`).
      render_section(
        ["fermix_core", "browser"],
        BrowserConfig.to_keyword(Keyword.get(fermix_core, :browser, []))
      ),
      render_section(["fermix_core", "plugins"], dev_local),
      render_section(["fermix_channels", "accessories"], Keyword.get(channels, :accessories, []))
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n")
    |> Kernel.<>("\n")
  end

  defp section_present?(contents, path) do
    header = "[#{Enum.join(path, ".")}]"

    contents
    |> String.split("\n")
    |> Enum.any?(&(String.trim(&1) == header))
  end

  defp render_section(_path, []), do: nil

  defp render_section(path, values) do
    header = "[#{Enum.join(path, ".")}]"

    body =
      Enum.map(values, fn {key, value} ->
        "#{key} = #{encode_value(value)}"
      end)
      |> Enum.join("\n")

    Enum.join([header, body], "\n")
  end

  defp render_mobile([]), do: nil

  defp render_mobile(mobile) do
    [
      render_section(["fermix_channels", "mobile"], Keyword.delete(mobile, :push)),
      render_section(["fermix_channels", "mobile", "push"], Keyword.get(mobile, :push, []))
    ]
  end

  # `[fermix_core.cues]`, then each source and each mandate as its own section
  # by name, a mandate's `pin_args` as its sub-table (the parser reads one
  # assignment per line, and an inline table only inside an array).
  defp render_cues([]), do: nil

  defp render_cues(cues) do
    [
      render_section(["fermix_core", "cues"], Keyword.drop(cues, [:sources, :mandates])),
      render_named_sections(["fermix_core", "cues", "sources"], Keyword.get(cues, :sources, %{})),
      cues
      |> Keyword.get(:mandates, %{})
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(&render_cue_mandate/1)
    ]
  end

  defp render_cue_mandate({name, section}) do
    path = ["fermix_core", "cues", "mandates", name]
    pins = section |> Keyword.get(:pin_args, %{}) |> Enum.sort_by(&elem(&1, 0))

    [
      render_section(path, Keyword.delete(section, :pin_args)),
      render_section(path ++ ["pin_args"], pins)
    ]
  end

  defp render_plugins([]), do: nil

  defp render_plugins(plugins) when is_list(plugins) do
    entries = Keyword.get(plugins, :entries, %{})

    # `dev_local` is this computer's own, written to `machine.toml`.
    [
      render_section(["fermix_core", "plugins"], Keyword.drop(plugins, [:entries, :dev_local])),
      render_named_sections(["fermix_core", "plugins"], entries)
    ]
    |> List.flatten()
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n")
  end

  defp render_oauth(oauth) when oauth in [%{}, []], do: nil

  defp render_oauth(oauth) when is_map(oauth) or is_list(oauth) do
    render_named_sections(["fermix_core", "oauth"], oauth)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n")
  end

  # api_key-plugin secrets render as a flat `[fermix_core.plugin_secrets]` table
  # (plugin name → @keyring sentinel), omitted when empty.
  defp render_plugin_secrets(secrets) when is_map(secrets) and map_size(secrets) > 0 do
    render_section(
      ["fermix_core", "plugin_secrets"],
      Enum.sort_by(Map.to_list(secrets), &elem(&1, 0))
    )
  end

  defp render_plugin_secrets(_secrets), do: nil

  defp render_named_sections(parent, entries) when is_map(entries) do
    entries
    |> Enum.sort_by(fn {name, _values} -> name end)
    |> Enum.map(fn {name, values} -> render_section(parent ++ [name], values) end)
  end

  defp render_named_sections(parent, entries) when is_list(entries) do
    entries
    |> Enum.sort_by(fn {name, _values} -> to_string(name) end)
    |> Enum.map(fn {name, values} -> render_section(parent ++ [to_string(name)], values) end)
  end

  defp render_sandbox([]), do: nil

  defp render_sandbox(sandbox) do
    config = SandboxConfig.normalize(sandbox)

    [
      render_section(["sandbox"],
        mode: config.mode,
        workspace_root: config.workspace_root,
        allowed_roots: config.allowed_roots,
        blocked_roots: config.blocked_roots
      ),
      render_section(["sandbox", "env"],
        mode: config.env.mode,
        allow: config.env.allow,
        deny: config.env.deny
      ),
      render_env_sources(config.env.sources),
      render_section(["sandbox", "commands"],
        profile: config.commands.profile,
        presets: config.commands.presets
      ),
      render_command_specs(config.commands.explicit)
    ]
    |> List.flatten()
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n")
  end

  defp render_env_sources(sources) do
    Enum.map(sources, fn {name, source} ->
      values =
        source
        |> Map.to_list()
        |> Enum.reject(fn {_key, value} -> value in [nil, []] end)

      render_section(["sandbox", "env", name], values)
    end)
  end

  defp render_command_specs(commands) do
    Enum.map(commands, fn {name, spec} ->
      values =
        spec
        |> Map.to_list()
        |> Enum.reject(fn {_key, value} -> value in [nil, []] end)

      render_section(["sandbox", "commands", name], values)
    end)
  end

  # A TOML basic string: the backslash, the quote and every control character
  # (C0 and DEL) are escaped, so a value is always exactly one line. The parser
  # reads the file line by line and a later assignment wins, so a raw line break
  # in any value used to write lines of its own (MGMT-1).
  defp encode_value(value) when is_binary(value),
    do: "\"" <> Regex.replace(~r/[\\"\x00-\x1F\x7F]/, value, &escape_char/1) <> "\""

  defp encode_value(value) when is_boolean(value), do: to_string(value)
  defp encode_value(value) when is_float(value), do: :erlang.float_to_binary(value, [:short])
  defp encode_value(value) when is_integer(value), do: Integer.to_string(value)
  defp encode_value(value) when is_atom(value), do: encode_value(Atom.to_string(value))

  defp encode_value(value) when is_list(value) do
    "[#{value |> Enum.map(&encode_value/1) |> Enum.join(", ")}]"
  end

  defp escape_char("\\"), do: "\\\\"
  defp escape_char("\""), do: "\\\""
  defp escape_char("\n"), do: "\\n"
  defp escape_char("\t"), do: "\\t"
  defp escape_char("\r"), do: "\\r"
  defp escape_char(<<byte>>), do: "\\u" <> String.pad_leading(Integer.to_string(byte, 16), 4, "0")

  # The `[mcp.*]` blocks of a settings file, by the reader that owns them:
  # `Capabilities.MCP.Config` reads `[mcp.servers.*]`. Every key it stored is
  # here, the ones it ignores today included, because none of it is this
  # module's to drop. A retired `[mcp.inbound*]` block, the inbound server
  # retired before it was ever started (M73), is not read, so it is not written
  # back; the settings read names it (`McpConfig.retired_notices/1`).
  defp mcp_document(contents) do
    %{servers: McpConfig.document(contents)}
  end

  # One order whatever order the owner wrote: servers by name, each followed by
  # its tool blocks by tool name; keys by name in each. A value the reader read
  # is written in its dialect and reads back as it was, and the MCP writers
  # refuse a value the dialect cannot hold (`McpConfig.add_server/4`,
  # `put_server/3`), so what is written here reads back without a second check
  # (M74 E2).
  defp render_mcp(%{servers: servers}) do
    servers
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(&render_mcp_server/1)
    |> Enum.join("\n\n")
  end

  # A server block is written when the reader stored one; it stores no header
  # alone, so a server with only tool blocks gets only those.
  defp render_mcp_server({name, blocks}) do
    server =
      case Map.fetch(blocks, :server) do
        {:ok, keys} -> [render_mcp_block(["servers", name], keys)]
        :error -> []
      end

    server ++ render_mcp_tools(["servers", name, "tools"], blocks)
  end

  defp render_mcp_tools(path, blocks) do
    blocks
    |> Map.get(:tools, %{})
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {tool, keys} -> render_mcp_block(path ++ [tool], keys) end)
  end

  defp render_mcp_block(path, keys) do
    header = "[" <> Enum.join(["mcp" | path], ".") <> "]"
    lines = keys |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&render_mcp_key/1)
    Enum.join([header | lines], "\n")
  end

  defp render_mcp_key({key, value}), do: "#{key} = #{encode_mcp_value(value)}"

  # The inverse of the MCP readers' own scalar parse, which is not this module's
  # TOML. A quoted value is unquoted with only `\"` unescaped, so a backslash is
  # written as it was read (`encode_value/1` would double it), and with every
  # trailing quote trimmed, so a value ending in one was read bare and is written
  # bare. An array is decoded as JSON and is written as JSON on one line, and an
  # inline table is split on its commas.
  defp encode_mcp_value(value) when is_boolean(value) or is_integer(value), do: to_string(value)
  defp encode_mcp_value(value) when is_float(value), do: :erlang.float_to_binary(value, [:short])

  defp encode_mcp_value(value) when is_list(value),
    do: "[#{Enum.map_join(value, ", ", &Jason.encode!/1)}]"

  defp encode_mcp_value(value) when value == %{}, do: "{}"

  defp encode_mcp_value(value) when is_map(value) do
    pairs = value |> Enum.sort_by(&elem(&1, 0)) |> Enum.map_join(", ", &render_mcp_key/1)
    "{ " <> pairs <> " }"
  end

  defp encode_mcp_value(value) when is_binary(value) do
    if String.ends_with?(value, "\""),
      do: value,
      else: "\"" <> String.replace(value, "\"", "\\\"") <> "\""
  end

  # `config.toml` alone, for a writer that renders it again: this computer's
  # own settings are `machine.toml`'s, so none is read from here. A retired
  # setting goes from the file as at a settings save; the boot read named it.
  defp parse_document(contents) do
    {snapshot, _retired} =
      contents |> known_table("config.toml") |> MachineFile.drop() |> normalize_document()

    snapshot
  end

  # `machine.toml` alone, as `parse_document/1` reads `config.toml` alone.
  defp parse_machine(contents) do
    machine = known_table(contents, "machine.toml")
    {snapshot, _retired} = %{} |> MachineFile.join(machine) |> normalize_document()
    {snapshot, _retired} = with_machine_history(snapshot, machine)
    snapshot
  end

  # A settings file, `file` by name, decoded as this build reads it, for a
  # reader that names nothing it leaves out (the boot read does,
  # `known_document/2`).
  defp known_table(contents, file) do
    {known, _left} = contents |> decode_document() |> SettingsGeneration.known(file)
    known
  end

  @doc "A settings file's text as every reader here decodes it (`decode_document/1`)."
  @spec decode(String.t()) :: map()
  def decode(contents) when is_binary(contents), do: decode_document(contents)

  # The settings file's decoder: one assignment per line under the last
  # `[section]` header, as nested string-keyed maps. Normalisation is separate,
  # so a caller can normalise one section alone (`engine_config/1`). A value
  # written over several lines is one entry, read as its first line
  # (`ConfigText.entry_lines/1`, the one reader of where a value ends), so a
  # line inside it is never a key or a header.
  defp decode_document(contents) do
    contents
    |> ConfigText.entry_lines()
    |> Enum.reduce({[], %{}}, fn raw_line, {section, acc} ->
      line = String.trim(raw_line)

      cond do
        line == "" or String.starts_with?(line, "#") ->
          {section, acc}

        String.starts_with?(line, "[") and String.ends_with?(line, "]") ->
          path =
            line
            |> String.trim_leading("[")
            |> String.trim_trailing("]")
            |> String.split(".")

          {path, acc}

        String.contains?(line, "=") ->
          [key, value] = String.split(line, "=", parts: 2)
          {section, put_value(acc, section, String.trim(key), parse_value(String.trim(value)))}

        true ->
          {section, acc}
      end
    end)
    |> elem(1)
  end

  # The snapshot a decoded document holds, and the sentence for each setting a
  # build retired that it carried. A retired setting is accepted and dropped,
  # so the next settings save writes the file without it, and the normalizer
  # that drops it names it, as data (`{normalized, retired}`): no setting is
  # dropped by one reading and named by another. A load logs none of them; the
  # boot read keeps them for the engine process to say once
  # (`bootstrap_runtime_config/1`, `say_retired_settings/0`).
  defp normalize_document(document) do
    {core, core_retired} = normalize_core(document)
    {mobile, mobile_retired} = normalize_mobile(get_in(document, ["fermix_channels", "mobile"]))

    snapshot = %{
      fermix_core: core,
      sandbox: SandboxConfig.normalize(Map.get(document, "sandbox")),
      fermix_channels: [
        telegram: normalize_telegram(get_in(document, ["fermix_channels", "telegram"])),
        whatsapp: normalize_whatsapp(get_in(document, ["fermix_channels", "whatsapp"])),
        discord: normalize_discord(get_in(document, ["fermix_channels", "discord"])),
        slack: normalize_slack(get_in(document, ["fermix_channels", "slack"])),
        signal: normalize_signal(get_in(document, ["fermix_channels", "signal"])),
        acp: normalize_acp(get_in(document, ["fermix_channels", "acp"])),
        mobile: mobile,
        imessage: normalize_imessage(get_in(document, ["fermix_channels", "imessage"])),
        accessories: normalize_accessories(get_in(document, ["fermix_channels", "accessories"]))
      ],
      fermix_web: normalize_web(get_in(document, ["fermix_web"]))
    }

    always_on = retired_always_on(get_in(document, @always_on))
    {snapshot, always_on ++ core_retired ++ mobile_retired}
  end

  # Always On's test switch, from before every build served Always On: no
  # normalizer reads its table, so it is dropped here, and named here.
  defp retired_always_on(nil), do: []

  defp retired_always_on(_switch) do
    [
      "config.toml [fermix_core.always_on] is retired: every build of Fermix serves Always " <>
        "On, so the table is ignored, and the next settings save writes the file without it."
    ]
  end

  # The `[fermix_core.*]` sections, and the sentence for each retired setting
  # their normalizers dropped.
  defp normalize_core(document) do
    {providers, providers_retired} = normalize_providers(document)

    {computer_history, history_retired} =
      normalize_computer_history(get_in(document, ["fermix_core", "computer_history"]))

    {tools, tools_retired} = normalize_tools(get_in(document, ["fermix_core", "tools"]))
    {plugins, plugins_retired} = normalize_plugins(get_in(document, ["fermix_core", "plugins"]))

    {plugin_secrets, secrets_retired} =
      normalize_plugin_secrets(get_in(document, ["fermix_core", "plugin_secrets"]))

    root = Map.get(document, "fermix_core") || %{}
    realtime = Map.get(root, "realtime")
    harness = Map.get(root, "harness")

    core = [
      providers: providers,
      personalization:
        normalize_personalization(get_in(document, ["fermix_core", "personalization"])),
      agent: normalize_agent(get_in(document, ["fermix_core", "agent"])),
      jobs: normalize_jobs(get_in(document, ["fermix_core", "jobs"])),
      routing: normalize_routing(get_in(document, ["fermix_core", "routing"])),
      compaction: normalize_compaction(get_in(document, ["fermix_core", "compaction"])),
      network: normalize_network(get_in(document, ["fermix_core", "network"])),
      harness: normalize_harness(harness),
      browser: normalize_browser(get_in(document, ["fermix_core", "browser"])),
      skill_curation:
        normalize_skill_curation(get_in(document, ["fermix_core", "skill_curation"])),
      open_loops: normalize_open_loops(get_in(document, ["fermix_core", "open_loops"])),
      trace_retention:
        normalize_trace_retention(get_in(document, ["fermix_core", "trace_retention"])),
      cues: normalize_cues(get_in(document, ["fermix_core", "cues"])),
      memory: normalize_memory(get_in(document, ["fermix_core", "memory"])),
      realtime: normalize_realtime(realtime),
      phone_calls: normalize_phone_calls(get_in(document, ["fermix_core", "phone_calls"])),
      computer_use: normalize_computer_use(get_in(document, ["fermix_core", "computer_use"])),
      computer_history: computer_history,
      transcription: normalize_transcription(get_in(document, ["fermix_core", "transcription"])),
      meetings: normalize_meetings(get_in(document, ["fermix_core", "meetings"])),
      tools: tools,
      plugins: plugins,
      oauth: normalize_oauth(get_in(document, ["fermix_core", "oauth"])),
      plugin_secrets: plugin_secrets
    ]

    core =
      core ++
        Enum.reverse(read_fields(root, root_fields())) ++
        [
          engine: Role.normalize(get_in(document, ["fermix_core", "engine"])),
          snapshots: SnapshotConfig.normalize(get_in(document, ["fermix_core", "snapshots"])),
          computer: ComputerSwitches.normalize(get_in(document, ["fermix_core", "computer"]))
        ]

    {core,
     providers_retired ++
       RealtimeConfig.retired_notices(realtime) ++
       retired_transcription(get_in(document, ["fermix_core", "transcription"])) ++
       HarnessConfig.retired_notices("config.toml", harness) ++
       history_retired ++ tools_retired ++ plugins_retired ++ secrets_retired}
  end

  # Each provider's block, and the sentence for the keys its descriptor retired
  # that the block carries. The descriptor's `retired_config_keys` is the one
  # list: `validate_provider_section_keys!/2` accepts them,
  # `normalize_provider_block/2` reads only the live keys and so drops them,
  # and `retired_provider_keys/2` names them.
  defp normalize_providers(document) do
    Enum.map_reduce(Descriptor.all(), [], fn descriptor, retired ->
      raw = get_in(document, ["fermix_core", "providers", Atom.to_string(descriptor.id)])
      validate_provider_section_keys!(raw, descriptor)
      block = {descriptor.id, normalize_provider_block(raw, descriptor)}
      {block, retired ++ retired_provider_keys(raw, descriptor)}
    end)
  end

  defp retired_provider_keys(nil, _descriptor), do: []

  defp retired_provider_keys(config, descriptor) when is_map(config) do
    case Enum.filter(descriptor.retired_config_keys, &Map.has_key?(config, Atom.to_string(&1))) do
      [] ->
        []

      present ->
        [
          "config.toml [fermix_core.providers.#{descriptor.id}] key(s) " <>
            "#{Enum.map_join(present, ", ", &Atom.to_string/1)} are retired: this build no " <>
            "longer reads them, so they are ignored, and the next settings save writes the " <>
            "file without them."
        ]
    end
  end

  defp put_value(document, [], key, value), do: Map.put(document, key, value)

  defp put_value(document, [section | rest], key, value) do
    Map.update(document, section, put_value(%{}, rest, key, value), fn existing ->
      put_value(existing, rest, key, value)
    end)
  end

  defp parse_value("true"), do: true
  defp parse_value("false"), do: false

  defp parse_value(value) do
    cond do
      wrapped?(value, "\"", "\"") ->
        parse_quoted_value(value)

      wrapped?(value, "[", "]") ->
        parse_list_value(value)

      Regex.match?(~r/^\d+$/, value) ->
        String.to_integer(value)

      Regex.match?(~r/^-?\d+\.\d+$/, value) ->
        parse_float_value(value)

      true ->
        value
    end
  end

  # Exactly one quote off each end: trimming every trailing quote also dropped
  # the escaped one a value ending in `"` carries before its closing quote.
  defp parse_quoted_value(value) when byte_size(value) >= 2,
    do: value |> binary_part(1, byte_size(value) - 2) |> unescape_string()

  defp parse_quoted_value(_lone_quote), do: ""

  # The one reader of what `encode_value/1` writes, in a single left-to-right
  # pass, so an escaped backslash never starts a second escape. A backslash
  # sequence the writer never emits is kept as written, which is how this parser
  # has always read it, so a hand-edited file reads the same.
  defp unescape_string(value) do
    Regex.replace(~r/\\(u00[01][0-9A-Fa-f]|u007[Ff]|[\\"ntr])/, value, fn _escape, code ->
      unescape_char(code)
    end)
  end

  defp unescape_char("\\"), do: "\\"
  defp unescape_char("\""), do: "\""
  defp unescape_char("n"), do: "\n"
  defp unescape_char("t"), do: "\t"
  defp unescape_char("r"), do: "\r"
  defp unescape_char("u" <> hex), do: <<String.to_integer(hex, 16)>>

  # An element is a quoted string, with any comma or escaped quote inside it,
  # an array or an inline table, with every comma inside it, or a bare piece up
  # to the next comma. Splitting on every comma read the quoted `/tmp/a,/,b` as
  # three elements, one of them `/`.
  defp parse_list_value(value) do
    value |> binary_part(1, byte_size(value) - 2) |> elements() |> Enum.map(&parse_element/1)
  end

  # The pieces of an array's or an inline table's inside, each trimmed, split
  # on the commas outside a string and outside a balanced array or table.
  defp elements(inside) do
    pattern =
      ~r/(?:"(?:[^"\\]|\\.)*"|(?<group>\[(?:"(?:[^"\\]|\\.)*"|[^\[\]{}"]|(?&group))*\]|\{(?:"(?:[^"\\]|\\.)*"|[^\[\]{}"]|(?&group))*\})|[^,"]|")+/

    for [element] <- Regex.scan(pattern, inside, capture: :first), do: String.trim(element)
  end

  # An element in braces is an inline table (the settings record's entries,
  # `Setup.SettingsGeneration`), read where an array holds one. A value outside
  # an array is read as before, so an `[mcp.*]` block, whose own reader parses
  # its inline tables (`McpConfig`), keeps each as written.
  defp parse_element(element) do
    if wrapped?(element, "{", "}"), do: parse_inline_table(element), else: parse_value(element)
  end

  # Each `key = value` of an inline table, a key bare or quoted; a table
  # holding a part that is not one is kept as written, as every value this
  # parser does not take is.
  defp parse_inline_table(table) do
    pairs =
      for part <- elements(binary_part(table, 1, byte_size(table) - 2)),
          part != "",
          do: inline_pair(part)

    if Enum.all?(pairs, &match?({_key, _value}, &1)), do: Map.new(pairs), else: table
  end

  defp inline_pair(part) do
    case Regex.run(~r/\A("(?:[^"\\]|\\.)*"|[A-Za-z0-9_-]+)\s*=\s*(.*)\z/s, part,
           capture: :all_but_first
         ) do
      [~s(") <> _rest = key, value] -> {parse_quoted_value(key), parse_element(value)}
      [key, value] -> {key, parse_element(value)}
      nil -> :not_a_pair
    end
  end

  defp parse_float_value(value) do
    {float, ""} = Float.parse(value)
    float
  end

  defp wrapped?(value, left, right) do
    String.starts_with?(value, left) and String.ends_with?(value, right)
  end

  # One normalizer for every provider block, keyed on the descriptor's
  # `config_keys` allowlist (M12 §2.2). App-env input may carry
  # runtime-only baseline keys (e.g. the compile-time openai
  # default_temperature) — those are projected out here, exactly as the
  # bespoke per-provider normalizers always did. User-authored TOML gets
  # the stricter unknown-key raise in `validate_provider_section_keys!/2`
  # at the parse boundary.
  defp normalize_provider_block(nil, _descriptor), do: []

  defp normalize_provider_block(config, descriptor) do
    if descriptor.id == :openai and has_provider_key?(config), do: raise_old_provider_layout!()

    Enum.reduce(descriptor.config_keys, [], fn key, acc ->
      put_if_present(
        acc,
        key,
        normalize_provider_value(key, lookup(config, Atom.to_string(key), key))
      )
    end)
  end

  defp normalize_provider_value(:api_key, value), do: normalize_string(value)
  defp normalize_provider_value(:base_url, value), do: normalize_string(value)
  defp normalize_provider_value(:default_model, value), do: normalize_string(value)
  defp normalize_provider_value(:auth_mode, value), do: normalize_auth_mode(value)
  defp normalize_provider_value(:primary, value), do: normalize_bool(value)
  defp normalize_provider_value(:fast, value), do: normalize_bool(value)

  defp normalize_provider_value(:reasoning_effort, value),
    do: normalize_reasoning_effort(value)

  # User-authored TOML keys outside the descriptor's allowlist raise at
  # the parse boundary — a typo'd key must never be silently dropped
  # (M12 §4; Code Rule 6). The legacy `provider = ...` key keeps its more
  # specific migration message. A key the descriptor retired is accepted here
  # (an existing config.toml must keep booting) and dropped by
  # `normalize_provider_block/2`, which reads only the live keys, so the next
  # save writes the block without it; `normalize_providers/1` names it.
  defp validate_provider_section_keys!(nil, _descriptor), do: :ok

  defp validate_provider_section_keys!(config, descriptor) when is_map(config) do
    if descriptor.id == :openai and has_provider_key?(config), do: raise_old_provider_layout!()

    allowed =
      MapSet.new(descriptor.config_keys ++ descriptor.retired_config_keys, &Atom.to_string/1)

    unknown =
      config
      |> Map.keys()
      |> Enum.map(&to_string/1)
      |> Enum.reject(&MapSet.member?(allowed, &1))
      |> Enum.sort()

    if unknown == [] do
      :ok
    else
      raise ArgumentError, """
      config.toml [fermix_core.providers.#{descriptor.id}] has unknown key(s): #{Enum.join(unknown, ", ")}.

      Allowed keys: #{Enum.map_join(descriptor.config_keys, ", ", &Atom.to_string/1)}.
      Remove or fix the key(s); the daemon will not boot until this is fixed.
      """
    end
  end

  defp normalize_realtime(config) do
    config
    |> RealtimeConfig.normalize()
    |> RealtimeConfig.to_keyword()
  end

  # `[fermix_core.phone_calls]` (M94 §12). `PhoneCallsConfig.normalize/1`
  # refuses an unknown key and an invalid value, naming the section and each
  # key; `to_keyword/1` is its inverse, so the section survives
  # save→load→apply. A new section, so it carries no retired key to tolerate.
  defp normalize_phone_calls(config) do
    config
    |> PhoneCallsConfig.normalize()
    |> PhoneCallsConfig.to_keyword()
  end

  # `[fermix_core.computer_use]`. Value validation lives in
  # `ComputerUseConfig.normalize/1` (fail-loud per key); the persist path runs
  # `to_keyword/1` after it so the section survives save→load→apply.
  #
  # NO unknown-key refusal here, deliberately, unlike `computer_history` and
  # `harness`. This section has PERSISTED keys it no longer honors — every host
  # whose `config.toml` predates their removal still carries `display_width_px`,
  # `allowed_apps`, `confirm_consequential` and the rest — and `brew upgrade`
  # never rewrites `config.toml`. A refusal here would crash those daemons at
  # boot with no way back, and a curated list of retired keys only moves the
  # risk to whichever one is forgotten. `normalize/1` reads the keys it knows
  # and ignores the rest, which self-heals on the next save.
  defp normalize_computer_use(config) do
    config
    |> ComputerUseConfig.normalize()
    |> ComputerUseConfig.to_keyword()
  end

  # `[fermix_core.computer_history]` (MILESTONE_32). Value validation lives in
  # ComputerHistoryConfig.normalize (fail-loud per key). The persist path MUST
  # additionally run `ComputerHistoryConfig.to_keyword/1` (done at the
  # persistable_snapshot call site): normalize maps TOML spellings to internal
  # atoms one-way, and rendering those atoms verbatim wrote `"default_provider"`
  # to disk — a spelling the parser refuses, crashing the daemon on the next
  # load (2026-08-19). Unknown keys refuse boot at the parse boundary — a
  # default-off consent section has no keyless degrade path (Rule #12),
  # mirroring validate_harness_section_keys!/1. The accepted set is
  # `accepted_keys/0` (live + retired), so a key this release retired keeps
  # booting an existing config.toml; normalize drops it, and the sentence that
  # names it comes back beside the section (`{normalized, retired}`,
  # `ComputerHistoryConfig.retired_notices/1`).
  # The joined document's table is config.toml's with this machine's `enabled`
  # and `apps` (M97 §4), so a key it does not know is config.toml's; the
  # machine file's own are checked apart (`with_machine_history/2`). A
  # snapshot also holds `machine_summarizer` (`ComputerHistoryConfig.env_keys/0`).
  defp normalize_computer_history(
         config,
         keys \\ ComputerHistoryConfig.accepted_keys(),
         where \\ "config.toml"
       ) do
    validate_computer_history_section_keys!(config, keys, where)
    {ComputerHistoryConfig.normalize(config), ComputerHistoryConfig.retired_notices(config)}
  end

  defp validate_computer_history_section_keys!(nil, _keys, _where), do: :ok

  defp validate_computer_history_section_keys!(config, keys, where)
       when is_map(config) or is_list(config) do
    allowed = MapSet.new(keys, &Atom.to_string/1)

    unknown =
      config
      |> section_keys()
      |> Enum.reject(&MapSet.member?(allowed, &1))
      |> Enum.sort()

    if unknown == [] do
      :ok
    else
      raise ArgumentError, """
      #{where} [fermix_core.computer_history] has unknown key(s): #{Enum.join(unknown, ", ")}.

      Allowed keys: #{Enum.map_join(ComputerHistoryConfig.config_keys(), ", ", &Atom.to_string/1)}.
      Remove or fix the key(s); the daemon will not boot until this is fixed.
      """
    end
  end

  # `[fermix_core.transcription]` (M21). Speech-to-text has no keyless degrade
  # path, so config drift here must refuse boot rather than silently default
  # (Rule #12): a typo'd key, an unknown backend, or a non-positive max_file_mb
  # raises at the parse boundary, mirroring `normalize_generate_image/1`.
  # `backend` is one of the shipped backends, on-device `local` included — the
  # allowed set is the registry's, never a second list maintained here. `model`
  # is validated only as a string — a power user may pin any id the backend accepts.
  # Each backend has its own optional API-key slot (secure-on-save): openai/xai
  # keys OVERRIDE the reused chat-provider key; deepgram has no chat provider to
  # reuse, so its key is the only source.
  # `dictation_backend` is the backend live dictation uses, one that can go live;
  # absent, dictation uses `backend`. `speech_language` is the one language
  # on-device speech hears, a code `Transcription.Local.Packs` has a pack for;
  # absent, English.
  @transcription_keys ~w(backend dictation_backend model openai_api_key xai_api_key
                         deepgram_api_key max_file_mb speech_language)
  # The switch that put the unshipped on-device choice back in setup (M129):
  # accepted, dropped and named, so a home that set it boots.
  @retired_transcription %{
    "local_offered" =>
      "config.toml [fermix_core.transcription] local_offered is retired: speech on your " <>
        "computer is offered wherever this machine has a build, so the key is ignored, and " <>
        "the next settings save writes the file without it."
  }

  defp normalize_transcription(nil), do: []

  defp normalize_transcription(config) when is_map(config) or is_list(config) do
    validate_transcription_keys!(config)

    []
    |> put_if_present(
      :backend,
      normalize_transcription_backend(lookup(config, "backend", :backend))
    )
    |> put_if_present(
      :dictation_backend,
      normalize_dictation_backend(lookup(config, "dictation_backend", :dictation_backend))
    )
    |> put_if_present(:model, normalize_string(lookup(config, "model", :model)))
    |> put_if_present(
      :openai_api_key,
      normalize_string(lookup(config, "openai_api_key", :openai_api_key))
    )
    |> put_if_present(
      :xai_api_key,
      normalize_string(lookup(config, "xai_api_key", :xai_api_key))
    )
    |> put_if_present(
      :deepgram_api_key,
      normalize_string(lookup(config, "deepgram_api_key", :deepgram_api_key))
    )
    |> put_if_present(
      :max_file_mb,
      normalize_transcription_max_file_mb(lookup(config, "max_file_mb", :max_file_mb))
    )
    |> put_if_present(
      :speech_language,
      normalize_speech_language(lookup(config, "speech_language", :speech_language))
    )
  end

  defp normalize_transcription(_config), do: []

  defp retired_transcription(config) when is_map(config),
    do: for({key, sentence} <- @retired_transcription, is_map_key(config, key), do: sentence)

  defp retired_transcription(_config), do: []

  defp validate_transcription_keys!(config) do
    unknown =
      config
      |> section_keys()
      |> Enum.reject(&(&1 in @transcription_keys or is_map_key(@retired_transcription, &1)))
      |> Enum.sort()

    if unknown != [] do
      raise ArgumentError, """
      config.toml [fermix_core.transcription] has unknown key(s): #{Enum.join(unknown, ", ")}.

      Allowed keys: #{Enum.join(@transcription_keys, ", ")}.
      Remove or fix the key(s); the daemon will not boot until this is fixed.
      """
    end
  end

  defp normalize_transcription_backend(nil), do: nil

  defp normalize_transcription_backend(value) when is_atom(value),
    do: normalize_transcription_backend(Atom.to_string(value))

  defp normalize_transcription_backend(value) when is_binary(value) do
    backend = value |> String.trim() |> String.downcase()

    if backend in transcription_backend_names() do
      backend
    else
      raise ArgumentError, """
      config.toml [fermix_core.transcription] has an unknown backend: #{inspect(backend)}.

      Allowed backends: #{Enum.join(transcription_backend_names(), ", ")}.
      Remove or fix `backend`; the daemon will not boot until this is fixed.
      """
    end
  end

  defp normalize_dictation_backend(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" -> nil
      name -> validated_dictation_backend(name)
    end
  end

  defp normalize_dictation_backend(nil), do: nil
  defp normalize_dictation_backend(value), do: validated_dictation_backend(value)

  defp validated_dictation_backend(name) do
    allowed = for {live, _module} <- TranscriptionRegistry.live_backends(), do: to_string(live)

    if name in allowed do
      name
    else
      raise ArgumentError, """
      config.toml [fermix_core.transcription] has an unknown dictation_backend: #{inspect(name)}.

      Allowed backends: #{Enum.join(allowed, ", ")}, or blank for the one `backend` selects.
      Remove or fix `dictation_backend`; the daemon will not boot until this is fixed.
      """
    end
  end

  defp normalize_speech_language(nil), do: nil

  defp normalize_speech_language(value) when is_binary(value) do
    language = String.trim(value)

    if language in speech_language_codes() do
      language
    else
      raise ArgumentError, """
      config.toml [fermix_core.transcription] has an unknown speech_language: #{inspect(language)}.

      Allowed languages: #{Enum.join(speech_language_codes(), ", ")}.
      Remove or fix `speech_language`; the daemon will not boot until this is fixed.
      """
    end
  end

  defp normalize_speech_language(value) do
    raise ArgumentError,
          "config.toml [fermix_core.transcription] speech_language #{inspect(value)} " <>
            "must be a language code"
  end

  defp speech_language_codes, do: Enum.map(SpeechPacks.languages(), &elem(&1, 0))

  # The shipped backend set is the registry's: a backend added there becomes
  # selectable the same day, and one withdrawn stops parsing without a second
  # edit here.
  defp transcription_backend_names do
    Enum.map(TranscriptionRegistry.backends(), fn {name, _module} -> Atom.to_string(name) end)
  end

  defp normalize_transcription_max_file_mb(nil), do: nil

  defp normalize_transcription_max_file_mb(value) when is_integer(value) and value > 0, do: value

  defp normalize_transcription_max_file_mb(value) do
    raise ArgumentError,
          "config.toml [fermix_core.transcription] max_file_mb #{inspect(value)} " <>
            "must be a positive integer"
  end

  # `[fermix_core.meetings]` (M21 Phase 3). Same parse-boundary posture as
  # transcription: an unknown key or an unknown `transcription_backend` refuses
  # boot rather than being dropped, because a notetaker joining a real meeting
  # with a silently altered posture (announcement off, audio retained) is worse
  # than one that will not start. A blank `transcription_backend` is legal and
  # means "whatever the global transcription block selected" — `normalize_string/1`
  # turns it into an absent key, which is exactly what `Meetings.Config` reads
  # back as blank. `zoom_client_secret` is secure-on-save through SecretPaths.
  @meetings_keys ~w(enabled bot_name announce announce_message transcription_backend retain_audio zoom_account_id zoom_client_id zoom_client_secret zoom_ws_subscription_id)

  defp normalize_meetings(nil), do: []

  defp normalize_meetings(config) when is_map(config) or is_list(config) do
    validate_meetings_keys!(config)

    []
    |> put_if_present(:enabled, normalize_boolean(lookup(config, "enabled", :enabled)))
    |> put_if_present(:bot_name, normalize_string(lookup(config, "bot_name", :bot_name)))
    |> put_if_present(:announce, normalize_boolean(lookup(config, "announce", :announce)))
    |> put_if_present(
      :announce_message,
      normalize_string(lookup(config, "announce_message", :announce_message))
    )
    |> put_if_present(
      :transcription_backend,
      normalize_meetings_backend(lookup(config, "transcription_backend", :transcription_backend))
    )
    |> put_if_present(
      :retain_audio,
      normalize_boolean(lookup(config, "retain_audio", :retain_audio))
    )
    |> put_meetings_zoom(config)
  end

  defp normalize_meetings(_config), do: []

  defp put_meetings_zoom(keyword, config) do
    keyword
    |> put_if_present(
      :zoom_account_id,
      normalize_string(lookup(config, "zoom_account_id", :zoom_account_id))
    )
    |> put_if_present(
      :zoom_client_id,
      normalize_string(lookup(config, "zoom_client_id", :zoom_client_id))
    )
    |> put_if_present(
      :zoom_client_secret,
      normalize_string(lookup(config, "zoom_client_secret", :zoom_client_secret))
    )
    |> put_if_present(
      :zoom_ws_subscription_id,
      normalize_string(lookup(config, "zoom_ws_subscription_id", :zoom_ws_subscription_id))
    )
  end

  defp validate_meetings_keys!(config) do
    unknown =
      config
      |> section_keys()
      |> Enum.reject(&(&1 in @meetings_keys))
      |> Enum.sort()

    if unknown != [] do
      raise ArgumentError, """
      config.toml [fermix_core.meetings] has unknown key(s): #{Enum.join(unknown, ", ")}.

      Allowed keys: #{Enum.join(@meetings_keys, ", ")}.
      Remove or fix the key(s); the daemon will not boot until this is fixed.
      """
    end
  end

  defp normalize_meetings_backend(nil), do: nil

  defp normalize_meetings_backend(value) when is_atom(value),
    do: normalize_meetings_backend(Atom.to_string(value))

  defp normalize_meetings_backend(value) when is_binary(value) do
    case normalize_string(value) do
      nil -> nil
      name -> validated_meetings_backend(String.downcase(name))
    end
  end

  defp validated_meetings_backend(name) do
    if name in transcription_backend_names() do
      name
    else
      raise ArgumentError, """
      config.toml [fermix_core.meetings] has an unknown transcription_backend: #{inspect(name)}.

      Allowed backends: #{Enum.join(transcription_backend_names(), ", ")}, or blank for the
      one [fermix_core.transcription] selects.
      Remove or fix `transcription_backend`; the daemon will not boot until this is fixed.
      """
    end
  end

  # `{tools, retired}`: the image tool's backend is the setting here a build
  # retired (`normalize_image_backend/1`).
  defp normalize_tools(nil), do: {[], []}

  defp normalize_tools(config) when is_map(config) or is_list(config) do
    tools =
      []
      |> put_if_present(
        :web_search,
        normalize_web_search_tool(lookup(config, "web_search", :web_search))
      )
      |> put_if_present(
        :place_search,
        normalize_place_search_tool(lookup(config, "place_search", :place_search))
      )
      |> put_if_present(
        :tool_search,
        normalize_tool_search(lookup(config, "tool_search", :tool_search))
      )

    {generate_image, retired} =
      normalize_generate_image(lookup(config, "generate_image", :generate_image))

    {put_if_present(tools, :generate_image, generate_image), retired}
  end

  defp normalize_tools(_config), do: {[], []}

  # Tool-schema deferral flag (M10). `enabled` round-trips as a boolean; any
  # other shape is left for FermixCore.Capabilities.Deferral to reject loudly
  # at read time (config errors are boot errors).
  defp normalize_tool_search(nil), do: []

  defp normalize_tool_search(config) when is_map(config) or is_list(config),
    do: read_fields(config, tool_search_fields())

  defp normalize_tool_search(_config), do: []

  defp tool_search_fields, do: [enabled: &normalize_boolean/1]

  defp normalize_boolean(value) when value in @booleans, do: value
  defp normalize_boolean(value) when value in @boolean_words, do: value == "true"
  defp normalize_boolean(_other), do: nil

  # `{plugins, retired}`, the plugins this build retired dropped and named.
  defp normalize_plugins(nil), do: {[], []}

  defp normalize_plugins(config) when is_map(config) or is_list(config) do
    read = read_fields(config, plugins_fields())
    enabled = Keyword.get(read, :enabled)

    entries =
      config
      |> lookup("entries", :entries)
      |> normalize_named_sections([])
      |> Map.merge(normalize_named_sections(config, plugin_table_keys()))

    # `enabled` is nil when the key is absent, which is not the same as an empty
    # list — `put_if_present` has to keep seeing nil — so the two are dropped apart.
    retired =
      Enum.filter(Enum.uniq(List.wrap(enabled) ++ Map.keys(entries)), &Retired.retired?/1)

    plugins =
      read
      |> Keyword.replace(:enabled, drop_retired_names(enabled))
      |> put_if_present(:entries, Map.drop(entries, retired))

    {plugins, retired_plugins(retired)}
  end

  defp normalize_plugins(_config), do: {[], []}

  defp plugins_fields, do: [enabled: &normalize_string_list/1, dev_local: &normalize_string/1]

  # Every other key of `[fermix_core.plugins]` names a plugin's own table;
  # `entries` is the older spelling of the same tables.
  defp plugin_table_keys do
    for key <- [:entries | Keyword.keys(plugins_fields())],
        name <- [key, Atom.to_string(key)],
        do: name
  end

  # Dropped where the settings are read, so no caller starts a retired plugin,
  # and named by the read that drops it, so the operator learns the plugin is
  # gone rather than broken.
  defp drop_retired_names(nil), do: nil

  defp drop_retired_names(names) when is_list(names),
    do: Enum.reject(names, &Retired.retired?/1)

  defp retired_plugins([]), do: []

  defp retired_plugins(names) do
    [
      "retired plugin(s) #{inspect(Enum.sort(names))} dropped from [fermix_core.plugins]: " <>
        "this build no longer offers them, so they are not started and the next config save " <>
        "writes the file without them. Any credential you stored for them is left exactly as " <>
        "it is — revoke it at the source if you have not already."
    ]
  end

  defp normalize_oauth(nil), do: %{}

  defp normalize_oauth(config) when is_map(config) or is_list(config),
    do: normalize_named_sections(config, [])

  defp normalize_oauth(_config), do: %{}

  # Plugin api_key secrets are a flat string-keyed map (plugin name → value or
  # the @keyring sentinel), unlike oauth's nested client sections; `{secrets,
  # retired}`, a retired plugin's mapping dropped and named.
  defp normalize_plugin_secrets(secrets) when is_map(secrets) or is_list(secrets) do
    secrets
    |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    |> Enum.into(%{}, fn {key, value} -> {to_string(key), to_string(value)} end)
    |> drop_retired_secrets()
  end

  defp normalize_plugin_secrets(_secrets), do: {%{}, []}

  # The mapping goes with the plugin; the secret it points at does not. Deleting
  # a stored credential is the operator's call, so this names the plugin and
  # leaves the value where it is.
  defp drop_retired_secrets(secrets) do
    case Enum.filter(Map.keys(secrets), &Retired.retired?/1) do
      [] ->
        {secrets, []}

      names ->
        {Map.drop(secrets, names),
         [
           "retired plugin(s) #{inspect(Enum.sort(names))} dropped from " <>
             "[fermix_core.plugin_secrets]: the stored value itself is untouched."
         ]}
    end
  end

  defp normalize_named_sections(nil, _ignored_keys), do: %{}

  defp normalize_named_sections(config, ignored_keys) when is_map(config) do
    ignored = MapSet.new(Enum.map(ignored_keys, &to_string/1))

    config
    |> Enum.reject(fn {key, _value} -> MapSet.member?(ignored, to_string(key)) end)
    |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    |> Enum.into(%{}, fn {key, value} -> {to_string(key), normalize_named_section(value)} end)
  end

  defp normalize_named_sections(config, ignored_keys) when is_list(config) do
    ignored = MapSet.new(ignored_keys)

    config
    |> Enum.reject(fn {key, _value} -> MapSet.member?(ignored, key) end)
    |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    |> Enum.into(%{}, fn {key, value} -> {to_string(key), normalize_named_section(value)} end)
  end

  defp normalize_named_section(values) when is_map(values) do
    values
    |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    |> Enum.map(fn {key, value} -> {to_field_atom(key), value} end)
  end

  defp normalize_named_section(values) when is_list(values) do
    Enum.map(values, fn {key, value} -> {to_field_atom(key), value} end)
  end

  defp normalize_named_section(_values), do: []

  defp normalize_string_list(values) when is_list(values) do
    values
    |> Enum.map(&normalize_string/1)
    |> Enum.reject(&is_nil/1)
  end

  defp normalize_string_list(_values), do: nil

  defp normalize_web_search_tool(nil), do: []

  defp normalize_web_search_tool(config) when is_map(config) or is_list(config),
    do: read_fields(config, web_search_fields())

  defp normalize_web_search_tool(_config), do: []

  defp web_search_fields do
    [
      backend: &normalize_web_search_backend/1,
      tavily_api_key: &normalize_string/1,
      exa_api_key: &normalize_string/1,
      parallel_api_key: &normalize_string/1,
      brave_api_key: &normalize_string/1,
      perplexity_api_key: &normalize_string/1,
      firecrawl_api_key: &normalize_string/1
    ]
  end

  # `[fermix_core.tools.place_search]` (M72 §14.1): the one backend choice. An
  # unknown key or backend refuses the load by name (there is no backend to
  # limp along on that the operator did not choose), and the persist path
  # writes the string back through `to_keyword/1`, so a save round-trips.
  defp normalize_place_search_tool(config) do
    config
    |> PlaceSearchConfig.normalize()
    |> PlaceSearchConfig.to_keyword()
  end

  defp normalize_web_search_backend(value), do: listed_atom(value, @web_search_backends)

  # A value of `listed`, given as the atom or its name, or nil for any other.
  defp listed_atom(value, listed) when is_atom(value) and value != nil,
    do: if(value in listed, do: value)

  defp listed_atom(value, listed) when is_binary(value),
    do: Enum.find(listed, &(Atom.to_string(&1) == value))

  defp listed_atom(_value, _listed), do: nil

  # `[fermix_core.tools.generate_image]` (M15). Image generation has no keyless
  # degrade path, so config drift here must refuse boot rather than silently
  # default (Rule #12): a typo'd key or an unknown backend raises at the parse
  # boundary, mirroring `validate_provider_section_keys!/2`.
  @generate_image_keys ~w(backend model size google_api_key)

  defp normalize_generate_image(nil), do: {[], []}

  defp normalize_generate_image(config) when is_map(config) or is_list(config) do
    validate_generate_image_keys!(config)
    {backend, retired} = normalize_image_backend(lookup(config, "backend", :backend))

    generate_image =
      []
      |> put_if_present(:backend, backend)
      |> put_if_present(:model, normalize_string(lookup(config, "model", :model)))
      |> put_if_present(:size, normalize_string(lookup(config, "size", :size)))
      |> put_if_present(
        :google_api_key,
        normalize_string(lookup(config, "google_api_key", :google_api_key))
      )

    {generate_image, retired}
  end

  defp normalize_generate_image(_config), do: {[], []}

  defp validate_generate_image_keys!(config) do
    unknown =
      config
      |> section_keys()
      |> Enum.reject(&(&1 in @generate_image_keys))
      |> Enum.sort()

    if unknown != [] do
      raise ArgumentError, """
      config.toml [fermix_core.tools.generate_image] has unknown key(s): #{Enum.join(unknown, ", ")}.

      Allowed keys: #{Enum.join(@generate_image_keys, ", ")}.
      Remove or fix the key(s); the daemon will not boot until this is fixed.
      """
    end
  end

  defp section_keys(config) when is_map(config),
    do: config |> Map.keys() |> Enum.map(&to_string/1)

  defp section_keys(config) when is_list(config),
    do: Enum.map(config, fn {key, _value} -> to_string(key) end)

  # Enum validator: a chosen backend must be one Fermix ships, else boot
  # refuses. `nil` is a partial config (backend not chosen yet) — the runtime
  # `Media.Registry` then fails loud with the supported list. Stricter than
  # `normalize_web_search_backend/1`'s silent-nil because a mistyped media
  # backend has no keyless fallback to limp along on.
  #
  # A backend this build retired is not a typo: an existing config.toml that
  # names it must keep booting. It is accepted and dropped, which leaves the
  # image tool with no backend (it refuses until one is chosen) and the next
  # save writes the file without it (the `ComputerHistory.Config.retired_keys/0`
  # precedent), and it comes back named, with the backends that replace it
  # (`{backend, retired}`). The live set is the media registry's, never a
  # second list maintained here.
  @retired_image_backends ~w(openai_codex)

  defp normalize_image_backend(nil), do: {nil, []}

  defp normalize_image_backend(value) when is_atom(value),
    do: normalize_image_backend(Atom.to_string(value))

  defp normalize_image_backend(value) when is_binary(value) do
    backend = value |> String.trim() |> String.downcase()

    cond do
      backend in image_backend_names() ->
        {backend, []}

      backend in @retired_image_backends ->
        {nil, [retired_image_backend(backend)]}

      true ->
        raise ArgumentError, """
        config.toml [fermix_core.tools.generate_image] has an unknown backend: #{inspect(backend)}.

        Allowed backends: #{Enum.join(image_backend_names(), ", ")}.
        Remove or fix `backend`; the daemon will not boot until this is fixed.
        """
    end
  end

  defp image_backend_names, do: :image |> MediaRegistry.providers() |> Enum.sort()

  defp retired_image_backend(backend) do
    "config.toml [fermix_core.tools.generate_image] backend #{inspect(backend)} is retired: " <>
      "this build no longer has it, so image generation stays off until you choose " <>
      "#{Enum.join(image_backend_names(), ", ")} in setup, and the next settings save " <>
      "writes the file without it."
  end

  # Canonical enum + per-provider mapping live in ReasoningEffort.
  # Returns the atom on success, or nil on unknown input — consistent
  # with the rest of this module (normalize_auth_mode, normalize_mode).
  # Hand-edited TOML with an invalid effort silently drops to nil; the
  # wizard never writes an invalid value, and route_resolver still
  # validates at the public boundary, so misconfig surfaces cleanly.
  # `minimal` (removed from the enum) migrates up to `low` so an upgrade
  # with a persisted `minimal` keeps working instead of dropping to nil.
  @retired_reasoning_effort "minimal"

  defp normalize_reasoning_effort(nil), do: nil

  defp normalize_reasoning_effort(value) do
    case value |> migrate_reasoning_effort() |> ReasoningEffort.parse() do
      {:ok, level} -> level
      :error -> nil
    end
  end

  defp migrate_reasoning_effort(:minimal), do: :low

  defp migrate_reasoning_effort(value) when is_binary(value),
    do: if(fold(value) == @retired_reasoning_effort, do: :low, else: value)

  defp migrate_reasoning_effort(value), do: value

  defp fold(value), do: value |> String.trim() |> String.downcase()

  defp normalize_bool(value) when value in @booleans, do: value
  defp normalize_bool(_value), do: nil

  defp has_provider_key?(config) when is_map(config) do
    Map.has_key?(config, "provider") or Map.has_key?(config, :provider)
  end

  defp has_provider_key?(config) when is_list(config) do
    Keyword.has_key?(config, :provider)
  end

  defp has_provider_key?(_), do: false

  defp raise_old_provider_layout! do
    raise """
    config.toml has `provider = ...` under [fermix_core.providers.openai].

    M4.10 moved provider selection to [fermix_core.agent]. Edit ~/.fermix/config.toml:

        [fermix_core.agent]
        provider = "openai_codex"   # or "openai" or "anthropic"

    and remove the `provider` key from the [fermix_core.providers.openai] block.
    The daemon will not boot until this is fixed.
    """
  end

  # The legacy [fermix_core.agent] provider key is migration input; an
  # unknown value used to silently normalize to nil and boot on the
  # default provider — the worst silent failure the provider playbook
  # recorded (M12 §2.3-1). Fail loud instead.
  defp normalize_provider(nil), do: nil

  defp normalize_provider(value) when is_atom(value) do
    if value in Descriptor.ids() do
      value
    else
      raise_unknown_agent_provider!(value)
    end
  end

  defp normalize_provider(value) when is_binary(value) do
    Enum.find(Descriptor.ids(), &(Atom.to_string(&1) == value)) ||
      raise_unknown_agent_provider!(value)
  end

  defp normalize_provider(value), do: raise_unknown_agent_provider!(value)

  defp raise_unknown_agent_provider!(value) do
    raise ArgumentError,
          "config.toml [fermix_core.agent] provider = #{inspect(value)} is unknown; " <>
            "expected one of #{Enum.map_join(Descriptor.ids(), ", ", &Atom.to_string/1)}. " <>
            "Fix or remove the key; the daemon will not boot until this is fixed."
  end

  defp normalize_personalization(nil), do: []

  defp normalize_personalization(config), do: read_fields(config, personalization_fields())

  defp personalization_fields do
    [
      user_name: &normalize_string/1,
      timezone: &normalize_string/1,
      communication_style: &normalize_string/1
    ]
  end

  defp normalize_agent(nil), do: []
  defp normalize_agent(config), do: read_fields(config, agent_fields())

  defp agent_fields, do: [name: &normalize_string/1, provider: &normalize_provider/1]

  defp normalize_jobs(nil), do: []
  defp normalize_jobs(config), do: read_fields(config, jobs_fields())

  # `default_delivery_target` is a table of its own (`delivery_target_fields/0`).
  defp jobs_fields do
    [
      default_delivery_mode: &normalize_delivery_mode/1,
      default_delivery_target: &normalize_default_delivery_target/1,
      network_readiness_enabled: &normalize_boolean/1,
      confirm_sign_in_jobs: &normalize_boolean/1,
      every_tool_jobs: &normalize_string/1
    ]
  end

  defp normalize_routing(nil), do: []

  # subagent_*/cron_*/meeting_*/filter_* drive delegated-worker, scheduled-job,
  # meeting-summary and cue-filter model selection (M60 §8.2 for filter_*;
  # docs/design/SUBAGENT_MODEL_SELECTION.md for the rest);
  # kept lax strings here and validated at the consumption seam by
  # FermixCore.Providers.RoutingOverrides.
  defp normalize_routing(config), do: read_fields(config, routing_fields())

  defp routing_fields do
    for key <-
          ~w(subagent_provider subagent_model subagent_reasoning_effort cron_provider
             cron_model cron_reasoning_effort meeting_provider meeting_model
             meeting_reasoning_effort filter_provider filter_model filter_reasoning_effort)a,
        do: {key, &normalize_string/1}
  end

  defp normalize_compaction(config), do: CompactionConfig.normalize(config)

  # `[fermix_core.network]` (the outbound proxy). `Egress.normalize/1` validates
  # every value and refuses an unknown key: a misspelt `proxy` must stop the
  # boot, not leave the daemon dialing direct on a host that may not (Rule #12).
  defp normalize_network(config), do: Egress.normalize(config)

  # `[fermix_core.harness]` (coding-harness substrate). Value validation lives in
  # HarnessConfig.normalize (fail-loud per key). Unknown keys are rejected here at
  # the parse boundary — the harness has no keyless degrade path, so a typo'd key
  # must refuse boot rather than silently drop (Rule #12), mirroring
  # validate_provider_section_keys!/2.
  defp normalize_harness(config) do
    validate_harness_section_keys!(config)
    HarnessConfig.normalize(config)
  end

  defp validate_harness_section_keys!(nil), do: :ok

  defp validate_harness_section_keys!(config) when is_map(config) or is_list(config) do
    allowed = MapSet.new(HarnessConfig.accepted_keys(), &Atom.to_string/1)

    unknown =
      config
      |> section_keys()
      |> Enum.reject(&MapSet.member?(allowed, &1))
      |> Enum.sort()

    if unknown == [] do
      :ok
    else
      raise ArgumentError, """
      config.toml [fermix_core.harness] has unknown key(s): #{Enum.join(unknown, ", ")}.

      Allowed keys: #{Enum.map_join(HarnessConfig.config_keys(), ", ", &Atom.to_string/1)}.
      Remove or fix the key(s); the daemon will not boot until this is fixed.
      """
    end
  end

  # `[fermix_core.browser]`. Four keys are settable (`BrowserConfig.config_keys/0`):
  # `allowed_hosts`, the documented recovery for a host the browser policy
  # refuses, `default_profile`, how tasks run, `max_tabs`, and `launch_app`,
  # whether the engine may open the Fermix app for its browser pane. Every
  # other field of `Browser.Config` is a timeout, a buffer size or a profile
  # shape: tuning, which stays an internal constant.
  #
  # Unknown keys are rejected here at the parse boundary rather than dropped. The
  # keys an operator most plausibly writes (`action_timeout_ms`) are REAL struct
  # fields, so a silent drop would leave a config.toml line that reads as if it
  # were in force and is not — the failure this whole section exists to end.
  # Value validation lives in `Config.current/1`, which runs on every read, is
  # surfaced by `fermix doctor`, and refuses a management write before it lands.
  defp normalize_browser(config) do
    validate_browser_section_keys!(config)
    BrowserConfig.normalize(config)
  end

  defp validate_browser_section_keys!(nil), do: :ok

  defp validate_browser_section_keys!(config) when is_map(config) or is_list(config) do
    allowed = MapSet.new(BrowserConfig.config_keys(), &Atom.to_string/1)

    unknown =
      config
      |> section_keys()
      |> Enum.reject(&MapSet.member?(allowed, &1))
      |> Enum.sort()

    if unknown == [] do
      :ok
    else
      raise ArgumentError, """
      config.toml [fermix_core.browser] has unknown key(s): #{Enum.join(unknown, ", ")}.

      Allowed keys: #{Enum.map_join(BrowserConfig.config_keys(), ", ", &Atom.to_string/1)}.
      Browser timeouts, buffer sizes and the other caps are internal constants, not config.
      Remove or fix the key(s); the daemon will not boot until this is fixed.
      """
    end
  end

  # `[fermix_core.skill_curation]` (MILESTONE_26_SKILL_CURATION §6.1). Value
  # validation lives in SkillCurationConfig.normalize (fail-loud per key);
  # unknown keys are rejected here at the parse boundary, mirroring
  # validate_harness_section_keys!/1.
  defp normalize_skill_curation(config) do
    validate_skill_curation_section_keys!(config)
    SkillCurationConfig.normalize(config)
  end

  defp validate_skill_curation_section_keys!(nil), do: :ok

  defp validate_skill_curation_section_keys!(config) when is_map(config) or is_list(config) do
    allowed = MapSet.new(SkillCurationConfig.config_keys(), &Atom.to_string/1)

    unknown =
      config
      |> section_keys()
      |> Enum.reject(&MapSet.member?(allowed, &1))
      |> Enum.sort()

    if unknown == [] do
      :ok
    else
      raise ArgumentError, """
      config.toml [fermix_core.skill_curation] has unknown key(s): #{Enum.join(unknown, ", ")}.

      Allowed keys: #{Enum.map_join(SkillCurationConfig.config_keys(), ", ", &Atom.to_string/1)}.
      Remove or fix the key(s); the daemon will not boot until this is fixed.
      """
    end
  end

  # `[fermix_core.open_loops]` (MILESTONE_78_OPEN_LOOPS §10), wired as skill
  # curation is: value validation lives in OpenLoopsConfig.normalize (fail-loud
  # per key); unknown keys are rejected here at the parse boundary.
  defp normalize_open_loops(config) do
    validate_open_loops_section_keys!(config)
    OpenLoopsConfig.normalize(config)
  end

  defp validate_open_loops_section_keys!(nil), do: :ok

  defp validate_open_loops_section_keys!(config) when is_map(config) or is_list(config) do
    allowed = MapSet.new(OpenLoopsConfig.config_keys(), &Atom.to_string/1)

    unknown =
      config
      |> section_keys()
      |> Enum.reject(&MapSet.member?(allowed, &1))
      |> Enum.sort()

    if unknown == [] do
      :ok
    else
      raise ArgumentError, """
      config.toml [fermix_core.open_loops] has unknown key(s): #{Enum.join(unknown, ", ")}.

      Allowed keys: #{Enum.map_join(OpenLoopsConfig.config_keys(), ", ", &Atom.to_string/1)}.
      Check-in timing and caps are internal constants, not config.
      Remove or fix the key(s); the daemon will not boot until this is fixed.
      """
    end
  end

  # `[fermix_core.trace_retention]`, wired as open loops is: value validation
  # lives in TraceRetentionConfig.normalize (fail-loud per key); unknown keys
  # are rejected here at the parse boundary.
  defp normalize_trace_retention(config) do
    validate_trace_retention_section_keys!(config)
    TraceRetentionConfig.normalize(config)
  end

  defp validate_trace_retention_section_keys!(nil), do: :ok

  defp validate_trace_retention_section_keys!(config) when is_map(config) or is_list(config) do
    allowed = MapSet.new(TraceRetentionConfig.config_keys(), &Atom.to_string/1)

    unknown =
      config
      |> section_keys()
      |> Enum.reject(&MapSet.member?(allowed, &1))
      |> Enum.sort()

    if unknown == [] do
      :ok
    else
      raise ArgumentError, """
      config.toml [fermix_core.trace_retention] has unknown key(s): #{Enum.join(unknown, ", ")}.

      Allowed keys: #{Enum.map_join(TraceRetentionConfig.config_keys(), ", ", &Atom.to_string/1)}.
      The store's bounds (days and size) are internal constants, not config.
      Remove or fix the key(s); the daemon will not boot until this is fixed.
      """
    end
  end

  # `[fermix_core.cues]` with its source and mandate sections (M60 §6.2,
  # §10.1). `CuesConfig.normalize/1` refuses an unknown key at every level,
  # naming the section, and validates every value (fail-loud per key).
  defp normalize_cues(config), do: CuesConfig.normalize(config)

  defp normalize_memory(nil), do: []

  defp normalize_memory(config) when is_map(config) or is_list(config),
    do: read_fields(config, memory_fields())

  defp memory_fields do
    [
      review_interval_hours: &normalize_non_negative_integer(&1, :review_interval_hours),
      review_max_messages: &normalize_positive_memory_integer(&1, :review_max_messages),
      review_input_token_budget:
        &normalize_positive_memory_integer(&1, :review_input_token_budget),
      review_failure_backoff_ms: &normalize_non_negative_integer(&1, :review_failure_backoff_ms)
    ]
  end

  defp normalize_positive_memory_integer(nil, _key), do: nil

  defp normalize_positive_memory_integer(value, _key) when is_integer(value) and value > 0,
    do: value

  defp normalize_positive_memory_integer(value, key) do
    raise ArgumentError,
          "invalid memory.#{key} #{inspect(value)}; expected positive integer"
  end

  defp normalize_non_negative_integer(nil, _key), do: nil

  defp normalize_non_negative_integer(value, _key) when is_integer(value) and value >= 0,
    do: value

  defp normalize_non_negative_integer(value, key) do
    raise ArgumentError,
          "invalid memory.#{key} #{inspect(value)}; expected non-negative integer"
  end

  defp normalize_delivery_mode(value) when is_atom(value) and value != nil,
    do: normalize_delivery_mode(Atom.to_string(value))

  defp normalize_delivery_mode(value) when value in @delivery_modes, do: value
  defp normalize_delivery_mode(_value), do: nil

  defp normalize_default_delivery_target(nil), do: nil

  defp normalize_default_delivery_target(target) when is_map(target) or is_list(target) do
    case target |> read_fields(delivery_target_fields()) |> Enum.reverse() do
      [] -> nil
      values -> values
    end
  end

  defp normalize_default_delivery_target(_target), do: nil

  defp delivery_target_fields do
    for key <-
          ~w(platform channel chat_id reply_target target recipient channel_id thread_ts
             message_thread_id reply_to)a,
        do: {key, &normalize_string/1}
  end

  defp normalize_telegram(nil), do: []

  defp normalize_telegram(config), do: read_fields(config, telegram_fields())

  defp telegram_fields,
    do: channel_fields(&normalize_mode/1, [bot_token: &normalize_string/1], :allowed_user_ids)

  defp normalize_whatsapp(nil), do: []
  defp normalize_whatsapp(config), do: read_fields(config, whatsapp_fields())

  defp whatsapp_fields do
    channel_fields(
      &normalize_mode/1,
      [
        access_token: &normalize_string/1,
        phone_number_id: &normalize_string/1,
        verify_token: &normalize_string/1,
        app_secret: &normalize_string/1
      ],
      :allowed_sender_ids
    )
  end

  defp normalize_discord(nil), do: []
  defp normalize_discord(config), do: read_fields(config, discord_fields())

  defp discord_fields do
    channel_fields(
      &normalize_mode/1,
      [bot_token: &normalize_string/1, bot_user_id: &normalize_string/1],
      :allowed_user_ids
    )
  end

  defp normalize_slack(nil), do: []
  defp normalize_slack(config), do: read_fields(config, slack_fields())

  defp slack_fields do
    channel_fields(
      &normalize_slack_mode/1,
      [
        bot_token: &normalize_string/1,
        signing_secret: &normalize_string/1,
        app_token: &normalize_string/1
      ],
      :allowed_user_ids
    )
  end

  # How Slack events arrive (M75): the Events API webhook, or Socket Mode.
  # Accepts the file's strings and the atoms this returns, so a save of the
  # live snapshot renders the same spelling back; refuses anything else by name.
  defp normalize_slack_mode(nil), do: nil
  defp normalize_slack_mode(mode) when mode in [:webhook, :socket], do: mode
  defp normalize_slack_mode(mode) when mode in @slack_modes, do: String.to_existing_atom(mode)

  defp normalize_slack_mode(other) do
    raise ArgumentError,
          ~s(config.toml [fermix_channels.slack] mode must be "webhook" or "socket", and ) <>
            "#{inspect(other)} is not. Fix it; the daemon will not boot until this is fixed."
  end

  defp normalize_signal(nil), do: []

  defp normalize_signal(config), do: read_fields(config, signal_fields())

  defp signal_fields do
    channel_fields(
      &normalize_mode/1,
      [account: &normalize_string/1, cli_path: &normalize_string/1],
      :allowed_sender_ids
    )
  end

  # A chat channel's keys, in the order its reader reads them: whether it runs,
  # how it connects (`mode`), its streaming opt-in, its own credentials
  # (`own`), who may command it, and the key of the ids it takes messages from
  # (`ids`).
  defp channel_fields(mode, own, ids) do
    [enabled: &Function.identity/1, mode: mode, streaming: &normalize_streaming/1] ++
      own ++
      [owner_user_id: &normalize_string/1, command_allowlist: &listed_ids/1] ++
      [{ids, &listed_ids/1}]
  end

  # The ACP agent surface (M29 §4): `enabled` is the whole knob. It carries no
  # credential, no ingress list, no owner and no streaming opt-in (its `:raw`
  # tier is decided before the config consult), so nothing else is accepted.
  defp normalize_acp(nil), do: []
  defp normalize_acp(config), do: read_fields(config, acp_fields())

  defp acp_fields, do: [enabled: &Function.identity/1]

  # The accessory link (M91). `AccessoriesConfig.normalize/1` refuses a
  # non-boolean `enabled` by name and ignores keys it does not know (a later
  # phase's keys must not stop a rolled-back daemon's boot); `to_keyword/1` is
  # its inverse and omits the off default. The file and application
  # environment hold the same keyword: `[]` or `[enabled: true]`.
  defp normalize_accessories(config) do
    config
    |> AccessoriesConfig.normalize()
    |> AccessoriesConfig.to_keyword()
  end

  # The iMessage channel (M54 §11). Every value that would otherwise be dropped
  # or guessed refuses the load with its key named: an id that is not a quoted
  # string (M53 OWN-2: an unquoted `+1555…` is a TOML integer that has already
  # lost its `+`), `"draft"` streaming on a channel that cannot edit, and the
  # `posture` key an earlier build wrote. The account is no longer chosen: the
  # helper derives it when it confirms the recipients, so a leftover `posture`
  # is refused by name rather than silently ignored. Handles are normalized
  # here, once, so the owner the authorizer compares and the one the helper
  # confirmed are the same string. `mode` is not a key: the registry fixes the
  # transport.
  defp normalize_imessage(nil), do: []

  defp normalize_imessage(config) when is_map(config) or is_list(config) do
    refuse_imessage_posture!(lookup(config, Atom.to_string(@imessage_posture), @imessage_posture))

    config
    |> read_fields(imessage_fields())
    # `read_fields/2` lists them last first; reversed, the section renders in
    # the order the keys are documented in.
    |> Enum.reverse()
    |> validate_imessage!()
  end

  defp normalize_imessage(config) do
    raise ArgumentError,
          "invalid fermix_channels.imessage #{inspect(config)}; expected a table"
  end

  defp imessage_fields do
    [
      enabled: &imessage_enabled/1,
      owner_user_id: &imessage_owner/1,
      allowed_sender_ids: &imessage_ids(&1, :allowed_sender_ids),
      command_allowlist: &imessage_ids(&1, :command_allowlist),
      streaming: &normalize_streaming/1
    ]
  end

  defp imessage_enabled(value) when is_nil(value) or is_boolean(value), do: value

  defp imessage_enabled(value) do
    raise ArgumentError,
          "fermix_channels.imessage.enabled #{inspect(value)} must be true or false"
  end

  defp refuse_imessage_posture!(nil), do: :ok

  defp refuse_imessage_posture!(_value) do
    raise ArgumentError,
          "fermix_channels.imessage.posture is no longer used; remove it. Fermix Messages " <>
            "works out the account when you confirm who Fermix may message"
  end

  defp imessage_owner(nil), do: nil
  defp imessage_owner(value) when is_binary(value), do: imessage_handle(value)

  defp imessage_owner(value) do
    raise ArgumentError,
          "fermix_channels.imessage.owner_user_id must be a quoted string, " <>
            "such as \"+15551234567\"; got #{inspect(value)}"
  end

  defp imessage_ids(nil, _key), do: nil

  defp imessage_ids(ids, key) when is_list(ids) do
    if Enum.all?(ids, &is_binary/1) do
      ids |> Enum.map(&imessage_handle/1) |> Enum.reject(&is_nil/1)
    else
      refuse_imessage_ids(ids, key)
    end
  end

  defp imessage_ids(ids, key), do: refuse_imessage_ids(ids, key)

  defp refuse_imessage_ids(ids, key) do
    raise ArgumentError,
          "fermix_channels.imessage.#{key} must list quoted strings, " <>
            "such as [\"+15551234567\"]; got #{inspect(ids)}"
  end

  defp imessage_handle(value) do
    case {String.trim(value), IMessage.normalize_handle(value)} do
      {"", _} -> nil
      {_handle, {:ok, normalized}} -> normalized
      {handle, {:error, :invalid_handle}} -> refuse_imessage_handle(handle)
    end
  end

  defp refuse_imessage_handle(handle) do
    raise ArgumentError,
          "fermix_channels.imessage: #{inspect(handle)} is not an iMessage handle; " <>
            "expected a phone number with its country code, such as \"+15551234567\", " <>
            "or an email address"
  end

  defp validate_imessage!(fields) do
    if Keyword.get(fields, :streaming) == @imessage_streaming_refused do
      raise ArgumentError,
            "fermix_channels.imessage.streaming \"draft\" is not supported: iMessage " <>
              "cannot edit a sent message; expected \"block\" or \"off\""
    end

    fields
  end

  defp normalize_mobile(nil), do: {[], []}

  # Android push straight through FCM was retired before any release shipped
  # it. A config.toml that still carries its `fcm` table is not a typo and must
  # keep booting: the table is accepted and dropped, so its keychain sentinel is
  # never read and the next save writes the file without it, and it comes back
  # named (`{mobile, retired}`).
  defp normalize_mobile(config) when is_map(config) or is_list(config) do
    validate_mobile_keys!(config, ["fcm" | @mobile_keys], "mobile")
    push = lookup(config, "push", :push)

    mobile =
      []
      |> put_if_present(:enabled, normalize_mobile_boolean(config, :enabled))
      |> put_if_present(:iroh, normalize_mobile_boolean(config, :iroh))
      |> put_if_present(:mode, normalize_mobile_mode(lookup(config, "mode", :mode)))
      |> put_if_present(:port, normalize_mobile_port(lookup(config, "port", :port)))
      |> put_if_present(:bind, normalize_mobile_bind(config))
      |> put_if_present(:advertise_mdns, normalize_mobile_boolean(config, :advertise_mdns))
      |> put_streaming(config)
      |> put_if_present(
        :max_media_bytes,
        normalize_mobile_positive_integer(config, :max_media_bytes)
      )
      |> put_if_present(
        :media_store_max_bytes,
        normalize_mobile_positive_integer(config, :media_store_max_bytes)
      )
      |> put_mobile_push(push)

    {mobile, retired_mobile_fcm(lookup(config, "fcm", :fcm))}
  end

  defp normalize_mobile(config) do
    raise ArgumentError, "invalid mobile config #{inspect(config)}; expected a table"
  end

  defp retired_mobile_fcm(nil), do: []

  defp retired_mobile_fcm(_fcm) do
    [
      "config.toml [fermix_channels.mobile.fcm] is retired: Android phones are pushed " <>
        "through Fermix's push relay with no settings, so the table is ignored, and the next " <>
        "settings save writes the file without it."
    ]
  end

  defp put_mobile_push(fields, nil), do: fields

  defp put_mobile_push(fields, push) when is_map(push) or is_list(push) do
    validate_mobile_keys!(push, @mobile_push_keys, "mobile.push")

    normalized =
      []
      |> put_if_present(:enabled, normalize_mobile_boolean(push, :enabled, "mobile.push"))
      |> put_if_present(:team_id, normalize_mobile_string(push, :team_id, "mobile.push"))
      |> put_if_present(:key_id, normalize_mobile_string(push, :key_id, "mobile.push"))
      |> put_if_present(:key, normalize_mobile_string(push, :key, "mobile.push"))
      |> put_if_present(:topic, normalize_mobile_string(push, :topic, "mobile.push"))
      |> put_if_present(
        :environment,
        normalize_mobile_environment(lookup(push, "environment", :environment))
      )

    Keyword.put(fields, :push, normalized)
  end

  defp put_mobile_push(_fields, push) do
    raise ArgumentError, "invalid mobile.push #{inspect(push)}; expected a table"
  end

  defp validate_mobile_keys!(config, allowed, label) do
    unknown = config |> section_keys() |> Enum.reject(&(&1 in allowed)) |> Enum.sort()

    if unknown != [] do
      raise ArgumentError,
            "invalid #{label} config; unknown key(s): #{Enum.join(unknown, ", ")}"
    end
  end

  defp normalize_mobile_boolean(config, key, label \\ "mobile") do
    case lookup(config, Atom.to_string(key), key) do
      nil -> nil
      value when is_boolean(value) -> value
      value -> raise ArgumentError, "invalid #{label}.#{key} #{inspect(value)}; expected boolean"
    end
  end

  defp normalize_mobile_string(config, key, label \\ "mobile") do
    case lookup(config, Atom.to_string(key), key) do
      nil ->
        nil

      value when is_binary(value) ->
        case String.trim(value) do
          "" -> raise ArgumentError, "invalid #{label}.#{key} #{inspect(value)}; expected string"
          normalized -> normalized
        end

      value ->
        raise ArgumentError, "invalid #{label}.#{key} #{inspect(value)}; expected string"
    end
  end

  defp normalize_mobile_positive_integer(config, key) do
    case lookup(config, Atom.to_string(key), key) do
      nil ->
        nil

      value when is_integer(value) and value > 0 ->
        value

      value ->
        raise ArgumentError, "invalid mobile.#{key} #{inspect(value)}; expected positive integer"
    end
  end

  # The listener parses `bind` as an IP literal, and it does that at boot inside
  # a supervised child: a typo there is a daemon-killing stop on an install that
  # is already paired. Reject it here, where every other mobile key is decided.
  defp normalize_mobile_bind(config) do
    case normalize_mobile_string(config, :bind) do
      nil -> nil
      value -> parsed_mobile_bind(value)
    end
  end

  # Strict parsing on purpose: `:inet.parse_address/1` still accepts the
  # inet_aton short forms, so a truncated "0.0.0" would sail through the gate
  # and bind an address the operator never wrote.
  defp parsed_mobile_bind(value) do
    case :inet.parse_strict_address(String.to_charlist(value)) do
      {:ok, _address} ->
        value

      {:error, _reason} ->
        raise ArgumentError, "invalid mobile.bind #{inspect(value)}; expected an IP address"
    end
  end

  defp normalize_mobile_port(nil), do: nil
  defp normalize_mobile_port(value) when is_integer(value) and value in 1..65_535, do: value

  defp normalize_mobile_port(value) do
    raise ArgumentError, "invalid mobile.port #{inspect(value)}; expected integer 1..65535"
  end

  defp normalize_mobile_mode(nil), do: nil
  defp normalize_mobile_mode(:listener), do: :listener

  defp normalize_mobile_mode(value) when value in @mobile_modes,
    do: String.to_existing_atom(value)

  defp normalize_mobile_mode(value) do
    raise ArgumentError, "invalid mobile.mode #{inspect(value)}; expected listener"
  end

  defp normalize_mobile_environment(nil), do: nil

  defp normalize_mobile_environment(value) when value in @push_environments, do: value

  defp normalize_mobile_environment(value) do
    raise ArgumentError,
          "invalid mobile.push.environment #{inspect(value)}; expected development or production"
  end

  defp normalize_auth_mode(value), do: listed_atom(value, @auth_modes)

  defp normalize_mode(value), do: listed_atom(value, @channel_modes)

  # Channel streaming opt-in (docs/design/CHANNEL_STREAMING.md §7). Shared by
  # every channel normalizer so a misconfigured opt-in on ANY channel is
  # visible to doctor instead of being dropped by the allowlist.
  defp put_streaming(fields, config) do
    put_if_present(
      fields,
      :streaming,
      normalize_streaming(lookup(config, "streaming", :streaming))
    )
  end

  defp normalize_streaming(nil), do: nil
  defp normalize_streaming(value) when value in @streaming_values, do: value

  defp normalize_streaming(value) do
    raise ArgumentError,
          "invalid channel streaming #{inspect(value)}; expected \"off\", \"draft\", or \"block\""
  end

  defp normalize_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_string(_value), do: nil

  # A list of ids as written, `[]` for a value that is not a list; nil, for a
  # key the table does not set, leaves the key out.
  defp listed_ids(nil), do: nil
  defp listed_ids(ids) when is_list(ids), do: ids
  defp listed_ids(_ids), do: []

  # A section as its reader reads it: each key of `fields`, the section's one
  # key list (`settings_keys/0` returns the same), that the table sets,
  # through that key's normalizer, which answers nil for a key it leaves out.
  # `put_if_present/3` prepends, so the keyword lists them last first.
  defp read_fields(config, fields) do
    Enum.reduce(fields, [], fn {key, normalize}, acc ->
      put_if_present(acc, key, normalize.(lookup(config, Atom.to_string(key), key)))
    end)
  end

  defp lookup(config, string_key, atom_key) when is_map(config) do
    Map.get(config, string_key, Map.get(config, atom_key))
  end

  defp lookup(config, _string_key, atom_key) when is_list(config) do
    Keyword.get(config, atom_key)
  end

  defp to_field_atom(key) when is_atom(key), do: key
  defp to_field_atom(key) when is_binary(key), do: Map.get(@dynamic_section_fields, key, key)

  defp put_if_present(keyword, _key, nil), do: keyword
  defp put_if_present(keyword, key, value), do: Keyword.put(keyword, key, value)

  # The keys of the sections this module reads itself, for
  # `Setup.SettingsRegistry`: each the list its reader reads, or for a strict
  # section the one its validator refuses an unknown key by. A retired key or
  # table is in it too: this build still reads it, to name it retired.
  @doc "The tables this module reads itself, each with the keys it takes."
  @spec settings_keys() :: %{String.t() => [atom() | String.t()] | :any}
  def settings_keys do
    %{
      "fermix_core" => Keyword.keys(root_fields()),
      Enum.join(@always_on, ".") => :any,
      "fermix_core.agent" => Keyword.keys(agent_fields()),
      "fermix_core.personalization" => Keyword.keys(personalization_fields()),
      "fermix_core.jobs" => Keyword.keys(jobs_fields()) -- [:default_delivery_target],
      "fermix_core.jobs.default_delivery_target" => Keyword.keys(delivery_target_fields()),
      "fermix_core.routing" => Keyword.keys(routing_fields()),
      "fermix_core.memory" => Keyword.keys(memory_fields()),
      "fermix_core.transcription" => @transcription_keys,
      "fermix_core.meetings" => @meetings_keys,
      "fermix_core.tools.web_search" => Keyword.keys(web_search_fields()),
      "fermix_core.tools.tool_search" => Keyword.keys(tool_search_fields()),
      "fermix_core.tools.generate_image" => @generate_image_keys,
      "fermix_core.plugins" => Keyword.keys(plugins_fields()),
      "fermix_core.plugins.*" => :any,
      "fermix_core.oauth" => :any,
      "fermix_core.plugin_secrets" => :any,
      "fermix_channels.telegram" => Keyword.keys(telegram_fields()),
      "fermix_channels.whatsapp" => Keyword.keys(whatsapp_fields()),
      "fermix_channels.discord" => Keyword.keys(discord_fields()),
      "fermix_channels.slack" => Keyword.keys(slack_fields()),
      "fermix_channels.signal" => Keyword.keys(signal_fields()),
      "fermix_channels.acp" => Keyword.keys(acp_fields()),
      "fermix_channels.imessage" => [@imessage_posture | Keyword.keys(imessage_fields())],
      "fermix_channels.mobile" => ["fcm" | @mobile_keys],
      "fermix_channels.mobile.fcm" => :any,
      "fermix_channels.mobile.push" => @mobile_push_keys,
      "fermix_web" => Keyword.keys(web_fields()),
      "mcp" => :any
    }
  end

  @doc """
  The guards on the settings files' values (`Setup.SettingsRegistry`), by
  table, one for each key whose reader refuses any other value and stops the
  boot: the keys a refused value withholds, with the values each key it
  checks accepts. A key withholds itself alone, unless its section's module
  declares its guards beside its validator, as one whose keys are checked
  against each other does (`RealtimeConfig.settings_guards/0`), and as one
  whose default would widen what the section shares, what it runs unasked or
  who receives its data does, naming the switch that turns the section off
  while the value is withheld (`MeetingsConfig.settings_guards/0`).
  Each domain is the list that guard reads, `{:folded, list}` where the guard
  trims and lowercases a value first (blank among them where blank means
  unset), `{:exact, list}` otherwise, and `{:each, domain}` for a list,
  withheld whole when one item is refused. Every chat channel that takes a
  streaming opt-in has the streaming guard; iMessage refuses one kind of it.
  A key with no switch and no state where nothing is chosen says `:refuse`,
  so a value outside it stops the boot by name: a provider's `primary` and
  `auth_mode` (`refusing_guards/0`).

  Not here, each because running without the value is worse than stopping:
  `[fermix_core] secret_store`, since a secret written to a store nobody
  chose is a secret nobody finds (`normalize_secret_store/1`); `[sandbox]
  mode` and an env source's `source` (`SandboxConfig.settings_guards/0`);
  `[fermix_core.engine] role`, since an engine without it runs as the
  primary (`Home.Role`), beside the one that is; `[fermix_core.computer_history]
  summarizer`, in either file, since a home without it summarizes raw
  activity on the default provider, one nobody chose for it; and, for the
  same reason, with no switch to turn off and no state where nothing is
  chosen, `[fermix_core.agent] provider` (turns would go to
  `PrimaryConfig.primary/0`'s default), `[fermix_core.transcription]
  backend` (voice notes to the compiled default backend) and its
  `dictation_backend` (what is dictated to voice notes' backend) and
  `[fermix_core.tools.place_search] backend` (searches to the backend
  `PlaceSearch.Backend.resolve/2` picks for the home).
  """
  @spec settings_guards() :: %{String.t() => [SettingsGeneration.guard()]}
  def settings_guards do
    alone =
      Map.new(settings_values(), fn {table, domains} ->
        {table,
         for({key, domain} <- domains, do: {[to_string(key)], %{to_string(key) => domain}})}
      end)

    [
      refusing_guards(),
      switch_guards(),
      SandboxConfig.settings_guards(),
      HarnessConfig.settings_guards(),
      CuesConfig.settings_guards(),
      MeetingsConfig.settings_guards(),
      RealtimeConfig.settings_guards(),
      PhoneCallsConfig.settings_guards()
    ]
    |> Enum.reduce(alone, &Map.merge(&2, &1, fn _table, a, b -> a ++ b end))
  end

  @doc """
  What an engine that does not know a key must do when a file holds it with
  a value named here (`SettingsGeneration.requirement/0`), by table, `"*"`
  for any name: every write records each such key the file holds beside the
  stamp, and an older engine applies the record (`Setup.SettingsGeneration`,
  "The record"). A key not here runs without, the default; one whose absence
  would widen what its section shares, what it runs unasked or who receives
  its data names its section's switch, and one with neither switch nor a
  state where nothing is chosen refuses.

  A provider table marked primary is the agent provider chosen another way:
  an engine that does not know the provider would send turns to the fallback
  `PrimaryConfig` reads, so it refuses. Only `true`: the wizard writes
  `primary = false` on every other provider (`Wizard.mark_primary_provider/2`).
  """
  @spec settings_requires() :: %{String.t() => %{String.t() => SettingsGeneration.requirement()}}
  def settings_requires do
    %{"fermix_core.providers.*" => %{"primary" => {:refuse, [true]}}}
  end

  # A provider's `primary` and `auth_mode` pick who receives its turns and on
  # which account: a provider table has no switch, and nothing is chosen
  # without them, so a newer value of either stops the boot by name.
  defp refusing_guards do
    for descriptor <- Descriptor.all(),
        domains =
          provider_domains(descriptor, primary: {:exact, @booleans}, auth_mode: auth_modes()),
        domains != %{},
        into: %{},
        do:
          {"fermix_core.providers.#{descriptor.id}",
           for({key, domain} <- domains, do: {[key], %{key => domain}, :refuse})}
  end

  # Meetings' own switch: a newer value of it runs the section off.
  defp switch_guards do
    %{
      "fermix_core.meetings" => [
        {["enabled"], %{"enabled" => boolean_domain()}, %{"enabled" => false}}
      ]
    }
  end

  # The domains of `keys` that `descriptor`'s table holds, by name.
  defp provider_domains(descriptor, keys) do
    for {key, domain} <- keys, key in descriptor.config_keys, into: %{} do
      {Atom.to_string(key), domain}
    end
  end

  defp auth_modes, do: {:exact, Enum.map(@auth_modes, &Atom.to_string/1)}
  defp boolean_domain, do: {:exact, @booleans ++ @boolean_words}

  defp settings_values do
    streaming =
      for {table, keys} <- settings_keys(),
          String.starts_with?(table, "fermix_channels."),
          is_list(keys) and Enum.any?(keys, &(to_string(&1) == "streaming")),
          into: %{},
          do: {table, %{streaming: {:exact, @streaming_values}}}

    streaming
    |> Map.merge(guarded_values(), fn _table, a, b -> Map.merge(a, b) end)
    |> Map.update!("fermix_channels.imessage", fn domains ->
      Map.put(domains, :streaming, {:exact, @streaming_values -- [@imessage_streaming_refused]})
    end)
  end

  defp guarded_values do
    %{
      "fermix_core.tools.generate_image" => %{
        backend: {:folded, image_backend_names() ++ @retired_image_backends}
      },
      "fermix_core.tools.web_search" => %{
        backend: {:exact, Enum.map(@web_search_backends, &Atom.to_string/1)}
      },
      "fermix_core.tools.tool_search" => %{enabled: boolean_domain()},
      "fermix_core.jobs" => %{
        default_delivery_mode: {:exact, @delivery_modes},
        network_readiness_enabled: boolean_domain(),
        confirm_sign_in_jobs: boolean_domain()
      },
      "fermix_core.transcription" => %{speech_language: {:exact, speech_language_codes()}},
      "fermix_core.meetings" => %{announce: boolean_domain(), retain_audio: boolean_domain()},
      "fermix_core.compaction" => %{
        reasoning_effort: {:folded, Enum.map(ReasoningEffort.levels(), &Atom.to_string/1)}
      },
      "fermix_channels.slack" => %{mode: {:exact, @slack_modes}},
      "fermix_channels.mobile" => %{mode: {:exact, @mobile_modes}},
      "fermix_channels.mobile.push" => %{environment: {:exact, @push_environments}},
      "fermix_core.computer_use" => %{
        courtesy: {:exact, Enum.map(ComputerUseConfig.courtesies(), &Atom.to_string/1)}
      },
      "fermix_core.snapshots" => %{
        s3_credentials: {:exact, ["" | SnapshotConfig.s3_credentials()]}
      },
      "fermix_core.computer_history" => %{
        remote_summaries:
          {:each, {:exact, Enum.map(ComputerHistoryConfig.remote_providers(), &Atom.to_string/1)}}
      }
    }
    |> Map.merge(channel_mode_values())
    |> Map.merge(provider_values())
  end

  # The chat channels whose `mode` `normalize_mode/1` reads.
  defp channel_mode_values do
    for channel <- ~w(telegram whatsapp discord signal),
        into: %{},
        do:
          {"fermix_channels.#{channel}",
           %{mode: {:exact, Enum.map(@channel_modes, &Atom.to_string/1)}}}
  end

  # A provider's effort and fast mode, each the list its normalizer reads
  # (`normalize_reasoning_effort/1` takes the retired `minimal` too).
  defp provider_values do
    efforts = Enum.map(ReasoningEffort.levels(), &Atom.to_string/1) ++ [@retired_reasoning_effort]

    for descriptor <- Descriptor.all(),
        domains =
          provider_domains(descriptor,
            reasoning_effort: {:folded, efforts},
            fast: {:exact, @booleans}
          ),
        domains != %{},
        into: %{},
        do: {"fermix_core.providers.#{descriptor.id}", domains}
  end
end
