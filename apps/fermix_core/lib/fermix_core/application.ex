defmodule FermixCore.Application do
  @moduledoc false

  use Application
  require Logger

  alias Burrito.Util, as: BurritoUtil
  alias Burrito.Util.Args, as: BurritoArgs
  alias Fermix.CLI.Daemon
  alias Fermix.CLI.Daemon.Lock
  alias Fermix.CLI.Setup
  alias FermixCore.Agents.AgentSupervisor
  alias FermixCore.Agents.MainAgent
  alias FermixCore.Agents.SkillRegistry
  alias FermixCore.Auth.Store, as: AuthStore
  alias FermixCore.Auth.TokenSupervisor
  alias FermixCore.Boot.PathBaseline
  alias FermixCore.BootProfile
  alias FermixCore.BuildInfo
  alias FermixCore.Capabilities.BuiltinSeeder
  alias FermixCore.Capabilities.MCP.LoginPath, as: McpLoginPath
  alias FermixCore.Capabilities.MCP.RuntimeStatus, as: McpRuntimeStatus
  alias FermixCore.Capabilities.MCP.Supervisor, as: McpSupervisor
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Coding.Executor.Capacity, as: CodingCapacity
  alias FermixCore.CommandHost.Supervisor, as: CommandHostSupervisor
  alias FermixCore.Companion.OriginBackfill
  alias FermixCore.ComputerHistory
  alias FermixCore.ComputerHistory.Supervisor, as: ComputerHistorySupervisor
  alias FermixCore.ComputerUse
  alias FermixCore.ComputerUse.Seat, as: ComputerUseSeat
  alias FermixCore.ComputerUse.Supervisor, as: ComputerUseSupervisor
  alias FermixCore.Cues
  alias FermixCore.Cues.Supervisor, as: CuesSupervisor
  alias FermixCore.EngineStop
  alias FermixCore.Harness.Supervisor, as: HarnessSupervisor
  alias FermixCore.Home.AlwaysOn
  alias FermixCore.Home.Candidate
  alias FermixCore.Home.Epoch
  alias FermixCore.Home.Move
  alias FermixCore.Home.Return
  alias FermixCore.Home.Role
  alias FermixCore.Home.ServerRestart
  alias FermixCore.Home.Snapshot.Scheduler, as: SnapshotScheduler
  alias FermixCore.HostFacts
  alias FermixCore.Jobs.RunnerSupervisor, as: JobRunnerSupervisor
  alias FermixCore.Jobs.Scheduler, as: JobScheduler
  alias FermixCore.Log.RedactingFormatter
  alias FermixCore.Management.AlwaysOn, as: ManagementAlwaysOn
  alias FermixCore.Management.Doctor, as: ManagementDoctor
  alias FermixCore.Management.Jobs, as: ManagementJobs
  alias FermixCore.Management.Lifecycle, as: ManagementLifecycle
  alias FermixCore.Management.McpServers.DraftValues, as: McpDraftValues
  alias FermixCore.Management.Plugins.Discovery, as: ManagementPluginDiscovery
  alias FermixCore.Meetings.Supervisor, as: MeetingsSupervisor
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.HistoryWriter
  alias FermixCore.Memory.Repo
  alias FermixCore.Memory.Store
  alias FermixCore.Native.Provider, as: NativeProvider
  alias FermixCore.NativeHost.Supervisor, as: NativeHostSupervisor
  alias FermixCore.Net.Egress
  alias FermixCore.OpenLoops.CheckInSupervisor, as: OpenLoopsCheckInSupervisor
  alias FermixCore.OpenLoops.Config, as: OpenLoopsConfig
  alias FermixCore.OpenLoops.Scheduler, as: OpenLoopsScheduler
  alias FermixCore.PhoneCalls.Call, as: PhoneCallWorker
  alias FermixCore.PhoneCalls.CallTransport, as: PhoneCallTransport
  alias FermixCore.PhoneCalls.Delegate, as: PhoneCallDelegate
  alias FermixCore.PhoneCalls.OpenAILive, as: PhoneCallOpenAILive
  alias FermixCore.PhoneCalls.OpenAILive.Sideband, as: PhoneCallSideband
  alias FermixCore.PhoneCalls.Supervisor, as: PhoneCallsSupervisor
  alias FermixCore.Plugins.CapabilitySeeder, as: PluginCapabilitySeeder
  alias FermixCore.Plugins.Dist.Installer, as: PluginInstaller
  alias FermixCore.Plugins.Dist.Reinstall, as: PluginReinstall
  alias FermixCore.Prompt.BootstrapRename
  alias FermixCore.Prompt.IdentityName
  alias FermixCore.Prompt.TemplateReconciler
  alias FermixCore.Realtime.Config, as: RealtimeConfig
  alias FermixCore.Realtime.Supervisor, as: RealtimeSupervisor
  alias FermixCore.Realtime.XAIRealtimeClient
  alias FermixCore.Sandbox.CommandCapabilities
  alias FermixCore.Sandbox.DecisionTelemetry
  alias FermixCore.Setup.BootReport
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.EngineOwner
  alias FermixCore.Setup.HomeSeeder
  alias FermixCore.Setup.RestartState
  alias FermixCore.Setup.SecretAclState
  alias FermixCore.Setup.SecretWriteLog
  alias FermixCore.SkillCuration.Config, as: SkillCurationConfig
  alias FermixCore.SkillCuration.Scheduler, as: SkillCurationScheduler
  alias FermixCore.Temporal.DeliverySupervisor, as: TemporalDeliverySupervisor
  alias FermixCore.Temporal.Scheduler, as: TemporalScheduler
  alias FermixCore.Timeouts
  alias FermixCore.Tools.WebFetch.EvalFixture
  alias FermixCore.Trace

  # Compile-time env: the boot-time computer-use sidecar ensure is a network
  # side effect, so it is gated OUT of `:test` here (never in `mix test`).
  @compiled_env Mix.env()

  # The engine's own source checkout, which a development build runs from, and
  # the eval harness's simulated phone helper in it (`phone_call_transport_opts/2`).
  @source_checkout Path.expand("../../../..", __DIR__)
  @sip_simulator Path.join(["benchmark", "bin", "fermix-sip-sim"])

  # What `start/2` hands `prep_stop/1` and `stop/1`: the home's lock a daemon
  # boot holds for the life of the application, nil on any other boot.
  @type state :: %{home_lock: Lock.t() | nil}

  @impl true
  def start(_type, _args) do
    profile =
      BootProfile.select(
        BuildInfo.distribution_identity(),
        &BurritoUtil.running_standalone?/0
      )

    :ok = BootProfile.remember(profile)
    start_profile(profile)
  end

  defp start_profile(:app_engine) do
    :ok = BootProfile.prepare(:app_engine, ConfigStore.fermix_home())
    start_tree_naming_retired_settings()
  end

  defp start_profile(:standalone_cli), do: cli_dispatch(:standalone_cli, BurritoArgs.argv())

  # The packaged Linux CLI (M38 §4.4.7). The baseline `PATH` is applied before
  # every verb, not only the daemon ones: a packaged `fermix` is invoked by the
  # desktop client and by systemd as often as from a shell, and both hand it an
  # environment that resolves neither the bundled `cosign` nor a vendor CLI in
  # `~/.local/bin`. It appends only, so an operator's own `PATH` is never shadowed.
  defp start_profile(:linux_package_cli) do
    _added = PathBaseline.ensure!()
    cli_dispatch(:linux_package_cli, BurritoArgs.argv())
  end

  # Dev (mix test, mix fermix.dev, iex -S mix phx.server) or an ordinary
  # plain release. `mix fermix.dev` sets the existing gates before starting
  # the application; only the immutable app-engine profile opens all daemon
  # surfaces here without going through the CLI.
  defp start_profile(:source), do: start_tree_naming_retired_settings()

  # An app engine and a source boot pass no `Fermix.CLI.main/1`, which names
  # them for every process of a packaged binary, so their process says here,
  # once, into the log file its tree attached, the retired settings the boot
  # read in `config/runtime.exs` dropped from its files
  # (`ConfigStore.say_retired_settings/0`). That read keeps them and does not
  # say them: its only handler is the kernel's on stdout, which the app's
  # launch agent sends nowhere. Saying them reads no file.
  defp start_tree_naming_retired_settings do
    with {:ok, pid, state} <- start_supervision_tree() do
      :ok = ConfigStore.say_retired_settings()
      {:ok, pid, state}
    end
  end

  # `run`: enable the endpoint server now (before OTP proceeds to start
  # fermix_web), build the supervision tree, then spawn `Fermix.CLI.Run`
  # for log + block. The BEAM stays alive because all sibling apps are
  # `:permanent` — we do not call `System.halt`.
  defp cli_dispatch(profile, ["run" | _] = argv), do: run_daemon(profile, argv)

  # `service run` is the systemd vendor unit's launch entry point (M38 §4.2),
  # and it is the daemon run under another name: the binding that names this
  # service's home is resolved in `config/runtime.exs`, before any configuration
  # is read, so by the time dispatch happens there is nothing left to decide.
  defp cli_dispatch(profile, ["service", "run" | rest]), do: run_daemon(profile, ["run" | rest])

  # `setup`: the service-first web path avoids the local tree and starts
  # the real daemon instead. Terminal setup still builds the tree needed
  # for `SetupSeeder`, then halts before sibling OTP apps start.
  defp cli_dispatch(_profile, ["setup" | _] = argv) do
    if Setup.supervision_required?(tl(argv)) do
      {:ok, _pid, _state} = start_supervision_tree()
    end

    System.halt(run_verb(argv))
  end

  defp cli_dispatch(_profile, ["memory" | _] = argv) do
    {:ok, _pid, _state} = start_supervision_tree()
    System.halt(run_verb(argv))
  end

  # version / help / start / stop / pair / devices / unknown — no local tree.
  # Mobile management is deliberately daemon-only: the daemon owns the one
  # pairing window, device store, and live socket registry. Starting a second
  # tree here would create a competing listener and a split persistence path.
  # Halt before any sibling app starts so there is no file logger, no
  # `Memory.Repo`, no token manager, and no port bind.
  defp cli_dispatch(_profile, argv) do
    System.halt(run_verb(argv))
  end

  defp run_daemon(profile, argv) do
    :ok = BootProfile.prepare(profile, ConfigStore.fermix_home())

    with {:ok, pid, state} <- start_supervision_tree() do
      spawn(fn -> run_cli(argv) end)
      {:ok, pid, state}
    end
  end

  # The home's lock first (`start_holding_home_lock/3`): a daemon boot holds it
  # before it reads or writes anything else in the home and before any child
  # starts, beside the socket its daemon listens on.
  defp start_supervision_tree,
    do: start_holding_home_lock(daemon_boot?(), Daemon.default_socket_path(), &start_tree/0)

  # Starts the engine with `start` under the home's lock.
  # One engine serves a home at a time, and the proof is the lock beside its
  # control socket (`Fermix.CLI.Daemon.Lock`): a daemon boot (`daemon?`) takes
  # it beside `socket_path`, making only the lock's directory and file, before
  # `start` runs, and so before anything in it reads or writes the home or
  # claims it. A lock another holds answers `{:another_daemon_running,
  # socket_path}` and starts nothing; any other failure to take it is returned
  # as it is. The lock is held in the returned state until `stop/1`, and let go
  # of when `start` fails or raises. Any other boot (`mix test`, `fermix
  # memory`, a supervised `fermix setup`) takes no lock, as before. Public
  # (@doc false) so tests pin the order without booting a second tree.
  @doc false
  @spec start_holding_home_lock(boolean(), Path.t(), (-> {:ok, pid()} | {:error, term()})) ::
          {:ok, pid(), state()} | {:error, term()}
  def start_holding_home_lock(daemon?, socket_path, start)
      when is_boolean(daemon?) and is_binary(socket_path) and socket_path != "" and
             is_function(start, 0) do
    case take_home_lock(daemon?, socket_path) do
      {:ok, lock} -> start_holding(lock, start)
      {:error, reason} -> {:error, reason}
    end
  end

  defp take_home_lock(false, _socket_path), do: {:ok, nil}

  defp take_home_lock(true, socket_path) do
    dir = Path.dirname(socket_path)

    case File.mkdir_p(dir) do
      :ok -> acquire_home_lock(socket_path)
      {:error, reason} -> {:error, {:lock_dir_failed, dir, reason}}
    end
  end

  defp acquire_home_lock(socket_path) do
    case Lock.acquire(socket_path) do
      {:ok, lock} -> {:ok, lock}
      {:error, :held} -> {:error, {:another_daemon_running, socket_path}}
      {:error, failure} -> {:error, failure}
    end
  end

  # A start that raises lets go of the lock before the raise goes on, so the
  # boot fails as it would have and leaves no lock held.
  defp start_holding(lock, start) do
    case start.() do
      {:ok, pid} ->
        {:ok, pid, %{home_lock: lock}}

      {:error, reason} ->
        :ok = release_home_lock(lock)
        {:error, reason}
    end
  catch
    kind, reason ->
      stacktrace = __STACKTRACE__
      :ok = release_home_lock(lock)
      :erlang.raise(kind, reason, stacktrace)
  end

  defp release_home_lock(nil), do: :ok

  defp release_home_lock(lock) do
    case Lock.release(lock) do
      :ok -> :ok
      {:error, failed} -> Logger.error("Daemon lock not released: #{inspect(failed)}")
    end
  end

  defp start_tree do
    # First after the home's lock, before anything writes to the home or opens
    # `memory.db`: a home that moved refuses to open as the primary here, by
    # name, and the boot fails (M75 step 1). Every later child list is filtered
    # by this role.
    :ok =
      Role.remember!(ConfigStore.fermix_home(), Application.get_env(:fermix_core, :engine, []))

    :ok = CodingCapacity.remember()
    :ok = HostFacts.remember()
    remember_launch_cwd()
    :ok = prepare_home(ConfigStore.fermix_home(), Role.current())
    setup_file_logger()
    redact_default_logger()
    Trace.TelemetryHandler.attach()
    DecisionTelemetry.attach()
    maybe_ensure_sidecar(Role.current())

    opts = [strategy: :rest_for_one, name: FermixCore.Supervisor]

    Supervisor.start_link(
      supervision_children(Egress.activate(), Role.current(), daemon_boot?()),
      opts
    )
  end

  # The call in progress and the coding turns are ended by the FIRST
  # application an orderly stop of the engine stops, while every tree still
  # runs (`EngineStop`; M94 §04, §09): the web application, else the channels
  # application, else this one, whose turn it is when the core alone runs. The
  # subtrees' own shutdown would run later, with their workers killed by their
  # supervisor first, and also whenever a crash of an earlier sibling restarts
  # them under `:rest_for_one`, when the Repo may be the thing that crashed. A
  # crash or a kill of the engine runs nothing here: boot reconciliation
  # settles it, as before.
  @impl true
  def prep_stop(state) do
    :ok = EngineStop.prepare()
    state
  end

  # Once the tree is down, the home's lock a daemon boot took before it
  # started (`start_holding_home_lock/3`) is let go of: from here a client
  # reads the home as stopped. A failed release is logged; the operating
  # system lets go of it when the engine's OS process ends either way.
  @impl true
  @spec stop(state()) :: :ok
  def stop(%{home_lock: lock}), do: release_home_lock(lock)

  # What a boot writes into its home before any child starts, and in a daemon
  # boot only once it holds the home's lock (`start_holding_home_lock/3`), so a
  # second daemon on a home whose engine runs writes none of it. A candidate
  # (M75 §2) writes nothing there: its home is where a move will rename a
  # restored one into place, so it gets no workspace, no epoch, no prompt
  # files and no token-file check. A primary first finishes a candidate's
  # activation that a crash cut short after the restored settings were in place
  # (`Candidate.finish_activation/1`), before anything reads the home, and
  # records that this computer took Fermix back when a move back made it the
  # primary again (`Home.Return.done/2`). Then either role says the ending of
  # a move the engine before this restart left half-said
  # (`Move.finish_at_boot/2`): only the engine that came back publishes `done`
  # or `aborted`.
  defp prepare_home(_root, :candidate), do: :ok

  defp prepare_home(root, role) do
    :ok = finish_activation(root, role)
    :ok = finish_return(root, role)
    :ok = finish_move(root, role)
    :ok = ConfigStore.ensure_workspace()
    :ok = initialise_primary_epoch(root, role)
    :ok = BootstrapRename.run()
    :ok = IdentityName.reconcile()
    AuthStore.validate_permissions!()
  end

  defp finish_activation(_root, :device), do: :ok

  defp finish_activation(root, :primary) do
    case Candidate.finish_activation(root) do
      :ok -> :ok
      {:error, reason} -> raise Candidate.error_sentence(reason)
    end
  end

  # A failure here does not stop the boot, and is not dropped: the boot
  # remembers it, and each `home.status` read tries the write again
  # (`Management.Home`). The log says so now.
  defp finish_return(_root, :device), do: :ok

  defp finish_return(root, :primary) do
    case Return.done(root, DateTime.utc_now()) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "move back: that this computer took Fermix back could not be recorded at boot " <>
            "(#{inspect(reason)}); home.status tries again at each read"
        )

        Return.remember_unrecorded()
    end
  end

  # A failure here does not stop the boot, and is not dropped: the boot
  # records that it left the ending unrecorded, and `home.status` tries the
  # write again at each read and says the ending and why until it is written
  # (`Move.view/3`); an unreadable phase file is named by the move worker
  # (device) or the next `home.move.start` (primary). The log says so now.
  defp finish_move(root, role) do
    case Move.finish_at_boot(root, role) do
      :ok -> :ok
      {:error, reason} -> left_to_status(reason)
    end
  end

  defp left_to_status(reason) do
    Logger.error(
      "move: the ending of a move could not be recorded at boot (#{inspect(reason)}); " <>
        "home.status tries again at each read and says why until it is recorded"
    )

    Move.remember_unrecorded_ending()
  end

  # A primary home carries its epoch from its first boot (M75 D14): 1 when it
  # has none, kept when it has one, refused by name when the file is invalid.
  # It lands here, before the channels application starts the mobile subtree,
  # so the phone identity's own epoch write never races it. A device-role boot
  # mints nothing: its home is a retired copy or was never the primary.
  defp initialise_primary_epoch(_root, :device), do: :ok

  defp initialise_primary_epoch(root, :primary) do
    case Epoch.initialise(root) do
      {:ok, _state, _epoch} -> :ok
      {:error, reason} -> raise Epoch.error_sentence(reason)
    end
  end

  # The children this boot starts, in order, for the engine `role`:
  # `Role.children/2` leaves a device's primary-only ones out. The children
  # after `MainAgent` (`daemon_children/2`) are the engine's own: they settle at
  # their start the rows no worker of their VM holds, tick, claim work or
  # serve, which is right only in the home's one engine, so only a daemon boot
  # (`daemon?`, `daemon_boot?/0`, which holds the home's lock) starts them. Any
  # other boot (`fermix memory`, a supervised `fermix setup`, a source run,
  # `mix test`) ends at `MainAgent`, which a memory review tells that the
  # runtime context changed, whether or not a daemon serves the home beside it
  # (BOOT-1, `tla/specs/engine_boot`). The engine's own work before
  # `MainAgent` is the daemon's alone too: the list hands `daemon?` to each
  # child that has some (the browser bridge's socket, the plugin store's boot
  # sweep, the MCP servers) and starts the reinstall of the plugins a move
  # brought in a daemon boot only (BOOT-2). Public (@doc false) so tests read
  # the real list for a role without booting a second tree.
  @doc false
  @spec supervision_children(Egress.t(), Role.role(), boolean()) :: [Role.child()]
  def supervision_children(%Egress{} = egress, role, daemon?)
      when role in [:primary, :device, :candidate] and is_boolean(daemon?) do
    [every_boot_children(egress, role, daemon?), daemon_children(role, daemon?)]
    |> List.flatten()
    |> Role.children(role)
  end

  # The children every boot starts, through `MainAgent`. The engine's own work
  # among them is the daemon's alone, and the list says so to each child that
  # has some: no child reads what kind of boot this is for itself.
  defp every_boot_children(egress, role, daemon?) do
    [
      # First child (`:rest_for_one`): every process that can run an external
      # command starts after its owner supervisor exists. `:temporary` hosts
      # add no restart intensity to the tree.
      CommandHostSupervisor,
      {Task.Supervisor, name: FermixCore.TaskSupervisor},
      # The conversation store's durable steps, before `Repo` and the store
      # (`Memory.HistoryWriter`): they outlive a crash of either, and of any
      # sibling between them, wait for the Repo to be back, and land.
      HistoryWriter,
      # Which files `home.status` reads cannot be read now, so each is
      # logged once a stretch however often the apps poll; in every role,
      # before anything that answers `home.status`.
      FermixCore.Home.UnreadableFiles,
      # The OAuth loopback listeners open now (M75 D17), before anything
      # that runs a sign-in: a desktop's sign-in is forwarded from it.
      FermixCore.Auth.LoopbackRegistry,
      finch_children(egress),
      {Trace, trace_opts()},
      TokenSupervisor,
      # The browser bridge listens on a socket the browser extension's pump
      # connects to, so it starts in a daemon and nowhere else.
      {FermixCore.Browser.Supervisor, bridge: daemon?},
      CapabilityRegistry,
      BuiltinSeeder,
      {CommandCapabilities, capability_registry: CapabilityRegistry},
      # Makes the plugin store's directories in every boot. Its boot sweep
      # deletes the token files a running daemon's signed-in plugins read, so
      # it sweeps in a daemon and nowhere else.
      {PluginInstaller, sweep: daemon?},
      plugin_reinstall(daemon?),
      {PluginCapabilitySeeder, capability_registry: CapabilityRegistry},
      {SkillRegistry, capability_registry: CapabilityRegistry},
      # Outside the MCP tree on purpose (M27 §7.8): a remote server's subtree
      # is `:temporary`, so a status table living inside it would vanish
      # exactly when it holds the only explanation of why the client is gone.
      McpRuntimeStatus,
      # The login shell's PATH, read the first time an operator stdio server
      # starts, never at boot: most homes have none.
      McpLoginPath,
      # Every configured MCP server runs in the home's one engine, so the
      # supervisor starts them in a daemon and nowhere else. In any other
      # boot it is there and answers, and starts none (`:serve?`).
      {McpSupervisor, capability_registry: CapabilityRegistry, serve?: daemon?},
      # The executor has no dependency on the primary's memory or MainAgent.
      # The candidate's allowlist excludes this child.
      if(daemon?, do: FermixCore.Coding.Executor.Supervisor, else: []),
      Repo,
      # Prompt-template reconciliation (M43 §9.3) runs here and nowhere else:
      # it needs the resource registry, so it cannot join `BootstrapRename` and
      # `IdentityName` above `Repo`, and it must finish before `MainAgent` or
      # the realtime supervisor composes a prompt — one pass, before any turn,
      # so nothing can read a half-migrated set and no cache needs invalidating.
      TemplateReconciler,
      # A home with no config yet is seeded here (owner rule of 2026-09-27):
      # after the registry and the repo the prompt seed needs, before the
      # restart state and the boot report so both read the seeded file as
      # the baseline rather than as a change made behind their backs.
      HomeSeeder,
      conversation_store_child(role),
      Store,
      # Before the boot report and the restart state, because both of those
      # start by reading state a secret write can change, and a write that
      # landed before this process exists is a rotation nothing recorded.
      SecretWriteLog,
      # The record of the last keychain-ACL measurement. Measuring prompts,
      # so only Doctor measures; `setup.state.get` publishes what is recorded
      # here and never shells out.
      SecretAclState,
      BootReport,
      # Beside `BootReport` rather than inside it: the boot report is the boot
      # artifact its name promises, while restart and external-change truth is
      # read live by `/health`, `overview.get` and `setup.state.get`. One read
      # path, no cache plus an invalidation rule.
      RestartState,
      # The daemon's record of which allowed sandbox variables it can read
      # (boot probe, every config apply, every shell command). Before every
      # process that runs shell commands, so readiness has an answer before
      # the first command; after the command host, because a `command`
      # source spawns its helper through it.
      FermixCore.Sandbox.EnvHealth,
      # Access-sensitive calls parked for the owner's confirmation
      # (`Capabilities.AccessGate`). Before every process that dispatches a
      # tool; a restart forgets them, which asks the owner again.
      FermixCore.Capabilities.AccessGate.Pending,
      # The place records a conversation's searches returned, kept for the
      # reply that links them (M72). Before every process that dispatches a
      # tool; a restart forgets them, and a reply then carries its text alone.
      FermixCore.ReplyBlocks,
      # The home's one door to Brave's place search (`PlaceSearch.Brave.Pacer`):
      # its requests one at a time, paced by Brave's rate headers. Before every
      # process that dispatches a tool; it holds only who waits and when the
      # next may send, so a restart forgets that, and it raises on nothing its
      # guarded callers hand it.
      FermixCore.Tools.PlaceSearch.Brave.Pacer,
      AgentSupervisor,
      MainAgent
    ]
  end

  # The conversation store, as this boot runs it, and whether it keeps its
  # history in a database: decided here, once, for the engine's whole life,
  # and the store never asks whether its Repo is running. It has one when
  # memory is on and this role's tree starts the `Repo`: it then hands every
  # durable step to its writer, and is told how long a step waits for a Repo
  # that is not running, since this tree stops every child after a Repo that
  # died before it starts it again (`Timeouts.repo_return/0`). It has none
  # with memory turned off (`config/runtime.exs` reads the setting as the VM
  # starts, and nothing writes it afterwards) or in a tree that starts no
  # Repo (a device's, whose database is its primary's): it then keeps its
  # conversations in memory alone, starts no durable step and says so.
  defp conversation_store_child(role) do
    if FermixCore.Memory.Config.enabled?() and starts_repo?(role) do
      {ConversationStore, durable_repo_wait_ms: Timeouts.repo_return()}
    else
      {ConversationStore, repo: nil}
    end
  end

  # After a move from another system, installs its plugins again for this
  # computer once the installer's boot sweep is done; `:temporary`, so it
  # restarts nothing after it, and it ends at once when nothing waits. It
  # takes the move's record, downloads and writes the record back between
  # tries, which two processes on one home must not do at once: only the
  # home's daemon starts it.
  defp plugin_reinstall(true), do: [PluginReinstall]
  defp plugin_reinstall(false), do: []

  # Whether this role's tree starts the Repo, by the one rule of what each
  # role starts (`Role.children/2`).
  defp starts_repo?(role), do: Role.children([Repo], role) == [Repo]

  # The home's daemon's own children, after `MainAgent`; no other boot starts
  # one of them.
  defp daemon_children(_role, false), do: []

  defp daemon_children(role, true) do
    [
      JobRunnerSupervisor,
      # Meetings tree (M21 C2 §2.9), unconditionally: it holds no OS process
      # and spawns nothing until `Meetings.join/2`, so an always-on tree lets
      # web setup enable meetings without a daemon restart, and lets the boot
      # sweep reconcile rows stranded by an install that has since been
      # turned off. The enable gate lives in `join/2` and the tool seeder.
      MeetingsSupervisor,
      {JobScheduler, jobs_scheduler_opts()},
      # Temporal reminder rail (M30 §6.3): the scheduler starts BEFORE its
      # delivery supervisor, and that order is load-bearing — under
      # `:rest_for_one` a scheduler crash tears down the supervisor and every
      # in-flight worker first, so no delivery worker can outlive the
      # scheduler. That invariant is what replaces lease tokens and fenced
      # settlement. Timers are gated by an init-time flag (the jobs-scheduler
      # precedent), disabled in `config/test.exs`, never by omission.
      {TemporalScheduler, temporal_scheduler_opts()},
      TemporalDeliverySupervisor,
      # Open-loop check-ins (M78 §04 stage 3), the temporal shape: the
      # scheduler starts BEFORE its check-in supervisor, so under
      # `:rest_for_one` a scheduler crash tears down every in-flight check-in
      # (and every later child) before it restarts, and its boot sweep then
      # returns the claims those runs held. Absent unless enabled.
      maybe_open_loops_children(),
      # Coding-harness local rail (design §6.4 / spec §5): one `:rest_for_one`
      # supervisor (Manager → RunSupervisor → DeliveryWorker) so a Manager crash
      # tears down and re-reconciles live runs instead of orphaning them. Always
      # in the daemon's tree so boot reconciliation + the delivery drain run
      # even when the feature is disabled.
      HarnessSupervisor,
      # Phone calls (M94 §04), the harness rail's shape and, like it, always
      # in the tree: cleanup, status, recovery and report delivery stay
      # alive while phone calls are off, and the off switch takes effect
      # with no restart. Admission re-reads readiness on every start, so a
      # home with phone calls off, or durable memory off, dials nothing.
      # Primary-only (`Home.Role`).
      {PhoneCallsSupervisor, phone_calls_opts()},
      maybe_daemon_socket(role),
      maybe_native_host(),
      maybe_realtime_supervisor(),
      maybe_computer_use_supervisor(role),
      maybe_screen_seat(role),
      maybe_computer_history_supervisor(role),
      maybe_skill_curation_scheduler(),
      # Says where a scheduled job's or a cue's message came from on the
      # timeline rows written before `metadata.origin` existed, once most of
      # the tree is up, in short batches the boot never waits for.
      # `:temporary`, so a crash restarts nothing after it.
      OriginBackfill,
      # What the move in hand counted (`Home.MoveProgress`), in memory, for
      # the Always On summary. Late, so a crash restarts only the
      # primary-only children after it, which the device a move runs on
      # never starts, and the model lists, which read nothing there; it
      # raises on nothing its guarded callers hand it. A
      # candidate's tree leaves it out (`Role.children/2` keeps only
      # `candidate_keeps/0`).
      FermixCore.Home.MoveProgress,
      # What the home knows live of its computers (M97 §3.2), primary-only.
      # A crash restarts the snapshot scheduler and the cue tree, which
      # re-read their state; its own is rebuilt as it starts, by asking each
      # open session to say its facts again (`Home.Link`'s
      # `announce_computers/1`), the records holding the last offers meanwhile.
      FermixCore.Computers.Registry,
      # The invocations the server waits on (M97 §6.1), primary-only: a
      # crash loses only its waiters' routing, and they time out.
      FermixCore.Computers.Calls,
      # Primary-only. The local executor remains available without memory.
      FermixCore.Coding.Home.Follow,
      # The trip placer (M89 D13 B), primary-only: places the stops a trip
      # keeps waiting for a place search that could not run, when a Mac
      # that offers places connects (told by the registry above), at
      # Brave's reset and at boot. After the Repo, the pacer, the registry
      # and the calls it reads; each run is a task of its own, and it
      # raises on nothing it is sent, so it restarts nothing after it.
      FermixCore.Trips.Placer,
      # The trips index again at a day's turn (M89 D14), primary-only: within
      # minutes of a local midnight that starts or ends a trip, the index goes
      # again to the devices that pulled it, and once at its boot, so a
      # restart of it never swallows a turn. After the Repo it reads; it
      # serves no call, arms one timer and raises on nothing it is sent, so it
      # restarts nothing after it.
      FermixCore.Trips.DayTurn,
      # The release table an Always On server's update chooses from (M97
      # §3.4), primary-only and fetching only on an Always On server. It
      # never raises on a fetch or a table: each fails into a sentence. An
      # Always On server reads the table its update chooses from; any other
      # engine reads none.
      {FermixCore.Home.ReleaseTable, fetching: always_on_server?()},
      # The primary's snapshots (M75 §8), before the cue tree so a crash of
      # either restarts nothing but the cue tree (a crash of the snapshots
      # also restarts the model lists between them).
      SnapshotScheduler,
      # The vendor-listed providers' own model lists, late and right before
      # the cue tree: a crash of it restarts only the cue tree, which re-reads
      # its rows, and it raises on nothing it is handed or read, each failed
      # read becoming a sentence. After the config it reads its keys from; a
      # device's or a candidate's reads nothing (`Role.admit/1`), and a
      # candidate's tree leaves it out (`Role.children/2` keeps only
      # `candidate_keeps/0`).
      FermixCore.Providers.ListedModels,
      # Cue tree (M60 §5.3) LAST, and that order is load-bearing, as it is
      # for the temporal rail above: under `:rest_for_one` a crash of
      # `JobScheduler` or anything before it restarts the cue subsystem,
      # which re-reads its rows, and a crash inside it restarts nothing
      # outside it. Present only where `Cues.enabled?/0` admits it.
      maybe_cues_supervisor()
    ]
  end

  # Shared outbound HTTP pool for `FermixCore.Net.HttpClient`. Finch's
  # default `conn_max_idle_time` is `:infinity`, so a long-lived daemon
  # reuses keep-alive sockets that cloud LBs silently RST'd while the host
  # slept or sat idle — the next request then fails with a `:closed`
  # transport error before any byte arrives. Capping idle age means
  # checkout discards stale connections and handshakes fresh ones (a few
  # hundred ms of TLS, noise next to an LLM call).
  @http_conn_max_idle_ms 15_000

  # Web-search backend hosts get the same idle-capped pool plus the backends'
  # fail-fast connect budget (they degrade to DuckDuckGo on failure, so a dead
  # provider should fail in seconds, not hang the reply path on a stalled
  # connect). The budget lives here rather than as per-request
  # `connect_options` because Req forbids `:connect_options` with `:finch` —
  # and per-request `connect_options` is exactly what used to fork these
  # backends onto Req-managed dynamic pools with `conn_max_idle_time:
  # :infinity`, reviving the stale-socket `:closed` class this pool exists to
  # kill. Keep in sync with the backends' `@endpoint` hosts.
  @web_search_connect_timeout_ms 3_000
  @web_search_hosts [
    "https://api.exa.ai",
    "https://api.firecrawl.dev",
    "https://api.parallel.ai",
    "https://api.perplexity.ai",
    "https://api.search.brave.com",
    "https://api.tavily.com",
    "https://html.duckduckgo.com"
  ]

  # Public (@doc false) because Finch has no API to read pool config back,
  # so tests pin these literals here — a regression to the :infinity idle
  # default would otherwise be invisible to the suite. Every pool dials IPv6
  # first and falls back to IPv4 (`Egress.prefer_ipv6/1`).
  @doc false
  @spec finch_pools() :: %{(atom() | String.t()) => keyword()}
  def finch_pools do
    Map.merge(
      %{
        :default => [
          conn_max_idle_time: @http_conn_max_idle_ms,
          conn_opts: Egress.prefer_ipv6([])
        ]
      },
      Map.new(@web_search_hosts, &{&1, web_search_pool()})
    )
  end

  defp web_search_pool do
    [
      conn_max_idle_time: @http_conn_max_idle_ms,
      conn_opts: Egress.prefer_ipv6(transport_opts: [timeout: @web_search_connect_timeout_ms])
    ]
  end

  @doc """
  The outbound pools this process runs: the direct one always, and a second one
  for proxied destinations when `[fermix_core.network]` names a proxy. The
  proxied table is the direct table with the proxy added, so both keep the idle
  caps above.
  """
  @spec finch_instances(Egress.t()) :: [keyword()]
  def finch_instances(%Egress{} = egress) do
    direct = [name: Egress.direct_pool(), pools: finch_pools()]

    case Egress.proxied_pools(egress, finch_pools()) do
      nil -> [direct]
      proxied -> [direct, [name: Egress.proxied_pool(), pools: proxied]]
    end
  end

  @doc """
  Starts the outbound pools for a caller that has no supervision tree (a CLI
  verb, a Mix task), through the same constructor the daemon uses, so a probe
  travels the route a turn would. A no-op when the pools are already running.
  """
  @spec ensure_finch_pools() :: :ok
  def ensure_finch_pools do
    if Process.whereis(Egress.direct_pool()) == nil do
      Egress.activate() |> finch_instances() |> Enum.each(&start_finch!/1)
    end

    :ok
  end

  defp start_finch!(instance) do
    {:ok, _pid} = Finch.start_link(instance)
    :ok
  end

  defp finch_children(egress) do
    egress
    |> finch_instances()
    |> Enum.map(&Supervisor.child_spec({Finch, &1}, id: Keyword.fetch!(&1, :name)))
  end

  defp run_cli(argv) do
    Fermix.CLI.main(argv)
  rescue
    error -> unexpected_error(error, __STACKTRACE__)
  end

  defp run_verb(argv) do
    :ok = :logger.add_primary_filter(:closed_pipe, {&closed_pipe_report/2, []})
    run_verb(Process.whereis(:user), fn -> Fermix.CLI.main(argv) end)
  end

  # `:user`'s own error report as a closed pipe ends it: no news to a person who
  # closed it, and it would stand between the lines of their shell.
  defp closed_pipe_report(%{msg: {~c"Writer crashed (~p)", [:epipe]}}, _extra), do: :stop
  defp closed_pipe_report(_event, _extra), do: :ignore

  # 128 + SIGPIPE.
  @closed_pipe_status 141

  # Runs a verb that ends this process, and answers its exit status.
  # `stdout` is `:user`, the process that writes to stdout. It ends when the
  # reader of a pipe goes away (`fermix devices | head -1`), while the
  # application master, the group leader here, lives on and passes each print to
  # it unanswered. So the verb prints to `stdout` itself, where a print fails
  # once it is gone, and then ends quietly with the status a shell gives a
  # program a closed pipe ended. Public (@doc false) so tests pass a stdout.
  @doc false
  @spec run_verb(pid(), (-> non_neg_integer())) :: non_neg_integer()
  def run_verb(stdout, verb) when is_pid(stdout) and is_function(verb, 0) do
    true = Process.group_leader(self(), stdout)
    verb.()
  rescue
    error ->
      if stdout_gone?(error, stdout),
        do: @closed_pipe_status,
        else: unexpected_error(error, __STACKTRACE__)
  end

  defp stdout_gone?(%ErlangError{original: :terminated}, stdout), do: not Process.alive?(stdout)
  defp stdout_gone?(_error, _stdout), do: false

  defp unexpected_error(error, stacktrace) do
    IO.puts(:stderr, "fermix: unexpected error — #{Exception.message(error)}")
    IO.puts(:stderr, Exception.format_stacktrace(stacktrace))
    1
  end

  # The management operations the socket routes to are owned by long-lived
  # processes (one drain lease, retained Doctor sessions, retained jobs), so
  # they start with the socket and never independently of it: a management
  # method whose owner is absent would answer `unavailable` for the life of the
  # daemon. The socket starts late in the tree, but the lock beside it that a
  # client asks does not: a daemon boot took it before the first child started
  # (`start_holding_home_lock/3`), and this list is built only after that.
  defp maybe_daemon_socket(role) do
    if Application.get_env(:fermix_core, :daemon_socket_enabled, false) do
      # The ownership marker is rewritten by the engine that is actually serving
      # this home, which is exactly the set of boots that can claim it: one that
      # holds the home's lock, so a second daemon refused at the lock claims
      # nothing. A source run or a test tree serves no socket and claims nothing.
      :ok = EngineOwner.record()

      [
        {ManagementLifecycle,
         coding_store: if(role != :candidate, do: FermixCore.Harness.MachineStore)},
        ManagementDoctor,
        ManagementJobs,
        # Always On's steps (`home.act`), one at a time per engine, after the
        # job family they start and before the socket and the setup page that
        # ask for them.
        ManagementAlwaysOn,
        # The server's restart a linked computer asks for (`home.restart`,
        # M97 D28c), which waits out work in progress there first.
        ServerRestart,
        # Beside the job family it serves: a workspace discovery is a job, and
        # what it found is republished on the plugin row rather than in the job.
        ManagementPluginDiscovery,
        # The values a pasted MCP server carried, held in memory under their
        # draft_id until an add stores them; a restart forgets every one.
        McpDraftValues,
        Daemon
      ]
    else
      []
    end
  end

  # The Fermix app's native host socket (M76 §4.4): served by a daemon whose
  # provider is the app, the one build an app attaches to for this Mac's own
  # services. Every other build serves nothing an app could attach to.
  defp maybe_native_host do
    if NativeProvider.current() == :mac_app,
      do: [NativeHostSupervisor],
      else: []
  end

  defp maybe_realtime_supervisor do
    if realtime_socket_enabled?() and realtime_ready?() do
      [RealtimeSupervisor]
    else
      []
    end
  end

  # Same gate as tool registration (`ComputerUse.ready?/0`): the session
  # infrastructure boots when computer use is enabled and the sidecar is
  # installed; and on an engine that may drive a computer's screen or have its
  # own driven by its server (M97 §6.4), which spawns no helper until asked.
  # Off (the default) starts nothing — no OS-driver process is ever spawned.
  defp maybe_computer_use_supervisor(role) do
    if ComputerUse.ready?() or computer_screens?(role) do
      [ComputerUseSupervisor]
    else
      []
    end
  end

  defp computer_screens?(role),
    do: ComputerUse.drives_computers?(role: role) or ComputerUse.driven?(role: role)

  # This computer's screen while its server drives it (M97 §6.4,
  # `ComputerUse.Seat`): only on a linked computer with the helper installed.
  defp maybe_screen_seat(role) do
    if ComputerUse.driven?(role: role),
      do: [ComputerUseSeat],
      else: []
  end

  # Computer History (MILESTONE_32 §6.3; M97 §8.1): the inert supervisor of both
  # halves, offered on every home and on a computer only where this system has
  # a recorder. Its own start decides whether anything here uses it (a
  # recorder, or a home where a computer can contribute or that holds notes)
  # and otherwise answers `:ignore`, so a plain Linux install runs none of it
  # and creates no store. Where it runs, Retention must always run so a spool
  # left behind by a disable still drains by the 48h horizon (inv. 16). Its
  # work is tick-gated. Its machine store failing to open never
  # stops it or a child after it: the store stays up saying why and the
  # recorder stays off (`ComputerHistory.Spool`). Public (@doc false) with the
  # platform's fact injectable, so the gating test names the system it means.
  @doc false
  @spec maybe_computer_history_supervisor(Role.role(), boolean()) :: [Role.child()]
  def maybe_computer_history_supervisor(role, recorder? \\ ComputerHistory.recorder?())
      when role in [:primary, :device, :candidate] and is_boolean(recorder?) do
    if role == :primary or recorder? do
      [ComputerHistorySupervisor]
    else
      []
    end
  end

  # Skill-curation clock (MILESTONE_26_SKILL_CURATION §6.1): child-ABSENT when
  # gated out. Two conditions, both required — the config switch and memory
  # persistence (every curation surface lives in memory.db; with memory off
  # the scheduler would only churn run_error every cycle). Public (@doc false)
  # so tests can pin the gating without booting a second app tree.
  @doc false
  @spec maybe_skill_curation_scheduler() :: [Role.child()]
  def maybe_skill_curation_scheduler do
    if SkillCurationConfig.enabled?() and FermixCore.Memory.Config.enabled?() do
      [SkillCurationScheduler]
    else
      []
    end
  end

  # Open loops (MILESTONE_78 §10): child-ABSENT when gated out, the
  # skill-curation precedent. The config switch, on when absent, and memory
  # persistence (every loop lives in memory.db; with memory off the scheduler
  # would only log a failed scan every five seconds). Read once at boot: a
  # switch flipped afterwards takes effect at the next start. Public (@doc
  # false) so tests can pin the gating.
  @doc false
  @spec maybe_open_loops_children() :: [Role.child()]
  def maybe_open_loops_children do
    if OpenLoopsConfig.enabled?() and FermixCore.Memory.Config.enabled?() do
      [{OpenLoopsScheduler, [timer_enabled: true]}, OpenLoopsCheckInSupervisor]
    else
      []
    end
  end

  # Cue subsystem (M60 §5.3, §15): child-ABSENT when gated out, like the
  # skill-curation clock above. `Cues.enabled?/0` holds the
  # `[fermix_core.cues] enabled` switch and memory being on. Public (@doc
  # false) for the gating test.
  @doc false
  @spec maybe_cues_supervisor() :: [Role.child()]
  def maybe_cues_supervisor do
    if Cues.enabled?() do
      [CuesSupervisor]
    else
      []
    end
  end

  # Only in a real daemon boot: if a feature that needs the compux sidecar is
  # enabled but the sidecar for the compiled-in version isn't installed — the
  # state a fermix upgrade that bumped the compux ref lands in — download it now,
  # before the readiness gates (tool registration + supervisor boot) run, so the
  # upgrade transparently keeps those features working. The one binary is shared,
  # so EITHER computer-use or computer-history wanting it triggers the download.
  # Fail-soft and bounded; see `ComputerUse.ensure_sidecar_installed/1`.
  # A candidate installs nothing: it is a fresh host waiting for a move.
  defp maybe_ensure_sidecar(:candidate), do: :ok

  defp maybe_ensure_sidecar(_role) do
    if daemon_boot?() do
      ComputerUse.ensure_sidecar_installed(
        wanted?: ComputerUse.enabled?() or ComputerHistory.operative?()
      )
    else
      :ok
    end
  end

  @doc """
  Whether this boot is the home's daemon's: a real in-process daemon run
  (`fermix run`, the app's engine, `mix fermix.dev`), each of which turns the
  daemon control socket on before any application starts, and never a test
  build, `fermix setup`, `fermix memory` or a source run that turns no socket
  on. Only this boot takes the home's lock (`start_holding_home_lock/3`),
  starts the children after `MainAgent` and does the work before it that is
  the engine's own (`supervision_children/3`), and starts the channels
  application's transports and boot sweeps (`FermixChannels.Application`),
  which asks this same question. `build` is the build's `Mix.env/0`, this
  one's unless a test names another.
  """
  @spec daemon_boot?(atom()) :: boolean()
  def daemon_boot?(build \\ @compiled_env) when is_atom(build) do
    build != :test and
      Application.get_env(:fermix_core, :daemon_socket_enabled, false)
  end

  defp realtime_socket_enabled? do
    Application.get_env(:fermix_core, :realtime_socket_enabled, false)
  end

  defp realtime_ready? do
    config = RealtimeConfig.current()

    config.enabled? and RealtimeConfig.api_key_present?(config)
  end

  # Trace's retention passes (M75 L14) stay dark under `mix test`: Trace starts
  # in every boot, the suite's included; tests start their own Trace with a
  # clock.
  # On an Always On server a trace keeps the bodies of its records about a day
  # (through the previous UTC day; M75 L20), decided once from what this boot
  # recorded.
  defp trace_opts do
    [
      base_dir: trace_dir(),
      timer_enabled: @compiled_env != :test,
      separate_bodies: always_on_server?()
    ]
  end

  defp always_on_server? do
    ConfigStore.fermix_home()
    |> AlwaysOn.facts(Role.recorded(), HostFacts.current())
    |> AlwaysOn.server?()
  end

  defp jobs_scheduler_opts do
    Application.get_env(:fermix_core, :jobs, [])
  end

  # The phone-call subtree's wiring, decided here once (M94 §04): the
  # per-call worker; what every call's worker is handed beside the Manager's
  # own args (the transports' wiring, `phone_call_transport_opts/2`, one
  # keyword each transport takes its own keys from, and the backend a call's
  # turns run on, `config :fermix_core, :phone_calls_delegate` read through
  # `PhoneCalls.Delegate.configured/0`; with none, `Readiness` refuses every
  # call); and the Manager's cleanup for a known session no worker owns, one
  # single-attempt hangup over the same wiring through the transport the
  # row's own profile names, its key resolved when it runs.
  #
  # Only the home's daemon starts the subtree (`daemon_children/2`), so its
  # boot reconciliation, retention prune and delivery ticks run in the home's
  # one engine.
  @doc false
  @spec phone_calls_opts() :: keyword()
  def phone_calls_opts, do: phone_calls_opts(@compiled_env)

  @doc false
  @spec phone_calls_opts(atom()) :: keyword()
  def phone_calls_opts(build) when is_atom(build) do
    transport_opts = phone_call_transport_opts(build)

    delegate =
      case PhoneCallDelegate.configured() do
        {:ok, module} -> module
        {:error, _none} -> nil
      end

    [
      call_module: PhoneCallWorker,
      call_args: %{transport_opts: transport_opts, delegate: delegate},
      hangup: fn row -> PhoneCallTransport.cleanup_hangup(row, transport_opts) end
    ]
  end

  # Where a build's phone calls go, decided here and nowhere else: the
  # vendors' origins in a release; in a development build, the eval runners'
  # simulated endpoints when `FERMIX_EVAL_FIXTURE_ORIGIN` is set and honoured
  # (`Tools.WebFetch.EvalFixture.origin/1`, `opts[:home]` the home whose
  # manifest is read): GPT-Live's, and Grok's as `grok_simulator_wiring/2`
  # wires it; a refusal of every call when it is set and not honoured (never
  # the vendor), the vendors' when it is unset; and in a test build a refusal
  # of every call, so a test that misses a seam cannot reach a vendor through
  # the tree's transport. `opts[:source_checkout]` is the checkout the
  # simulated phone helper is found in, the engine's own by default.
  @doc false
  @spec phone_call_transport_opts(atom(), keyword()) :: keyword()
  def phone_call_transport_opts(build, opts \\ [])

  def phone_call_transport_opts(:test, _opts), do: [refused: :test_build]

  def phone_call_transport_opts(:dev, opts) do
    case EvalFixture.origin(Keyword.take(opts, [:home])) do
      :none ->
        vendor_phone_origins()

      {:ok, "http://" <> authority = origin} ->
        checkout = Keyword.get(opts, :source_checkout, @source_checkout)

        [base_url: origin, ws_base_url: "ws://" <> authority] ++
          grok_simulator_wiring(origin, checkout)

      {:error, refusal} ->
        [refused: {:eval_fixture_origin, refusal}]
    end
  end

  def phone_call_transport_opts(_release, _opts), do: vendor_phone_origins()

  # Grok on the eval fixture: the voice's socket to the fixture's simulated
  # xAI, the phone helper the simulated one in this checkout (never a path the
  # environment or a home's file names), the carrier's address the fixture's,
  # which is the simulated helper's carrier, and no address-discovery server,
  # so neither real address is named. A checkout without the simulated helper
  # refuses every Grok call: never the real helper, never the vendor.
  defp grok_simulator_wiring(origin, checkout) do
    %URI{host: host, port: port, authority: authority} = URI.parse(origin)
    helper = Path.join(checkout, @sip_simulator)

    case runnable(helper) do
      :ok ->
        [
          xai_ws_base_url: "ws://" <> authority,
          sip_helper_path: helper,
          carrier_address: %{host: host, port: port},
          stun_address: nil
        ]

      {:error, reason} ->
        [grok_refused: {:eval_fixture_origin, {:sip_simulator_unusable, helper, reason}}]
    end
  end

  # Whether a file is there that can be run, or why not (`:enoent` when it is
  # not there at all).
  defp runnable(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} when :erlang.band(mode, 0o111) != 0 -> :ok
      {:ok, %File.Stat{type: :regular}} -> {:error, :not_executable}
      {:ok, %File.Stat{type: type}} -> {:error, {:not_a_file, type}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp vendor_phone_origins,
    do: [
      base_url: PhoneCallOpenAILive.api_base_url(),
      ws_base_url: PhoneCallSideband.ws_base_url(),
      xai_ws_base_url: XAIRealtimeClient.ws_base_url()
    ]

  # The temporal scheduler has no operator TOML surface: reminder timing is
  # internal constants (M30 §6.3). The key holds the scheduler's own defaults,
  # which `config/test.exs` turns dark for the schedulers tests start.
  defp temporal_scheduler_opts do
    Application.get_env(:fermix_core, :temporal, [])
  end

  defp setup_file_logger do
    log_config = Application.get_env(:fermix_core, :log, [])

    if Keyword.get(log_config, :enabled, true) do
      log_file = Keyword.get(log_config, :file, default_log_file())
      max_bytes = Keyword.get(log_config, :max_no_bytes, 10_485_760)
      max_files = log_max_no_files()

      File.mkdir_p!(Path.dirname(log_file))

      case :logger.add_handler(:fermix_file, :logger_std_h, %{
             config: %{
               file: String.to_charlist(log_file),
               max_no_bytes: max_bytes,
               max_no_files: max_files
             },
             formatter:
               RedactingFormatter.wrap(
                 {:logger_formatter, %{template: [:time, ~c" ", :level, ~c" ", :msg, ~c"
"]}}
               )
           }) do
        :ok -> :ok
        {:error, {:already_exist, _}} -> :ok
        {:error, reason} -> Logger.warning("Failed to add file logger: #{inspect(reason)}")
      end
    end
  end

  defp redact_default_logger do
    case RedactingFormatter.install(:default) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to install log redaction on default handler: #{inspect(reason)}")
    end
  end

  @doc """
  The directory `FermixCore.Trace` writes its JSONL rows under:
  `[:fermix_core, :trace] :base_dir`, else the workspace's `traces` directory,
  as an absolute path (a relative one, or one under `~`, as written in
  `FERMIX_TRACE_DIR`, is resolved here), which Trace requires.

  Public so the Doctor's provider health check
  (`FermixCore.Setup.ProviderHealth`) reads the rows the Trace child writes:
  one resolver for "where are the traces", not two that can drift.
  """
  @spec trace_dir() :: Path.t()
  def trace_dir do
    :fermix_core
    |> Application.get_env(:trace, [])
    |> Keyword.get_lazy(:base_dir, &default_trace_dir/0)
    |> Path.expand()
  end

  defp default_trace_dir, do: ConfigStore.workspace_paths().traces

  @doc """
  The log file `:logger_std_h` writes when `[:fermix_core, :log] :file` is unset.

  Public so `FermixCore.Management.Logs` reads the same rotated set the handler
  writes — one resolver for "where is the log", not two that can drift.
  """
  @spec default_log_file() :: Path.t()
  def default_log_file, do: Path.join(ConfigStore.workspace_paths().logs, "fermix.log")

  @doc """
  How many rotated archives `:logger_std_h` retains beside the live log file.

  One resolver, for the same reason `default_log_file/0` is one: the handler
  writes the set and `FermixCore.Management.Logs` reads it, and two resolvers
  with different defaults make the reader silently scan fewer files than the
  handler keeps.
  """
  @spec log_max_no_files() :: non_neg_integer()
  def log_max_no_files do
    :fermix_core
    |> Application.get_env(:log, [])
    |> Keyword.get(:max_no_files, 10)
  end

  defp remember_launch_cwd do
    Application.put_env(:fermix_core, :sandbox_launch_cwd, File.cwd!())
  end
end
