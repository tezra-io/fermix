defmodule Fermix.CLI.Doctor.Checks do
  @moduledoc """
  The individual diagnostic checks `fermix doctor` runs.

  Every check returns a `result` map shaped
  `%{name: name, status: :ok | :warn | :fail, detail: string}`. The
  caller (`Fermix.CLI.Doctor`) renders these uniformly. Checks that
  hit the network are gated by the `:full` opt so the default
  invocation stays fast and offline.
  """

  alias Fermix.CLI.AcpCommand
  alias Fermix.CLI.Daemon.Client
  alias Fermix.CLI.Service
  alias Fermix.CLI.Service.Systemd
  alias Fermix.CLI.ServiceCommand
  alias Fermix.CLI.Upgrade.InstallMethod
  alias Fermix.CLI.Upgrade.Manifest
  alias Fermix.CLI.VersionSkew
  alias FermixCore.Accessories.Config, as: AccessoriesConfig
  alias FermixCore.Acp.IdentityStore
  alias FermixCore.Auth.Store, as: AuthStore
  alias FermixCore.Boot.PathBaseline
  alias FermixCore.Browser.ChromeLauncher
  alias FermixCore.BuildInfo
  alias FermixCore.Capabilities.MCP.RuntimeStatus
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.ComputerHistory
  alias FermixCore.ComputerHistory.Config, as: ComputerHistoryConfig
  alias FermixCore.ComputerHistory.Gate, as: ComputerHistoryGate
  alias FermixCore.ComputerUse.Background
  alias FermixCore.Config, as: CoreConfig
  alias FermixCore.Delivery.OwnerInbox
  alias FermixCore.Harness.Artifacts, as: HarnessArtifacts
  alias FermixCore.Harness.Config, as: HarnessConfig
  alias FermixCore.Harness.Identity
  alias FermixCore.Harness.Ledger, as: HarnessLedger
  alias FermixCore.Harness.SignIn, as: HarnessSignIn
  alias FermixCore.Harness.Vendors, as: HarnessVendors
  alias FermixCore.Home.DesktopLink
  alias FermixCore.Home.Epoch
  alias FermixCore.Home.Role
  alias FermixCore.Home.ServerPrimary
  alias FermixCore.IMessage
  alias FermixCore.IMessage.Control, as: IMessageControl
  alias FermixCore.IMessage.HelperInstaller, as: IMessageHelper
  alias FermixCore.Meetings.Config, as: MeetingsConfig
  alias FermixCore.Memory.Config, as: MemoryConfig
  alias FermixCore.Net.Egress
  alias FermixCore.Nostr.Key, as: NostrKey
  alias FermixCore.Plugins.Config, as: PluginConfig
  alias FermixCore.Plugins.Dist.McpSource
  alias FermixCore.Plugins.Registry, as: PluginRegistry
  alias FermixCore.Plugins.Status, as: PluginStatus
  alias FermixCore.Prompt.TemplateReconciler
  alias FermixCore.Providers.Descriptor, as: ProviderDescriptor
  alias FermixCore.Providers.ListedModels
  alias FermixCore.Providers.ModelCatalog
  alias FermixCore.Providers.RoutingOverrides
  alias FermixCore.Providers.Selection
  alias FermixCore.Realtime.Config, as: RealtimeConfig
  alias FermixCore.Sandbox.Config, as: SandboxConfig
  alias FermixCore.Sandbox.Landlock
  alias FermixCore.Sandbox.Mode, as: SandboxMode
  alias FermixCore.Setup.Coexistence
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.Doctor, as: ProviderProbe
  alias FermixCore.Setup.ProviderHealth
  alias FermixCore.Setup.RestartState
  alias FermixCore.Setup.SecretMigration
  alias FermixCore.Setup.SecretPaths
  alias FermixCore.Setup.SecretStore
  alias FermixCore.Setup.SecretWriter
  alias FermixCore.SkillCuration.Config, as: SkillCurationConfig
  alias FermixCore.SkillCuration.Delivery, as: SkillCurationDelivery

  @type status :: :ok | :warn | :fail | :not_applicable
  @type result :: %{name: String.t(), status: status(), detail: String.t()}

  # One row name for every branch of the bootstrap-template verdict.
  @drift_row "bootstrap templates"

  @sandbox_trace_days 7
  @sandbox_trace_limit 20
  @mobile_health_candidate_limit 8
  @mobile_health_timeout_ms 750

  # What the device role does instead of the surfaces it never starts.
  @device_mobile "this engine runs in the device role, which starts no phone channel: " <>
                   "phones reach the primary"
  @device_acp "this engine runs in the device role, which starts no ACP listener"

  # {vendor, run-tool name} pairs — the boot-registry vs current-PATH mismatch
  # (§7.3) compares each run tool's registration against its vendor's detection.
  @harness_run_tools [{"codex", "codex_run"}, {"claude", "claude_code_run"}]
  @bytes_per_gb 1_073_741_824

  @doc """
  Readiness as the engine judges it for the role this home is configured
  for (`Home.Role.configured/1`): doctor runs with no engine tree, so on a
  computer that joined a home it judges only what a device needs, as that
  computer's own `setup.state` does (M97 F8). A home whose role cannot be
  read fails the row with why. `:home` is the tests' seam.
  """
  @spec readiness(keyword()) :: result()
  def readiness(opts \\ []) when is_list(opts) do
    home = Keyword.get_lazy(opts, :home, &ConfigStore.fermix_home/0)

    case Role.configured(home) do
      {:ok, %{role: role}} -> readiness_row(FermixCore.Readiness.report(role: role))
      {:error, reason} -> fail("readiness", Role.error_sentence(reason))
    end
  end

  defp readiness_row(report) do
    gating = FermixCore.Readiness.gating_failures(report.failures)
    advisory = report.failures -- gating

    # Keyed on the two failure sets rather than on `status`, which is derived
    # from the gating set and would say nothing about the advisory one. There is
    # deliberately no `:degraded` clause: `status_for/1` cannot return it, and a
    # clause the compiler proves dead is a branch nothing can reach.
    case {gating, advisory} do
      {[], []} -> ok("readiness", "all configured integrations are present")
      {[], [_ | _]} -> warn("readiness", readiness_summary(advisory))
      {[_ | _], _advisory} -> fail("readiness", readiness_summary(report.failures))
    end
  end

  # Names the components rather than discarding them: an app that renders
  # Attention rows for exactly these failures must not also render a Doctor row
  # calling them absent.
  defp readiness_summary(failures) do
    Enum.map_join(failures, "; ", fn failure -> "#{failure.component}: #{failure.action}" end)
  end

  @doc """
  Whether settings were changed since the daemon started.

  A pending restart warns rather than passes, and names *which* sections are
  waiting: the saved settings are not the running ones until the restart
  happens, and the row is what carries the restart remediation to the operator.
  """
  @spec restart_pending() :: result()
  def restart_pending do
    case RestartState.restart() do
      %{required: false} ->
        ok("restart_pending", "no restart is needed")

      %{reasons: reasons} ->
        warn("restart_pending", "restart to apply: #{Enum.map_join(reasons, ", ", & &1.section)}")
    end
  end

  @doc """
  Whether the settings file changed outside this daemon, or cannot be read.

  Three states and three answers, because the remedies differ: a changed file is
  read again, an unreadable one is repaired, and a clear one needs nothing. They
  are deliberately not folded into one warning.
  """
  @spec external_config_change() :: result()
  def external_config_change do
    case RestartState.config_state() do
      :clear ->
        ok("external_config_change", "the settings file matches what Fermix last wrote")

      {:external_change, sections} ->
        warn(
          "external_config_change",
          "changed outside Fermix: #{Enum.join(sections, ", ")}. Reload settings from disk."
        )

      {:config_unreadable, sentence} ->
        fail("external_config_change", sentence)
    end
  end

  @doc "Whether a launchd unit this engine does not own is installed."
  @spec legacy_service_unit() :: result()
  def legacy_service_unit do
    case Coexistence.legacy_service_unit() do
      %{present: false} ->
        ok("legacy_service_unit", "no other Fermix service is installed")

      %{scope: scope, path: path} ->
        warn(
          "legacy_service_unit",
          "another Fermix service is installed at #{scope} scope: #{path}"
        )
    end
  end

  @doc "Whether any stored key cannot be read without a keychain prompt."
  @spec secret_acl_restricted() :: result()
  def secret_acl_restricted do
    case Coexistence.secret_acl_restricted() do
      %{present: false} ->
        ok("secret_acl_restricted", "every stored key is readable")

      %{keys: keys} ->
        warn("secret_acl_restricted", "stored keys need re-saving: #{Enum.join(keys, ", ")}")
    end
  end

  @doc """
  Whether the process PATH carries the baseline directories.

  Names which world produced the PATH it prints, so a reader is never silently
  comparing a daemon's environment with a shell's.
  """
  @spec engine_path_baseline() :: result()
  def engine_path_baseline do
    case PathBaseline.missing_dirs() do
      [] ->
        ok("engine_path_baseline", "PATH carries every baseline directory")

      missing ->
        warn("engine_path_baseline", "PATH is missing: #{Enum.join(missing, ", ")}")
    end
  end

  @spec workspace_layout() :: result()
  def workspace_layout do
    fermix_home = ConfigStore.fermix_home()
    paths = ConfigStore.workspace_paths()

    missing =
      [fermix_home | Map.values(paths)]
      |> Enum.reject(&File.exists?/1)

    case missing do
      [] -> ok("workspace", "FERMIX_HOME at #{fermix_home}")
      _ -> warn("workspace", "missing dirs: #{Enum.join(missing, ", ")}")
    end
  end

  # Management v1 `hello` is the liveness answer: it carries the daemon's
  # immutable identity and proves the protocol negotiated, which the retired
  # unversioned `status` method could not.
  #
  # Whether that daemon is running the INSTALLED engine is a different question
  # with a different remedy, and M38 §11.3 gives it its own row. This one
  # answers "is something answering", so the two never disagree and an operator
  # reads one sentence per fact.
  @spec daemon_socket(keyword()) :: result()
  def daemon_socket(opts \\ []) do
    client = Keyword.get(opts, :client, fn -> Client.request_v1("hello") end)

    case client.() do
      {:ok, %{"engine" => %{"product_version" => version}}} ->
        ok("daemon socket", "running, version #{version}")

      {:ok, other} ->
        warn("daemon socket", "unexpected reply: #{inspect(other)}")

      {:error, :not_running} ->
        warn("daemon socket", "not running (start with `fermix start`)")

      {:error, reason} ->
        fail("daemon socket", Client.describe_error(reason))
    end
  end

  @doc """
  Who owns the `fermix` binary on this host (M38 §9.3, §11.3).

  The row reads `Upgrade.InstallMethod` rather than growing its own detectors,
  which is what keeps one answer to package ownership across `fermix upgrade`,
  this row and the interface. It reports rather than judges: a package-manager
  install is correct and passes, naming the command that updates it, because the
  operator's next question after "who owns this" is always "so how do I update
  it".
  """
  @spec package_origin(keyword()) :: result()
  def package_origin(opts \\ []) when is_list(opts) do
    opts
    |> Keyword.take([:build_info, :cmd, :find_executable, :resolve_self])
    |> then(&InstallMethod.detect(Keyword.get(opts, :binary_path), &1))
    |> package_origin_result()
  end

  defp package_origin_result({:managed, :linux_app, hint}) do
    ok("package origin", "the Fermix app's package owns this binary; update it in #{hint}")
  end

  defp package_origin_result({:managed, name, hint}) do
    ok("package origin", "#{package_owner(name)} owns this binary; update it with #{hint}")
  end

  defp package_origin_result({:unmanaged, path}) do
    ok("package origin", "no package manager owns #{path}; `fermix upgrade` updates it in place")
  end

  defp package_origin_result({:error, :fermix_not_on_path}) do
    warn("package origin", "fermix is not on PATH, so its owner cannot be established")
  end

  defp package_origin_result({:error, reason}) do
    warn("package origin", "could not establish who owns this binary: #{inspect(reason)}")
  end

  # The one identifier this project uses for its own packages is not an
  # operator's word for them, so it is spelled out; every other name is a real
  # command the operator already types.
  defp package_owner(:linux_package), do: "this machine's package manager"
  defp package_owner(name), do: Atom.to_string(name)

  @doc """
  Whether the daemon that is answering is the engine this host has installed
  (M38 §9.2, §11.3).

  A package manager changes files on disk and never restarts the daemon, so an
  upgraded install keeps serving the old engine until it is restarted. The
  verdict is `VersionSkew.compare/2`'s typed one — the same comparison `fermix
  status` and `fermix service status --json` publish — so there is one answer to
  "is this the installed engine" across every surface.

  `unknown` stays a note rather than a warning: an identity Fermix cannot
  establish is not evidence of skew, and warning on it would send an operator to
  restart a daemon that is already current.
  """
  @spec engine_alignment(keyword()) :: result()
  def engine_alignment(opts \\ []) do
    client = Keyword.get(opts, :client, fn -> Client.request_v1("hello") end)
    installed = Keyword.get(opts, :build_info, BuildInfo).public_identity()

    installed
    |> VersionSkew.compare(running_identity(client))
    |> alignment_result(installed)
  end

  defp running_identity(client) do
    case client.() do
      {:ok, %{"engine" => engine}} when is_map(engine) -> engine
      _absent_or_unusable -> nil
    end
  end

  defp alignment_result(:aligned, installed) do
    ok("engine alignment", "the running engine is the installed one (#{version(installed)})")
  end

  defp alignment_result(:not_running, installed) do
    not_applicable(
      "engine alignment",
      "no daemon is answering, so there is nothing to compare against the installed " <>
        "engine (#{version(installed)})"
    )
  end

  defp alignment_result(:pending_restart, installed) do
    warn(
      "engine alignment",
      "the daemon is running an older engine than the installed one " <>
        "(#{version(installed)}). Run `fermix restart` to load the installed engine."
    )
  end

  defp alignment_result(:unknown, _installed) do
    not_applicable(
      "engine alignment",
      "the daemon reported no build id, so whether it is the installed engine cannot " <>
        "be established. It is not read off the product version."
    )
  end

  defp alignment_result(:ownership_conflict, installed) do
    fail(
      "engine alignment",
      "the daemon answering is a different Fermix build than the one installed here " <>
        "(#{version(installed)}), so this install does not own it."
    )
  end

  defp version(installed), do: Map.get(installed, "product_version")

  # Trace export readiness is answered BY THE DAEMON over the control socket —
  # the env switches, loaded exporter, and attached reporter are the daemon's
  # process state, not this CLI's. `:client` is injectable so each state is
  # unit-testable. The check keeps its `opik_readiness` id, which the management
  # doctor catalog publishes; it covers every trace destination.
  @spec opik_readiness(keyword()) :: result()
  def opik_readiness(opts \\ []) do
    client = Keyword.get(opts, :client, &Client.request/1)

    case client.("observability") do
      {:ok, %{"status" => "ok", "observability" => obs}} ->
        render_trace_export(obs)

      {:error, :not_running} ->
        warn("trace export", "daemon not running (start with `fermix start`)")

      {:error, reason} ->
        fail("trace export", inspect(reason))

      {:ok, other} ->
        warn("trace export", "unexpected reply: #{inspect(other)}")
    end
  end

  defp render_trace_export(%{"status" => "disabled"}),
    do:
      ok(
        "trace export",
        "off — set FERMIX_OPIK_ENABLED or FERMIX_ARIZE_PHOENIX_ENABLED in the daemon env to enable"
      )

  defp render_trace_export(%{
         "status" => "enabled_ready",
         "destinations" => [_ | _] = destinations
       }),
       do:
         ok(
           "trace export",
           "on -> " <> Enum.map_join(destinations, "; ", &describe_destination/1)
         )

  defp render_trace_export(%{"status" => "enabled_missing_app"}),
    do:
      fail(
        "trace export",
        "a trace export switch is set but fermix_opik is not loaded — unexpected in a dev/prod build (it is bundled in-umbrella); likely a stripped or non-standard build"
      )

  defp render_trace_export(%{"status" => "enabled_not_attached"}),
    do:
      warn(
        "trace export",
        "a trace export switch is set and the app loaded, but the reporter is not attached — check daemon logs"
      )

  defp render_trace_export(other),
    do: warn("trace export", "unexpected observability report: #{inspect(other)}")

  defp describe_destination(%{"name" => name, "base_url" => base_url, "project" => project}),
    do: "#{name} #{base_url} (project #{project})"

  # Predicates are injectable for the same reason `daemon_socket/1` injects its
  # client: the real ones answer from THIS host, so neither branch below is
  # reachable from a test otherwise.
  # An app-managed engine has no legacy unit by design: the background service
  # is `SMAppService` registration, which lives app-side. Reporting its absence
  # as a warning that names `fermix service install` — a verb this same engine
  # refuses — makes a correct install look broken, and disagrees with
  # `Diagnostics.default_service/0` about the same fact.
  @spec service_unit(keyword()) :: result()
  def service_unit(opts \\ []) when is_list(opts) do
    cond do
      app_engine?(opts) -> app_managed_service_row()
      packaged?(opts) -> packaged_service_unit(opts)
      true -> standalone_service_unit(opts)
    end
  end

  defp standalone_service_unit(opts) do
    installed? = Keyword.get(opts, :installed?, &installed_safe?/1)
    drifted? = Keyword.get(opts, :drifted?, &drifted_safe?/1)

    cond do
      installed?.(:user) -> unit_result(:user, drifted?)
      installed?.(:system) -> unit_result(:system, drifted?)
      true -> warn("service unit", "no unit installed (run `fermix service install`)")
    end
  end

  # A packaged install owns no unit of its own: the distribution package owns
  # `/usr/lib/systemd/user/fermix.service` and this CLI owns the binding. So the
  # question is not "does the unit match what I would write" — nothing here
  # writes one — but "is the package's unit the effective one, and is a home
  # bound to it". A file Fermix did not write is named and left alone (M38
  # §4.5, §11.3); it is never rewritten as drift.
  defp packaged_service_unit(opts) do
    service = Keyword.get(opts, :service, Service)

    case service.status(Keyword.get(opts, :service_opts, [])) do
      {:ok, status} -> packaged_unit_result(status)
      {:error, reason} -> warn("service unit", ServiceCommand.format_reason(reason))
    end
  end

  defp packaged_unit_result(%{"unit" => %{"foreign" => true} = unit}) do
    fail(
      "service unit",
      "a service file Fermix did not write is shadowing the package's unit at " <>
        "#{unit_path(unit)}. Remove or rename it if you want Fermix to manage this service."
    )
  end

  defp packaged_unit_result(%{"unit" => %{"legacy_generated" => true} = unit}) do
    warn(
      "service unit",
      "a unit written by an earlier Fermix is shadowing the package's unit at " <>
        "#{unit_path(unit)}. Run `fermix service install` to adopt this service."
    )
  end

  defp packaged_unit_result(%{"binding" => %{"state" => "invalid", "reason" => reason}}) do
    fail("service unit", "the service binding cannot be read: #{reason}")
  end

  defp packaged_unit_result(%{"binding" => %{"state" => "unbound"}}) do
    warn(
      "service unit",
      "the package's unit is installed but no home is bound to it. " <>
        "Run `fermix service install` to choose one."
    )
  end

  defp packaged_unit_result(%{"unit" => %{"need_daemon_reload" => true}}) do
    warn(
      "service unit",
      "the unit on disk changed since the service manager read it. " <>
        "Run `fermix service install` to reload it."
    )
  end

  defp packaged_unit_result(%{"unit" => %{"vendor" => true}, "binding" => binding}) do
    ok("service unit", "the package's unit is effective, bound to #{binding["home"]}")
  end

  defp packaged_unit_result(%{"unit" => unit}) do
    warn(
      "service unit",
      "the package's unit is not the effective one (#{unit_path(unit)}). " <>
        "Run `fermix service install` to reconcile it."
    )
  end

  defp unit_path(%{"effective_path" => path}) when is_binary(path), do: path
  defp unit_path(_absent), do: "an unreported path"

  defp app_managed_service_row do
    not_applicable(
      "service unit",
      "managed by Fermix.app; the background service is a login item the app registers, " <>
        "not a launchd unit this engine installs"
    )
  end

  # "Installed" was the whole check, so a unit written by an older version read
  # green forever — including one whose daemon PATH predates a fix that only
  # takes effect once the unit is rewritten. Nothing else reports this: `upgrade`
  # never rewrites the unit (and refuses outright on a Homebrew install), and the
  # Homebrew caveats already say to re-run `fermix setup` "if the service unit
  # drifted" — an instruction no surface could answer until now.
  defp unit_result(scope, drifted?) do
    if drifted?.(scope) do
      warn(
        "service unit",
        "#{scope}-scope unit is stale — it no longer matches what this version of fermix " <>
          "writes, so the daemon may be running with outdated settings (e.g. an older PATH, " <>
          "which is how coding-harness CLIs go undetected). Run `fermix setup` to rewrite and " <>
          "reload it."
      )
    else
      ok("service unit", "#{scope}-scope unit installed")
    end
  end

  defp installed_safe?(scope) do
    Service.installed?(scope)
  rescue
    _ -> false
  end

  # Same posture as `installed_safe?/1`, and the direction matters: `drifted?/2`
  # renders a fresh spec to compare against, which raises when the fermix binary
  # cannot be resolved. Unknown reports NOT stale, because a false "stale" would
  # send the operator to rewrite a unit that is fine.
  defp drifted_safe?(scope) do
    Service.drifted?(scope)
  rescue
    _ -> false
  end

  @doc """
  Whether this account's user manager lingers (M38 §4.3, §11.3).

  Without linger a user-scope daemon dies at logout and does not return until
  the next login, which Fermix refuses to ship as a lesser tier — so a disabled
  linger is a failure with the one command that fixes it, and an absent
  `loginctl` is a different outcome with no command at all, because there is
  nothing for the operator to run until the login manager exists.

  The state is read through `Service.Systemd.linger_state/1`, the same inspector
  `fermix service install` and `fermix service status` use, so the row and the
  verbs can never report different linger.
  """
  @spec linger(keyword()) :: result() | nil
  def linger(opts \\ []) when is_list(opts) do
    if linger_applies?(opts), do: linger_result(Systemd.linger_state(opts), opts), else: nil
  end

  # A packaged engine always has a user service to keep alive; a standalone one
  # only when it wrote a user unit. `Service.installed?/1` probes the unit this
  # binary writes, which a packaged install never has.
  defp linger_applies?(opts) do
    linux?(opts) and (packaged?(opts) or installed_safe?(:user))
  end

  defp linger_result({:ok, true}, _opts) do
    ok("linger", "enabled — the daemon survives logout and starts at boot")
  end

  defp linger_result({:ok, false}, opts) do
    fail(
      "linger",
      "disabled — the daemon dies when you log out and does not come back until you " <>
        "log in again. Run `sudo loginctl enable-linger #{account(opts)}`."
    )
  end

  defp linger_result({:error, :loginctl_absent}, _opts) do
    warn(
      "linger",
      "loginctl is not installed, so Fermix cannot tell whether the daemon survives " <>
        "logout. Install systemd's login manager on this host."
    )
  end

  defp linger_result({:error, :no_identity}, _opts) do
    warn(
      "linger",
      "Fermix could not tell which account it is running as, so linger cannot be " <>
        "checked. Run `fermix doctor` from a normal login session."
    )
  end

  defp linger_result({:error, {:linger_unknown, output}}, _opts) do
    warn("linger", "loginctl could not report linger: #{output}")
  end

  defp account(opts) do
    username = Keyword.get(opts, :username, &Identity.username/1)
    username.([]) || "USER"
  end

  @spec recent_log_activity() :: result()
  def recent_log_activity do
    log_path = log_path()

    case File.stat(log_path) do
      {:ok, %File.Stat{mtime: mtime, size: size}} ->
        seconds_ago = age_seconds(mtime)

        cond do
          size == 0 -> warn("log activity", "log file is empty: #{log_path}")
          seconds_ago > 86_400 -> warn("log activity", "no log writes in 24h+ (#{log_path})")
          true -> ok("log activity", "last write #{seconds_ago}s ago at #{log_path}")
        end

      {:error, :enoent} ->
        warn("log activity", "no log file at #{log_path}")

      {:error, reason} ->
        fail("log activity", "stat #{log_path}: #{inspect(reason)}")
    end
  end

  @spec binary_integrity(keyword()) :: result()
  def binary_integrity(opts \\ []) do
    binary_path = Keyword.get(opts, :binary_path) || System.find_executable("fermix")

    cond do
      app_engine?(opts) ->
        not_applicable(
          "binary integrity",
          "managed by Fermix.app; the signed bundle is verified by macOS, not by the release feed"
        )

      is_nil(binary_path) ->
        warn("binary integrity", "fermix not on PATH; skipping")

      not File.exists?(binary_path) ->
        fail("binary integrity", "binary missing at #{binary_path}")

      true ->
        compare_against_manifest(binary_path, opts)
    end
  end

  @spec auth_probe(keyword()) :: result()
  def auth_probe(opts \\ []) do
    case ProviderProbe.probe_active(opts) do
      {:ok, %{provider: provider, model: model, latency_ms: ms}} ->
        ok("auth probe", "#{provider}/#{model} responded in #{ms}ms")

      {:error, {:misconfigured, message}} ->
        warn("auth probe", message)

      {:error, {:auth_scope_mismatch, surface, hint}} ->
        fail("auth probe", "auth rejected by #{surface}: #{hint}")

      # One probe cannot tell a blip from an outage, so a refusal that is not
      # about the credential stays a warning; `provider_health` judges the
      # calls the provider has been answering.
      {:error, {:server_error, status, message}} ->
        warn("auth probe", server_error_detail(status, message))

      {:error, {:network, reason}} ->
        warn("auth probe", "network error: #{inspect(reason)}")
    end
  rescue
    # E.g. hand-edited config with multiple primary providers — report it
    # as a failed check instead of aborting the whole --full run.
    error in ArgumentError -> fail("auth probe", Exception.message(error))
  end

  # The message already names the status when it is the floor ("HTTP 503") or
  # the sentence for an HTML error page, so it is not named twice.
  defp server_error_detail(status, message) do
    label = ProviderDescriptor.fetch!(ProviderProbe.active_provider()).label

    if String.starts_with?(message, "HTTP #{status}"),
      do: "#{label} answered #{message}",
      else: "#{label} answered HTTP #{status}: #{message}"
  end

  @doc """
  Whether the primary provider has been answering, judged from the calls Fermix
  already made (`Setup.ProviderHealth`), so it sends nothing and belongs in the
  local run. `:trace_dir`, `:now` and `:provider` are injectable; they default
  to the directory the Trace child writes, the clock and the primary provider.
  """
  @spec provider_health(keyword()) :: result()
  def provider_health(opts \\ []) when is_list(opts) do
    provider = Keyword.get_lazy(opts, :provider, &ProviderProbe.active_provider/0)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    trace_dir = Keyword.get_lazy(opts, :trace_dir, &FermixCore.Application.trace_dir/0)

    case ProviderHealth.read(trace_dir, provider, now) do
      {:ok, record} ->
        record.rows
        |> ProviderHealth.summarize(provider, now)
        |> provider_health_result(record.undecodable)

      {:error, {path, reason}} ->
        warn("provider health", "could not read #{path}: #{:file.format_error(reason)}")
    end
  rescue
    # The primary provider is unreadable (two marked primary, or an unknown one):
    # the row says so instead of ending the whole run.
    error in ArgumentError -> fail("provider health", Exception.message(error))
  end

  defp provider_health_result({status, detail}, 0),
    do: %{name: "provider health", status: status, detail: detail}

  defp provider_health_result({status, detail}, undecodable) do
    lines = if undecodable == 1, do: "line", else: "lines"

    %{
      name: "provider health",
      status: status,
      detail: "#{detail}; #{undecodable} unreadable #{lines} in the call record skipped"
    }
  end

  # Fallback health (§8): configured non-primary providers are listed as
  # fallback availability, never as primary readiness blockers. Presence
  # only — the live probe stays on the primary.
  @spec fallback_providers() :: result()
  def fallback_providers do
    case Selection.fallback_providers() do
      {:ok, []} ->
        ok("provider fallbacks", "none configured — failover disabled")

      {:ok, fallbacks} ->
        ok("provider fallbacks", "configured: #{Enum.map_join(fallbacks, ", ", &to_string/1)}")

      {:error, reason} ->
        fail("provider fallbacks", "route selection failed: #{inspect(reason)}")
    end
  end

  @spec channel_health(keyword()) :: result()
  def channel_health(opts \\ []) do
    ProviderProbe.probe_channels(opts)
    |> format_channel_health()
  end

  @spec compaction_config() :: result()
  def compaction_config do
    report = ProviderProbe.compaction_report()

    state =
      if report.enabled do
        "enabled"
      else
        "disabled"
      end

    ok(
      "compaction",
      "#{state}, threshold #{format_threshold(report.threshold)}, route #{report.provider}/#{report.model}, " <>
        "context window #{report.context_window}, compact at #{report.compact_at_tokens} tokens; " <>
        "catalog #{length(report.catalog)} model windows"
    )
  rescue
    error in ArgumentError -> fail("compaction", Exception.message(error))
  end

  @doc """
  Bootstrap template drift (M10 P5, M43 §9.3): the operator-visible half of
  `Prompt.TemplateReconciler`. It renders that one classifier rather than
  comparing anything itself, so the row and the boot-time adoption can never
  disagree about what an installed file is.

  Variable-free templates only (fermix/soul/realtime/live); IDENTITY.md embeds
  the agent name, so a render comparison cannot distinguish template drift from
  a rename, and USER/MEMORY are rebuilt from durable memory.
  """
  @spec bootstrap_template_drift(keyword()) :: result()
  def bootstrap_template_drift(opts \\ []) do
    case TemplateReconciler.classify(MemoryConfig.agent_id(opts), opts) do
      {:ok, entries} -> render_template_drift(entries)
      {:error, reason} -> warn(@drift_row, "could not be checked: #{inspect(reason)}")
    end
  catch
    # Doctor must not crash when the memory repo is unavailable in this VM;
    # report the honest skip instead.
    :exit, _reason -> ok(@drift_row, "skipped (memory repo unavailable)")
  end

  defp render_template_drift(entries) do
    pending = drift_files(entries, &(&1.state == :untouched))
    customized = drift_files(entries, &(&1.state == :customized and &1.default_moved?))
    unknown = drift_files(entries, &(&1.state == :unknown))

    cond do
      Enum.all?(entries, &(&1.state == :skipped)) ->
        ok(@drift_row, "skipped (memory repo unavailable)")

      pending != [] or customized != [] ->
        warn(@drift_row, drift_detail(pending, customized))

      unknown != [] ->
        ok(
          @drift_row,
          "no seed record for #{Enum.join(unknown, ", ")} (seeded before revision tracking) — " <>
            "preserved as is and worth a manual review"
        )

      Enum.all?(entries, &(&1.state in [:absent, :empty])) ->
        ok(@drift_row, "no bootstrap files installed yet; setup seeds them")

      true ->
        ok(@drift_row, "match the shipped templates")
    end
  end

  defp drift_files(entries, predicate) do
    entries
    |> Enum.filter(predicate)
    |> Enum.map(&Path.basename(&1.path))
  end

  defp drift_detail(pending, customized) do
    [pending_sentence(pending), customized_sentence(customized)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("; ")
  end

  defp pending_sentence([]), do: nil

  defp pending_sentence(files) do
    "shipped template(s) updated and your file(s) are untouched defaults: " <>
      "#{Enum.join(files, ", ")} — Fermix will adopt them on the next daemon start"
  end

  defp customized_sentence([]), do: nil

  defp customized_sentence(files) do
    "shipped template(s) changed while your file(s) carry local edits: " <>
      "#{Enum.join(files, ", ")} — diff them against the current template" <>
      soul_reset_hint(files)
  end

  defp soul_reset_hint(files) do
    if "SOUL.md" in files do
      ", or run `/soul reset` to take the shipped SOUL.md"
    else
      ""
    end
  end

  @spec web_search(boolean()) :: result()
  def web_search(full? \\ false) do
    [full: full?]
    |> ProviderProbe.web_search_report()
    |> format_web_search()
  end

  defp format_web_search(%{credential_present?: false} = report) do
    warn("web search", "backend #{report.backend} selected but no credential configured")
  end

  defp format_web_search(%{probe_result: :ok, result_count: count} = report) do
    ok("web search", "backend #{report.backend}, live probe ok (#{count} result(s))")
  end

  defp format_web_search(%{probe_result: tag} = report) do
    warn("web search", "backend #{report.backend}, live probe #{tag}")
  end

  defp format_web_search(report) do
    ok("web search", "backend #{report.backend} configured")
  end

  @doc """
  `place_search` readiness (M31 §14.3, M72 §14.1): the backend in force, why it
  is the one (`[fermix_core.tools.place_search] backend`, or this build's
  default: Apple Maps where the build carries its helper, the Fermix Mac app's
  engine, Brave in the Homebrew and Linux builds), and whether it is ready.

  Offline, always — this check reaches no network by any argument. The live
  probe is `place_probe/1`, which `Fermix.CLI.Doctor` calls only from its
  `--full` block. Brave with no key, as the build's default, is a normal
  configuration (the tool is optional and simply hidden), so it reports `:ok`;
  a backend chosen and not ready, or Apple Maps not ready where the build
  defaults to it, warns. `opts` names the build (`host:`) and the helper
  (`apple_maps:`) for a test.
  """
  @spec place_search(keyword()) :: result()
  def place_search(opts \\ []) when is_list(opts) do
    opts
    |> Keyword.take([:host, :apple_maps, :computers_opts])
    |> ProviderProbe.place_search_report()
    |> format_place_search()
  end

  # Readiness is the row's one fact: the tool answers it from the same seam a
  # `place_search` call would, so the row cannot claim a readiness the runtime
  # does not have.
  defp format_place_search(%{backend: :apple_maps, ready: :ok} = report) do
    ok(
      "place search",
      "Apple Maps (#{place_why(report)}), ready with no key; place_search advertised"
    )
  end

  defp format_place_search(%{backend: :apple_maps, ready: {:error, reason}} = report) do
    warn(
      "place search",
      "Apple Maps (#{place_why(report)}) is not ready — place_search hidden: #{reason}"
    )
  end

  defp format_place_search(%{backend: :computer, ready: :ok} = report) do
    ok(
      "place search",
      "Apple Maps on your Mac (#{place_why(report)}), with no key; place_search advertised. " <>
        "While no such Mac is online there is no place search; set " <>
        "[fermix_core.tools.place_search] backend = \"brave\" to search Brave instead."
    )
  end

  defp format_place_search(%{backend: :computer, ready: {:error, reason}} = report) do
    warn(
      "place search",
      "Apple Maps on your Mac (#{place_why(report)}) is not ready — place_search hidden: " <>
        reason
    )
  end

  defp format_place_search(%{backend: :brave, ready: {:error, _reason}} = report) do
    place_brave_missing(report.backend_source, report)
  end

  defp format_place_search(report) do
    ok(
      "place search",
      "Brave (#{place_why(report)}), key present, place_search advertised; web backend " <>
        "#{report.web_backend}. Web and place calls are metered separately."
    )
  end

  defp place_brave_missing(:build_default, report) do
    ok(
      "place search",
      "Brave (#{place_why(report)}): no Brave key — place_search hidden (optional; web " <>
        "backend #{report.web_backend}). Set [fermix_core.tools.web_search] brave_api_key " <>
        "in setup to enable it."
    )
  end

  defp place_brave_missing(:configured, report) do
    warn(
      "place search",
      "Brave (#{place_why(report)}): no Brave key — place_search hidden (web backend " <>
        "#{report.web_backend}). Set [fermix_core.tools.web_search] brave_api_key in setup."
    )
  end

  defp place_why(%{backend_source: :configured}), do: "set in [fermix_core.tools.place_search]"
  defp place_why(%{backend_source: :build_default}), do: "the default in this build"

  defp place_why(%{backend_source: :linked_computer}),
    do: "a linked Mac offers it, and this build carries no Apple Maps helper"

  defp place_why(%{backend_source: :computers_unknown}),
    do: "this home's computers could not be read, so Brave is not assumed"

  @doc """
  One live search on the place backend in force (M31 §14.3), for `--full` only:
  metered on Brave, free on Apple Maps.

  Fixed innocuous query, `count: 1`, result discarded, never anchored to the
  owner's saved location. Auth, rate-limit, schema, and transport failures each
  keep their own name, and a failure never switches backend. `opts` carries the
  `req_options`/`net_resolver` seam for the Brave transport, and `host:` and
  `apple_maps:` for the build and the helper, so tests stub both.
  """
  @spec place_probe(keyword()) :: result()
  def place_probe(opts \\ []) when is_list(opts) do
    opts
    |> Keyword.put(:full, true)
    |> ProviderProbe.place_search_report()
    |> format_place_probe()
  end

  defp format_place_probe(%{probe_result: :ok, result_count: count} = report) do
    ok(
      "place probe",
      "live place probe ok (#{count} result(s), discarded) — #{place_probe_cost(report)}"
    )
  end

  defp format_place_probe(%{probe_error: reason} = report) do
    warn("place probe", "live place probe failed: #{reason} — #{place_probe_cost(report)}")
  end

  defp format_place_probe(%{backend: :brave}) do
    ok("place probe", "skipped — no Brave key configured, so no metered call was made")
  end

  defp format_place_probe(%{backend: :computer}) do
    ok(
      "place probe",
      "skipped — place search runs on your Mac, which a probe never asks"
    )
  end

  defp format_place_probe(_report) do
    ok("place probe", "skipped — Apple Maps is not ready, so no search was made")
  end

  defp place_probe_cost(%{backend: :brave}), do: "this probe is metered"
  defp place_probe_cost(%{backend: :apple_maps}), do: "Apple Maps, not metered"

  @doc """
  Image-generation backend health: which backend is selected and whether its
  credential is present. Offline only — never bills the operator with a live
  image call. Not configuring `generate_image` is normal (optional capability),
  so the absent case is `:ok`, not a warning.
  """
  @spec image_generation() :: result()
  def image_generation do
    ProviderProbe.image_report()
    |> format_image_generation()
  end

  defp format_image_generation(%{status: :unconfigured}) do
    ok("image generation", "not configured (optional)")
  end

  defp format_image_generation(%{status: :error, error: error}) do
    warn("image generation", error)
  end

  defp format_image_generation(%{credential_present?: false} = report) do
    warn("image generation", "backend #{report.backend} selected but no credential configured")
  end

  defp format_image_generation(%{backend: backend}) do
    ok("image generation", "backend #{backend} configured")
  end

  @doc """
  Transcription backend health: which speech-to-text backend is selected and
  whether its credential resolves. Offline only — never transcribes. Voice notes
  are optional, but the default backend is keyed (openai reuses the chat key), so
  a selected-backend-with-no-credential is a warning (the invisible-key-coupling
  the milestone exists to surface), not a hard failure.
  """
  @spec realtime() :: result()
  def realtime do
    config = RealtimeConfig.current()

    if config.enabled? do
      realtime_key_status(config)
    else
      ok("realtime voice", "disabled")
    end
  end

  # Voice uses the voice provider's plain API key, read through the one
  # resolver: OpenAI's engines the `openai` provider key, not the Codex
  # provider, and Grok the `xai` provider key, not a SpaceXAI sign-in. Neither
  # sign-in authorizes a voice call, so an enabled companion with only one fails
  # at call time with no obvious cause. Surface it here.
  defp realtime_key_status(config) do
    case RealtimeConfig.api_key(config) do
      {:ok, _key} ->
        ok(
          "realtime voice",
          "enabled; #{voice_vendor(config.provider)} voice key saved " <>
            "(engine #{config.engine}, model #{config.model}); the network checks test it"
        )

      {:error, {:missing_api_key, provider}} ->
        warn("realtime voice", missing_voice_key(provider))
    end
  end

  defp missing_voice_key("openai") do
    "enabled but no OpenAI API key — the Realtime API needs an OpenAI Platform key (sk-...); " <>
      "a Codex subscription/OAuth login does not authorize it. Set the OpenAI provider key via `fermix setup`."
  end

  # Production voice is set up in the app, so the fix names its pane.
  defp missing_voice_key("xai") do
    "enabled but no SpaceXAI API key; Grok voice needs the SpaceXAI provider's API key, " <>
      "and a SpaceXAI sign-in does not authorize it. Add the key in Voice settings."
  end

  defp voice_vendor("openai"), do: "OpenAI"
  defp voice_vendor("xai"), do: "SpaceXAI"

  @doc """
  Whether the voice provider accepts the voice key, asked of that provider
  (network scope): OpenAI for both OpenAI engines, SpaceXAI for Grok.

  `realtime/0` can only say a key is saved; a wrong or revoked one reads as
  present there and fails only when a call starts. Only a refused key fails: a
  restricted key can be refused the model list and still hold a call, so any
  other refusal warns. Voice off is `nil`, not applicable, and asks nothing.
  """
  @spec realtime_key(keyword()) :: result() | nil
  def realtime_key(opts \\ []) when is_list(opts) do
    config = RealtimeConfig.current()

    if config.enabled? do
      config |> ProviderProbe.probe_voice_key(opts) |> format_realtime_key(config.provider)
    end
  end

  # The refused-key sentence is the one a refused call shows, word for word.
  defp format_realtime_key({:ok, %{latency_ms: ms}}, provider),
    do: ok("realtime voice key", "#{voice_vendor(provider)} accepted the API key (#{ms}ms)")

  defp format_realtime_key({:error, {:refused, _status, "invalid_api_key"}}, "openai"),
    do: fail("realtime voice key", "OpenAI did not accept the API key (invalid_api_key).")

  defp format_realtime_key({:error, {:refused, status, code}}, "openai") do
    warn(
      "realtime voice key",
      "OpenAI refused this check (#{refusal_label(status, code)}); " <>
        "if the key is restricted, make sure it allows Realtime"
    )
  end

  # SpaceXAI refuses a key it does not accept with 400 or 401; a 403 is the key
  # or its team being refused this request, which a call may still pass.
  defp format_realtime_key({:error, {:refused, status, _code}}, "xai") when status in [400, 401],
    do: fail("realtime voice key", "SpaceXAI did not accept the API key (HTTP #{status}).")

  defp format_realtime_key({:error, {:refused, status, code}}, "xai") do
    warn(
      "realtime voice key",
      "SpaceXAI refused this check (#{refusal_label(status, code)}); " <>
        "check the key's permissions and the team's credits in the SpaceXAI console"
    )
  end

  defp format_realtime_key({:error, {:server_error, status}}, provider) do
    vendor = voice_vendor(provider)
    warn("realtime voice key", "#{vendor} answered HTTP #{status}; try again later")
  end

  defp format_realtime_key({:error, {:network, reason}}, provider) do
    vendor = voice_vendor(provider)
    warn("realtime voice key", "could not reach #{vendor}: #{inspect(reason)}")
  end

  defp format_realtime_key({:error, :no_key}, provider) do
    vendor = voice_vendor(provider)
    warn("realtime voice key", "no #{vendor} API key is saved, so a voice call cannot start")
  end

  defp refusal_label(status, nil), do: "HTTP #{status}"
  defp refusal_label(status, code), do: "HTTP #{status}, #{code}"

  @doc """
  The StackChan link (M91): off is a quiet row. On, it needs a local Mac
  primary (another computer watches no USB port, whatever its `config.toml`
  says after a move) and the packaged `fermix_serial` helper, which is found
  and checked executable without starting it or opening any port. A CLI verb
  with no engine of its own judges no role. `opts`: `:enabled?`, `:os_type`,
  `:role` and `:helper_path` replace the reads in a test.
  """
  @spec accessories(keyword()) :: result()
  def accessories(opts \\ []) when is_list(opts) do
    os = Keyword.get_lazy(opts, :os_type, &:os.type/0)
    role = Keyword.get_lazy(opts, :role, &booted_role/0)

    cond do
      not Keyword.get_lazy(opts, :enabled?, &AccessoriesConfig.enabled?/0) ->
        ok("accessories", "StackChan is off")

      os != {:unix, :darwin} or role not in [:primary, nil] ->
        warn(
          "accessories",
          "on in machine.toml, but StackChan works only on a Mac that is its own home; " <>
            "this computer watches no USB port"
        )

      true ->
        serial_helper(
          Keyword.get_lazy(opts, :helper_path, fn ->
            Application.app_dir(:fermix_nif, "priv/fermix_serial")
          end)
        )
    end
  end

  defp booted_role do
    case Role.booted() do
      %{role: role} -> role
      nil -> nil
    end
  end

  defp serial_helper(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, mode: mode}} when Bitwise.band(mode, 0o111) != 0 ->
        ok("accessories", "on; the USB serial helper is in place (#{path})")

      {:ok, _not_executable} ->
        fail(
          "accessories",
          "the USB serial helper at #{path} is not executable; reinstall fermix"
        )

      {:error, _reason} ->
        fail(
          "accessories",
          "the USB serial helper is missing at #{path}; rebuild or reinstall fermix"
        )
    end
  end

  @doc "Reports mobile identity permissions and daemon-owned listener state."
  @spec mobile(keyword()) :: result()
  def mobile(opts \\ []) when is_list(opts) do
    config = Application.get_env(:fermix_channels, :mobile, [])

    if Keyword.get(config, :enabled, false) == true do
      check_mobile_enabled(config, opts)
    else
      ok("mobile companion", "disabled")
    end
  end

  defp check_mobile_enabled(config, opts) do
    mobile_dir = Keyword.get(opts, :mobile_dir, ConfigStore.workspace_paths().mobile)

    case mobile_identity_files(mobile_dir, opts) do
      :ok ->
        mobile_daemon_result(
          config,
          ProviderProbe.mobile_report(Keyword.take(opts, [:client])),
          opts
        )

      :never_paired ->
        ok("mobile companion", "on, no phone paired yet")

      {:error, detail} ->
        fail("mobile companion", detail)
    end
  end

  # Design §0: an enabled install with NO identity at all is the normal dormant
  # state — `fermix pair` is what creates the gateway key and TLS material, and
  # enabling the channel creates none of it. Only a
  # partial, insecure, or unreadable identity is a failure, because those are
  # refused rather than regenerated and the operator has to repair them by hand.
  defp mobile_identity_files(mobile_dir, opts) do
    reports = Enum.map(~w(gateway_key tls.crt tls.key), &mobile_identity_file(mobile_dir, &1))
    missing = for {:missing, name} <- reports, do: name
    insecure = for {:insecure, name, mode} <- reports, do: "#{name}=#{mode}"
    errors = for {:error, name, reason} <- reports, do: "#{name}=#{inspect(reason)}"

    cond do
      length(missing) == length(reports) ->
        with :ok <- mobile_epoch(mobile_dir), do: :never_paired

      missing != [] ->
        {:error,
         "incomplete mobile identity, missing #{Enum.join(missing, ", ")} — Fermix never " <>
           "regenerates identity files; remove the rest and #{pair_again(opts)}"}

      insecure != [] ->
        {:error, "mobile identity files must be 0600: #{Enum.join(insecure, ", ")}"}

      errors != [] ->
        {:error, "could not inspect mobile identity files: #{Enum.join(errors, ", ")}"}

      true ->
        mobile_epoch(mobile_dir)
    end
  end

  # M75 D14: the primary epoch sits beside the identity files in a home's
  # `mobile/`, and `Home.Epoch`, the one owner of its format, reads it from the
  # home. Absent passes: a home before its first primary boot has none, and the
  # daemon writes 1 at start for an identity from before the epoch. Present, it
  # is held to the identity files' rules, keys or no keys, because Fermix
  # refuses an invalid epoch rather than reset it.
  defp mobile_epoch(mobile_dir) do
    case mobile_identity_file(mobile_dir, "primary_epoch") do
      :ok -> mobile_epoch_contents(Path.dirname(mobile_dir))
      {:missing, _name} -> :ok
      {:insecure, name, mode} -> {:error, "mobile identity files must be 0600: #{name}=#{mode}"}
      {:error, name, reason} -> {:error, "could not inspect #{name}: #{inspect(reason)}"}
    end
  end

  defp mobile_epoch_contents(home) do
    case Epoch.read(home) do
      {:ok, _epoch} ->
        :ok

      :absent ->
        :ok

      {:error, reason} ->
        {:error,
         "the mobile primary epoch is invalid (#{inspect(reason)}); Fermix refuses it " <>
           "rather than reset it"}
    end
  end

  # On an app-managed Mac pairing belongs to the app, never the CLI.
  defp pair_again(opts) do
    if app_engine?(opts),
      do: "pair again from the Phone row in Fermix.app's Channels settings",
      else: "run `fermix pair`"
  end

  defp mobile_identity_file(mobile_dir, name) do
    case File.stat(Path.join(mobile_dir, name)) do
      {:ok, %File.Stat{type: :regular, mode: mode}} ->
        permissions = Bitwise.band(mode, 0o777)
        if permissions == 0o600, do: :ok, else: {:insecure, name, octal(permissions)}

      {:ok, _stat} ->
        {:error, name, :not_regular}

      {:error, :enoent} ->
        {:missing, name}

      {:error, reason} ->
        {:error, name, reason}
    end
  end

  defp mobile_daemon_result(_config, %{status: :daemon_not_running}, _opts) do
    warn(
      "mobile companion",
      "identity files 0600; daemon not running (start with `fermix start`)"
    )
  end

  defp mobile_daemon_result(_config, %{status: :error, error: error}, _opts) do
    fail("mobile companion", "identity files 0600; daemon status failed: #{error}")
  end

  # A surface refused this boot or a channel enabled after boot runs no
  # listener, no announcement and no device store, so each probe below would
  # report a symptom of the one cause named here instead.
  defp mobile_daemon_result(
         _config,
         %{status: :reported, report: %{"refused" => true} = report},
         _opts
       ) do
    fail(
      "mobile companion",
      "identity files 0600; mobile surface refused this boot" <>
        refusal_class(report) <> "; see the daemon log"
    )
  end

  # A device-role engine starts no phone channel (`FermixCore.Home.Role`): the
  # phones reach the primary, so a channel it did not start is the role at work.
  defp mobile_daemon_result(_config, %{status: :reported, report: %{"started" => false}}, opts) do
    case opts |> Keyword.get(:client, &Client.request/1) |> engine_role() do
      {:ok, "device"} ->
        ok("mobile companion", "identity files 0600; " <> @device_mobile)

      {:ok, _role} ->
        fail(
          "mobile companion",
          "identity files 0600; mobile channel not started; restart the daemon"
        )

      {:error, detail} ->
        fail(
          "mobile companion",
          "identity files 0600; mobile channel not started, and the engine's role could " <>
            "not be read: #{detail}"
        )
    end
  end

  defp mobile_daemon_result(config, %{status: :reported, report: report}, opts) do
    checks =
      Enum.reject(
        [
          mobile_listener(report, opts),
          mobile_mdns(report, config),
          mobile_tailnet(report),
          mobile_remote(report, opts),
          mobile_apns(report, config),
          mobile_push_relay(report),
          mobile_device_count(report)
        ],
        &is_nil/1
      )

    detail = ["identity files 0600" | Enum.map(checks, &elem(&1, 1))] |> Enum.join("; ")

    cond do
      Enum.any?(checks, &(elem(&1, 0) == :fail)) -> fail("mobile companion", detail)
      Enum.any?(checks, &(elem(&1, 0) == :warn)) -> warn("mobile companion", detail)
      true -> ok("mobile companion", detail)
    end
  end

  defp mobile_listener(
         %{"listener" => %{"status" => "ready", "candidates" => candidates}},
         opts
       )
       when is_list(candidates) do
    probe = Keyword.get(opts, :health_probe, &mobile_health_probe/2)
    timeout_ms = Keyword.get(opts, :health_timeout_ms, @mobile_health_timeout_ms)

    if is_function(probe, 2) and is_integer(timeout_ms) and timeout_ms > 0 do
      mobile_candidate_health(candidates, &probe.(&1, timeout_ms))
    else
      {:fail, "invalid mobile health probe"}
    end
  end

  # A channel that cannot listen on its address stays up and retries on its
  # own, so the reason is the fact to report, and there is nothing to probe.
  defp mobile_listener(
         %{"listener" => %{"status" => "unavailable", "reason" => reason}},
         _opts
       ),
       do: {:fail, "listener unavailable (#{reason}); it keeps retrying"}

  defp mobile_listener(_report, _opts), do: {:fail, "listener down"}

  # The role the running engine booted in, as its health report names it.
  defp engine_role(client) do
    case client.("health") do
      {:ok, %{"status" => "ok", "health" => %{"role" => role}}} when is_binary(role) ->
        {:ok, role}

      {:ok, other} ->
        {:error, "unexpected reply: #{inspect(other)}"}

      {:error, reason} ->
        {:error, Client.describe_error(reason)}
    end
  end

  defp refusal_class(%{"refusal" => class}) when is_binary(class), do: " (#{class})"
  defp refusal_class(_report), do: ""

  defp mobile_candidate_health([], _probe), do: {:fail, "no advertised candidates"}

  defp mobile_candidate_health(candidates, probe) do
    checked = Enum.take(candidates, @mobile_health_candidate_limit)

    case Enum.find_value(checked, &healthy_mobile_candidate(&1, probe)) do
      nil ->
        {:fail, "no advertised candidate passed TLS /healthz (checked #{length(checked)})"}

      candidate ->
        {:ok, "listener reachable at #{candidate} (#{length(candidates)} candidates)"}
    end
  end

  defp healthy_mobile_candidate(candidate, probe) when is_binary(candidate) do
    with {:ok, health_url} <- mobile_health_url(candidate),
         :ok <- probe.(health_url) do
      candidate
    else
      {:error, _reason} -> nil
    end
  end

  defp healthy_mobile_candidate(_candidate, _probe), do: nil

  defp mobile_health_url(candidate) do
    case URI.parse(candidate) do
      %URI{scheme: "wss", host: host} = uri when is_binary(host) and host != "" ->
        {:ok,
         URI.to_string(%{uri | scheme: "https", path: "/healthz", query: nil, fragment: nil})}

      _uri ->
        {:error, :invalid_wss_candidate}
    end
  end

  # /healthz names the protocol version the daemon serves, which this app
  # cannot read from the channels app: any version marks a Fermix listener.
  defp mobile_health_probe(url, timeout_ms) do
    request_opts = [
      retry: false,
      receive_timeout: timeout_ms,
      connect_options: [timeout: timeout_ms, transport_opts: [verify: :verify_none]]
    ]

    request =
      [method: :get, url: url]
      |> Keyword.merge(request_opts)
      |> Req.new()
      |> Egress.attach(:direct)

    case Req.request(request) do
      {:ok, %Req.Response{status: 200, body: %{"fermix" => "mobile", "v" => v}}}
      when is_integer(v) and v > 0 ->
        :ok

      {:ok, %Req.Response{status: status}} ->
        {:error, {:unexpected_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp mobile_mdns(_report, config) when not is_list(config), do: {:fail, "invalid mDNS config"}

  # The engine's own word wins over the file's: an Always On server
  # announces nothing whatever its settings say, and reports it disabled.
  defp mobile_mdns(report, config) do
    cond do
      Keyword.get(config, :advertise_mdns, false) == false -> {:ok, "mDNS disabled"}
      Map.get(report, "mdns") == "advertising" -> {:ok, "mDNS advertising"}
      Map.get(report, "mdns") == "disabled" -> {:ok, "mDNS disabled"}
      true -> {:fail, "mDNS down"}
    end
  end

  defp mobile_tailnet(%{"tailnet" => %{"detected" => true}}), do: {:ok, "tailnet detected"}
  defp mobile_tailnet(_report), do: {:ok, "tailnet not detected (LAN still available)"}

  # Reach from anywhere (M62 §8), as the daemon's rail reports it. A failed
  # rail is a failure in the helper's own words, which the rail has already
  # stripped of control characters.
  defp mobile_remote(%{"remote" => %{"state" => state} = remote}, opts) do
    case state do
      "off" -> {:ok, "reach from anywhere off"}
      "dormant" -> {:ok, "reach from anywhere waits for the first pairing"}
      "starting" -> {:ok, "reach from anywhere starting"}
      "helper_missing" -> mobile_helper_missing(opts)
      "ready" -> mobile_relay(remote)
      "failed" -> {:fail, "reach from anywhere failed: #{remote["failure"]}"}
      other -> {:warn, "reach from anywhere reports a state this CLI does not know: #{other}"}
    end
  end

  defp mobile_remote(_report, _opts),
    do: {:warn, "reach from anywhere not reported: the running daemon predates it"}

  # M62 stage 5: every release tree carries the pinned helper, so a release
  # without one is broken and the line names that install's own way back. A
  # source checkout has none until its owner installs it.
  defp mobile_helper_missing(opts) do
    case helper_way_back(opts) do
      nil ->
        {:warn,
         "reach from anywhere unavailable: this checkout has no fermix-iroh helper; " <>
           "install it with `mix fermix.iroh_helper`, then restart the daemon"}

      way_back ->
        {:fail,
         "reach from anywhere unavailable: this release is missing its fermix-iroh helper; " <>
           way_back}
    end
  end

  defp helper_way_back(opts) do
    cond do
      app_engine?(opts) ->
        "reinstall Fermix.app"

      packaged?(opts) ->
        "reinstall the package with `sudo apt install --reinstall fermix` (Fedora and RHEL: " <>
          "`sudo dnf reinstall fermix`; openSUSE: `sudo zypper install --force fermix`)"

      standalone?(opts) ->
        "reinstall it, with `brew reinstall fermix` for a Homebrew install"

      true ->
        nil
    end
  end

  defp mobile_relay(%{"connected" => true, "relay" => relay}) when is_binary(relay),
    do: {:ok, "reach from anywhere ready via #{URI.parse(relay).host}"}

  defp mobile_relay(%{"relay_error" => error}) when is_binary(error),
    do: {:warn, "reach from anywhere not connected to a relay (#{error})"}

  defp mobile_relay(_remote), do: {:warn, "reach from anywhere not connected to a relay yet"}

  @server_link_ms 15_000

  @doc """
  How this computer reaches its Always On server (M75 step 7), as the
  running engine holds its link (`home_link` on the control socket, which
  asks the server nothing): connected directly, through Fermix's relay, or
  why not in the link's own sentence (a server that no longer knows this
  computer fails). A computer with no desktop link (`device/desktop.json`)
  has no row. `:home` and `:client` (0-arity, the `home_link` request) are
  the tests' seams.
  """
  @spec server_link(keyword()) :: result() | nil
  def server_link(opts \\ []) when is_list(opts) do
    home = Keyword.get_lazy(opts, :home, &ConfigStore.fermix_home/0)

    client =
      Keyword.get(opts, :client, fn -> Client.request("home_link", timeout: @server_link_ms) end)

    if File.regular?(DesktopLink.path(home)), do: server_link_result(client.())
  end

  defp server_link_result({:ok, %{"status" => "ok", "result" => %{"primary" => primary}}}),
    do: link_row(primary)

  defp server_link_result({:ok, %{"status" => "error", "reason" => reason}}),
    do: warn("server link", "not read: the running engine answered #{reason}")

  defp server_link_result({:error, :not_running}),
    do: warn("server link", "not read: the engine is not running (start with `fermix start`)")

  defp server_link_result({:error, reason}),
    do: warn("server link", "not read: #{Client.describe_error(reason)}")

  defp link_row(%{"connected" => true} = primary),
    do: ok("server link", "connected to #{primary["name"]}#{path_words(primary["path"])}")

  defp link_row(%{"status" => "revoked", "sentence" => said}), do: fail("server link", said)
  defp link_row(%{"sentence" => said}), do: warn("server link", said)

  defp link_row(nil),
    do: warn("server link", "not read: the running engine reports no link to a server")

  @doc """
  S3 backups that stopped (ALWAYS_ON_PANE §3.12, D18): a primary that is no
  Always On server's (`Home.ServerPrimary`) keeps none, so one whose
  `[fermix_core.snapshots]` still names a bucket, set by hand in
  `config.toml`, is told so once here rather than left silent. Any other home
  has no row: a server's primary (its S3 status is `home.snapshots.status`'s),
  one naming no bucket, a device or candidate (the primary keeps the
  snapshots), and a home whose role or settings cannot be read (the rows that
  read those say why). `:home`, `:macos?` and `:desktop_rows` are the tests'
  seams.
  """
  @spec s3_backups(keyword()) :: result() | nil
  def s3_backups(opts \\ []) when is_list(opts) do
    home = Keyword.get_lazy(opts, :home, &ConfigStore.fermix_home/0)

    with {:ok, %{role: :primary}} <- Role.configured(home),
         {:ok, section} <- ConfigStore.snapshots_config(home),
         bucket when is_binary(bucket) <- Keyword.get(section, :s3_bucket),
         {:not_server, reason} <-
           ServerPrimary.check(home, Keyword.take(opts, [:macos?, :desktop_rows])) do
      warn(
        "s3 backups",
        "stopped: config.toml names the S3 bucket #{bucket}, but " <>
          ServerPrimary.sentence(reason) <>
          " Remove s3_bucket from [fermix_core.snapshots] to clear this."
      )
    else
      _not_stopped -> nil
    end
  end

  @doc """
  Which model list `provider`'s picker shows (a vendor-listed provider,
  `ModelListing.vendor_listed?/1`), as the running engine's
  `Providers.ListedModels` publishes it: its own list, how many models and when
  it was read, with the sentence of a read that failed since; or the built-in
  list and why (a provider on a sign-in says so). Informational. No row where
  no list process runs (a tree-less CLI), nor for a provider that is not set
  up (`Selection.configured?/1`). `:listed_models` (the process's name) and
  `:configured?` (`Selection.configured?/1`'s shape) are the tests' seams.
  """
  @spec model_list(atom(), keyword()) :: result() | nil
  def model_list(provider, opts \\ []) when is_atom(provider) and is_list(opts) do
    status = ListedModels.status(provider, Keyword.get(opts, :listed_models, ListedModels))
    configured? = Keyword.get(opts, :configured?, &Selection.configured?/1)

    if status != :not_running and configured?.(provider),
      do: model_list_row(ProviderDescriptor.fetch!(provider).label, status)
  end

  defp model_list_row(label, {:built_in, why}),
    do: ok("#{label} models", "the built-in list: #{why}")

  defp model_list_row(label, {:listed, listed}),
    do: ok("#{label} models", listed_words(label, listed))

  defp listed_words(label, %{count: count, read_at: read_at, failure: failure}) do
    read =
      "#{label}'s own list: #{count} #{if count == 1, do: "model", else: "models"}, read " <>
        Calendar.strftime(read_at, "%Y-%m-%d %H:%M UTC")

    if failure, do: read <> "; the last read failed: #{failure}", else: read
  end

  defp path_words("direct"), do: " directly"
  defp path_words("relay"), do: " through Fermix's relay"
  defp path_words(nil), do: ""

  # Push connects lazily and stays up when Apple is unreachable, so credentials
  # that resolve are not yet delivery: the daemon says which it is.
  defp mobile_apns(report, config) do
    push = Keyword.get(config, :push, [])
    apns = Map.get(report, "apns", %{})

    cond do
      Keyword.get(push, :enabled, false) == false -> {:ok, "APNs disabled"}
      apns["credentials"] != "ready" -> {:fail, "APNs credentials missing"}
      apns["delivery"] == "ready" -> {:ok, "APNs ready"}
      apns["delivery"] == "degraded" -> apns_degraded(apns["reason"])
      true -> {:fail, "APNs not delivering: no push dispatcher is running"}
    end
  end

  defp apns_degraded("connecting"), do: {:warn, "APNs connecting to Apple"}

  defp apns_degraded(reason),
    do: {:warn, "APNs degraded (#{reason}); the next push reconnects"}

  # M99 §6: the daemon says when a push to an Android phone could not reach
  # Fermix's push relay after its tries, until a later push is accepted. A
  # relay reached, or not yet tried, adds nothing, so a home with no Android
  # phone reads as before.
  defp mobile_push_relay(%{"push_relay" => "unreachable"}) do
    {:warn,
     "the push service cannot be reached, so an Android phone shows new messages when " <>
       "its app is opened"}
  end

  defp mobile_push_relay(_report), do: nil

  defp mobile_device_count(%{"paired_devices" => count}) when is_integer(count) and count > 0 do
    suffix = if count == 1, do: "device", else: "devices"
    {:ok, "#{count} paired #{suffix}"}
  end

  defp mobile_device_count(%{"paired_devices" => 0}), do: {:warn, "no paired devices"}
  defp mobile_device_count(_report), do: {:fail, "paired-device count unavailable"}

  defp octal(mode), do: mode |> Integer.to_string(8) |> String.pad_leading(4, "0")

  @doc """
  The ACP agent surface (M29 §9 item 5, §17.3): whether it is enabled, where its
  socket is, whether the listener is actually up, and which client identities the
  daemon is holding.

  Liveness is answered BY THE DAEMON over the control socket — `fermix doctor`
  runs in a tree-less VM where `Channels.Acp.Endpoint` never exists, so probing
  locally would report "down" on a perfectly healthy host. The socket path is
  resolved here because it is a pure `FERMIX_HOME` join (`Fermix.CLI.AcpCommand`
  owns it for the bridge verb), and its presence is a local file check.
  `:client` is injectable so each state is unit-testable.

  The identity list is read straight off disk, and **ahead of the `enabled`
  short-circuit**: identities are data, not a live surface. Turning ACP off is
  the most natural "disconnect" gesture an operator will reach for, and if the
  row went dark there, durable client credentials would sit under `FERMIX_HOME`
  with nothing showing them — the one place the consent-by-configuration story
  could leak. Disabling deletes nothing; `fermix acp forget` is the only
  deletion, and the row says so. Only the npub is ever printed.
  """
  @spec acp(keyword()) :: result()
  def acp(opts \\ []) when is_list(opts) do
    with_identities(acp_surface(opts), IdentityStore.list())
  end

  defp acp_surface(opts) do
    if Keyword.get(acp_config(), :enabled, true) == true do
      acp_enabled_result(Keyword.get(opts, :client, &Client.request/1))
    else
      ok("acp surface", "disabled")
    end
  end

  defp acp_config, do: Application.get_env(:fermix_channels, :acp, [])

  # A host that never connected a client reads exactly as it did before this
  # existed: no records, no extra words.
  defp with_identities(result, []), do: result

  defp with_identities(result, records) do
    {stored, failures} = Enum.split_with(records, &match?({:ok, _identity}, &1))

    %{
      result
      | detail: identity_detail(result.detail, stored, failures),
        status: escalate_identity_status(result.status, failures)
    }
  end

  defp identity_detail(detail, stored, failures) do
    [detail, connected_identities(stored), unusable_identities(failures)]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("; ")
  end

  defp connected_identities([]), do: ""

  defp connected_identities(stored) do
    "#{length(stored)} connected (#{Enum.map_join(stored, ", ", &identity_summary/1)}) — " <>
      "disabling ACP deletes nothing, `fermix acp forget <npub>` (or `--all`) is the only deletion"
  end

  defp identity_summary({:ok, identity}) do
    "#{identity.kind} #{identity_npub(identity.id)}, " <>
      "last seen #{DateTime.to_iso8601(identity.last_seen)}"
  end

  # Every listed record is named by a validated public key — the store refuses
  # any other filename before it reaches this row — so the display form always
  # exists, and a missing one is a bug worth crashing on rather than a hex id
  # printed where the npub belongs.
  defp identity_npub(id) do
    {:ok, npub} = NostrKey.npub(id)
    npub
  end

  defp unusable_identities([]), do: ""

  defp unusable_identities(failures) do
    "unusable identity records: " <>
      Enum.map_join(failures, "; ", fn {:error, reason} ->
        AcpCommand.identity_error_message(reason)
      end)
  end

  # A record the daemon cannot read is a credential that will not work, which is
  # the `auth perms` treatment: fail the row and carry the fix line.
  defp escalate_identity_status(status, []), do: status
  defp escalate_identity_status(_status, _failures), do: :fail

  defp acp_enabled_result(client) do
    path = AcpCommand.socket_path()

    case client.("health") do
      # A device-role engine starts no ACP listener (`FermixCore.Home.Role`).
      {:ok, %{"status" => "ok", "health" => %{"role" => "device"}}} ->
        ok("acp surface", @device_acp)

      {:ok, %{"status" => "ok", "health" => health}} ->
        acp_listener_result(acp_channel(health), path)

      {:error, :not_running} ->
        warn("acp surface", "enabled; daemon not running (start with `fermix start`); #{path}")

      {:error, reason} ->
        fail("acp surface", "could not ask the daemon: #{inspect(reason)}")

      {:ok, other} ->
        warn("acp surface", "unexpected reply: #{inspect(other)}")
    end
  end

  defp acp_channel(%{"channels" => channels}) when is_list(channels) do
    Enum.find(channels, &(Map.get(&1, "name") == "acp"))
  end

  defp acp_channel(_health), do: nil

  defp acp_listener_result(%{"process_alive" => true}, path) do
    if File.exists?(path) do
      ok("acp surface", "listening at #{path}")
    else
      warn("acp surface", "listener running but its socket is missing at #{path}")
    end
  end

  defp acp_listener_result(%{"process_alive" => false}, path) do
    fail(
      "acp surface",
      "enabled but its listener is not running — check daemon logs (socket: #{path})"
    )
  end

  defp acp_listener_result(other, _path) do
    warn("acp surface", "unexpected reply: #{inspect(other)}")
  end

  @doc "`opts` reach `Doctor.transcription_report/1`, whose seams stand for the host."
  @spec transcription(keyword()) :: result()
  def transcription(opts \\ []) when is_list(opts) do
    opts
    |> ProviderProbe.transcription_report()
    |> format_transcription()
  end

  defp format_transcription(%{status: :error, error: error}) do
    warn("transcription", error)
  end

  # A machine with no build is missing no half: nothing to install fixes it, so
  # the row carries the refusal sentence alone rather than naming an install.
  defp format_transcription(%{status: :needs_install, missing: :no_release_pinned} = report) do
    warn("transcription", "backend local — #{report.remedy}")
  end

  # The on-device backend fails on installation state, not on a key, so the row
  # names the missing half and carries the installer's own fix sentence — a
  # "set a key" line would send the operator looking for a credential that does
  # not exist.
  defp format_transcription(%{status: :needs_install, missing: missing, remedy: remedy}) do
    warn("transcription", "backend local #{missing_half(missing)} — #{remedy}")
  end

  defp format_transcription(%{credential_present?: false} = report) do
    warn(
      "transcription",
      "backend #{report.backend} not configured — set a key in Transcription setup"
    )
  end

  defp format_transcription(%{backend: backend}) do
    ok("transcription", "backend #{backend} configured")
  end

  defp missing_half(:sidecar_not_installed), do: "needs its sidecar"

  defp missing_half(missing) when missing in [:model_not_installed, :model_pins_missing],
    do: "needs its speech model"

  @doc """
  Meeting-notetaker readiness (M21 Phase 3): which lane can place a bot, and the
  Meet profile's sign-in custody. Offline — it never spawns the sidecar, so the
  row costs nothing on a host that never uses meetings.
  """
  @spec meetings() :: result()
  def meetings do
    ProviderProbe.meetings_report()
    |> format_meetings()
  end

  defp format_meetings(%{status: :disabled}), do: ok("meetings", "disabled")

  # A half-installed Meet lane is a warning even when another lane carries
  # readiness: the sidecar is present, so `sidecar_installed?` reads green, but
  # it cannot launch Chromium and every Meet join is refused. `browser_note` is
  # the only field that says so.
  defp format_meetings(%{status: :enabled, ready?: true, browser_note: note} = report)
       when is_binary(note) do
    warn("meetings", meetings_lanes(report) <> "; " <> note <> "; " <> report.profile_note)
  end

  defp format_meetings(%{status: :enabled, ready?: true} = report) do
    detail =
      [meetings_lanes(report), Map.get(report, :browser_note), report.profile_note]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("; ")

    ok("meetings", detail)
  end

  defp format_meetings(%{status: :enabled, ready?: false, remedy: remedy})
       when is_binary(remedy) do
    warn("meetings", "enabled but no lane is usable — " <> remedy)
  end

  defp meetings_lanes(%{
         browser_installed?: false,
         sidecar_installed?: true,
         rtms_configured?: rtms
       }),
       do: "meet sidecar installed without its browser; " <> rtms_lane(rtms)

  defp meetings_lanes(%{sidecar_installed?: true, rtms_configured?: true}),
    do: "meet sidecar installed; zoom rtms configured"

  defp meetings_lanes(%{sidecar_installed?: true}),
    do: "meet sidecar installed; zoom rtms not configured"

  defp meetings_lanes(%{rtms_configured?: true}),
    do: "zoom rtms configured; meet sidecar not installed"

  defp rtms_lane(true), do: "zoom rtms configured"
  defp rtms_lane(false), do: "zoom rtms not configured"

  @doc """
  The Fermix Messages helper (M54 §10.4): whether it is installed, the version
  this build pins, and the `codesign --verify --deep --strict` plus Team ID
  check the installer itself runs. Never spawns the helper. Off a Mac the
  channel does not exist, so the row does not apply.

  Seams: `macos?:`, `enabled?:`, `bundle:` (a `HelperInstaller.bundle_path/0`
  answer) and `verify:` (a bundle path to `:ok | {:error, reason}`).
  """
  @spec imessage_helper(keyword()) :: result()
  def imessage_helper(opts \\ []) when is_list(opts) do
    if Keyword.get_lazy(opts, :macos?, &IMessage.macos?/0) do
      imessage_helper_row(
        Keyword.get_lazy(opts, :bundle, &IMessageHelper.bundle_path/0),
        Keyword.get_lazy(opts, :enabled?, &imessage_enabled?/0),
        Keyword.get(opts, :verify, &IMessageHelper.verify_bundle/1)
      )
    else
      not_applicable("imessage helper", "iMessage runs only on a Mac")
    end
  end

  defp imessage_helper_row({:error, :not_installed}, false, _verify),
    do: ok("imessage helper", "Fermix Messages is not installed; iMessage is off")

  defp imessage_helper_row({:error, :not_installed}, true, _verify) do
    warn(
      "imessage helper",
      "iMessage is on but Fermix Messages is not installed; turn iMessage on in the app " <>
        "to install it"
    )
  end

  defp imessage_helper_row({:ok, app}, _enabled?, verify), do: verified_helper_row(verify.(app))

  defp verified_helper_row(:ok) do
    ok(
      "imessage helper",
      "Fermix Messages installed (pinned #{IMessageHelper.pinned_version()}); " <>
        "signature verified for team #{IMessageHelper.team_id()}"
    )
  end

  defp verified_helper_row({:error, {:helper_unverified, reason}}) do
    fail(
      "imessage helper",
      "Fermix Messages (pinned #{IMessageHelper.pinned_version()}) failed signature " <>
        "verification: #{unverified_reason(reason)}; reinstall it"
    )
  end

  defp unverified_reason(:team_id_mismatch), do: "signed by another team"
  defp unverified_reason(reason) when is_binary(reason), do: reason

  @doc """
  The Fermix Messages probe (M54 §10.4): one entry per grant, the Messages
  account and session, and the recipient confirmation, naming the identity to
  grant exactly. Never prompts: the probe asks with `askUserIfNeeded: false`.

  Full Disk Access missing (or a database that cannot be read) fails the row;
  any other gap warns, because the channel reads but cannot yet answer. Probes
  only while iMessage is on and the helper is installed.

  Seams: `macos?:`, `enabled?:`, `installed?:`, `config:` (the saved section),
  `probe:` and `policy:` (zero-arity `Control.probe/1` and `Control.policy_get/1`).
  """
  @spec imessage_permissions(keyword()) :: result()
  def imessage_permissions(opts \\ []) when is_list(opts) do
    cond do
      not Keyword.get_lazy(opts, :macos?, &IMessage.macos?/0) ->
        not_applicable("imessage permissions", "iMessage runs only on a Mac")

      not Keyword.get_lazy(opts, :enabled?, &imessage_enabled?/0) ->
        ok("imessage permissions", "iMessage is off; nothing was probed")

      not Keyword.get_lazy(opts, :installed?, &IMessageHelper.installed?/0) ->
        warn("imessage permissions", "Fermix Messages is not installed, so nothing was probed")

      true ->
        imessage_probed(opts)
    end
  end

  defp imessage_probed(opts) do
    probe = Keyword.get(opts, :probe, fn -> IMessageControl.probe() end)

    case probe.() do
      {:ok, state} ->
        imessage_permissions_row(state, imessage_policy_matches?(state, opts))

      {:error, reason} ->
        fail("imessage permissions", "could not probe Fermix Messages: #{inspect(reason)}")
    end
  end

  # The stored policy is read only when the probe says one is confirmed: absent
  # or unconfirmed already means "awaiting confirmation".
  defp imessage_policy_matches?(%{policy: :confirmed}, opts) do
    reader = Keyword.get(opts, :policy, fn -> IMessageControl.policy_get() end)
    config = Keyword.get_lazy(opts, :config, &imessage_config/0)

    case reader.() do
      {:ok, policy} -> IMessageControl.policy_matches_config?(policy, config)
      {:error, _reason} -> false
    end
  end

  defp imessage_policy_matches?(_state, _opts), do: false

  defp imessage_permissions_row(state, matches?) do
    detail =
      Enum.join(
        [
          "Full Disk Access: " <> fda_word(state.full_disk_access),
          "Messages data: " <> Atom.to_string(state.db),
          "automation: " <> automation_word(state.automation),
          "signed in: " <> yes_no_unknown(state.signed_in),
          "user session: " <> yes_no_unknown(state.user_session),
          "recipients: " <> recipients_word(state.policy, matches?)
        ],
        "; "
      )

    imessage_status(state, matches?).("imessage permissions", detail)
  end

  defp imessage_status(%{full_disk_access: :denied}, _matches?), do: &fail/2
  defp imessage_status(%{db: db}, _matches?) when db != :readable, do: &fail/2

  defp imessage_status(state, matches?) do
    ready? =
      state.automation == :granted and state.signed_in == true and state.user_session and matches?

    if ready?, do: &ok/2, else: &warn/2
  end

  defp fda_word(:granted), do: "granted"
  defp fda_word(:denied), do: "not granted; grant Fermix Messages, in Full Disk Access"

  defp automation_word(:granted), do: "granted"
  defp automation_word(:denied), do: "denied; allow Fermix Messages to control Messages"
  defp automation_word(:not_determined), do: "not asked yet; use Grant to raise the prompt"
  defp automation_word(:unknown), do: "unknown; open Messages, then probe again"

  defp yes_no_unknown(true), do: "yes"
  defp yes_no_unknown(false), do: "no"
  defp yes_no_unknown(:unknown), do: "unknown"

  defp recipients_word(:confirmed, true), do: "confirmed"
  defp recipients_word(:confirmed, false), do: "differ from settings; awaiting confirmation"
  defp recipients_word(_policy, _matches?), do: "not confirmed; awaiting confirmation"

  defp imessage_enabled?, do: Keyword.get(imessage_config(), :enabled) == true

  defp imessage_config, do: Application.get_env(:fermix_channels, :imessage, [])

  @doc """
  The computer-use rows from ONE probe: the `computer use` row
  (`computer_use_permissions/2`), then, on a Linux helper, a row per fact its probe
  reports — the display server, the accessibility bus, the ATK bridge, each toolkit
  note, the pixel route the helper took (where it names one), the X11 pixel route,
  the desktop portal and its stored Screenshot answer.

  Read-only on every path: the probe raises no prompt and starts no service, and
  these rows only format what it read. macOS, and every state that probed nothing,
  add no row.
  """
  @spec computer_use({:ok, map()} | {:error, term()}, keyword()) :: [result()]
  def computer_use(result \\ ProviderProbe.computer_use_permissions(), opts \\ [])
      when is_list(opts) do
    [computer_use_permissions(result, opts) | linux_computer_use_rows(result)]
  end

  @doc """
  The rows `computer_use/2` prints after its `computer use` row: on a Linux
  helper, one per fact its probe reports, in that order; none for macOS or for a
  state that probed nothing.

  `computer_use.permissions.get` answers these rows as they are, and the Linux
  app renders their details verbatim, so they are held to the management copy
  rules (`FermixCore.Management.Copy`) and doctor and the app's pane read one
  producer. The `computer use` row is not one of them.
  """
  @spec linux_computer_use_rows({:ok, map()} | {:error, term()}) :: [result()]
  def linux_computer_use_rows({:ok, %{state: :probed, platform: "linux"} = probe}) do
    [
      display_server_row(probe),
      accessibility_bus_row(probe.accessibility_bus),
      atk_bridge_row(probe.accessibility_packages)
    ] ++
      toolkit_rows(probe.toolkit_notes) ++
      pixel_route_rows(probe.pixel_route) ++
      [x11_pixels_row(probe), desktop_portal_row(probe), portal_screenshot_row(probe)]
  end

  def linux_computer_use_rows({:ok, %{state: _state}}), do: []
  def linux_computer_use_rows({:error, _reason}), do: []

  defp display_server_row(%{display_server: server, display_adopted: adopted})
       when server in ["x11", "wayland"],
       do: ok("display server", server <> adoption(adopted))

  defp display_server_row(%{display_server: "none"}),
    do: warn("display server", "none: no display answers, so computer use reaches no screen")

  defp display_server_row(%{display_server: server}),
    do: warn("display server", "#{server}: the helper named no display server this build knows")

  defp adoption(true) do
    ", adopted from the user manager: the helper had no display of its own and reaches the " <>
      "session's as its own"
  end

  defp adoption(false), do: ", the helper's own"
  defp adoption(nil), do: "; whether it was adopted from the user manager is unknown"

  defp accessibility_bus_row(%{state: "answering", applications: count})
       when is_integer(count) and count > 0 do
    noun = if count == 1, do: "application", else: "applications"
    ok("accessibility bus", "answering, with #{count} #{noun}")
  end

  defp accessibility_bus_row(%{state: "answering", applications: nil}) do
    ok("accessibility bus", "answering; the helper did not say how many applications are on it")
  end

  defp accessibility_bus_row(%{state: state, applications: count})
       when state == "empty" or (state == "answering" and count == 0) do
    warn(
      "accessibility bus",
      "answering, but no application is on it, so there is no control to list yet"
    )
  end

  defp accessibility_bus_row(%{state: "unavailable", cause: cause, detail: detail}),
    do: warn("accessibility bus", "unavailable" <> bus_reason(cause, detail))

  defp accessibility_bus_row(_unknown) do
    warn("accessibility bus", "unknown: the helper did not say whether its registry answers")
  end

  # The cause is one of compux's closed words (`no_session_bus`, `not_installed`
  # and the rest), so it is backticked as the literal it is; the detail is the
  # helper's own sentence.
  defp bus_reason(nil, nil), do: ": the helper gave no reason"
  defp bus_reason(cause, nil), do: " (`#{cause}`)"
  defp bus_reason(nil, detail), do: ": #{detail}"
  defp bus_reason(cause, detail), do: " (`#{cause}`): #{detail}"

  # Information, never a warning: an ATK bridge older than 2.52 aborts a GTK 3
  # application asked for its action list, and the helper never asks it. The
  # sentence names the person's own version and no version of ours, which the
  # next release would make stale.
  defp atk_bridge_row(%{source: source, atk_bridge: version})
       when is_binary(source) and is_binary(version),
       do: ok("atk bridge", atk_bridge_text(version))

  defp atk_bridge_row(%{source: source, atk_bridge: nil}) when is_binary(source),
    do: ok("atk bridge", "not installed")

  defp atk_bridge_row(_unread), do: ok("atk bridge", "unknown: no package database was read")

  defp atk_bridge_text(version) do
    case bridge_release(version) do
      {:ok, release} when release < {2, 52} ->
        "#{version}, old enough that a GTK 3 application asked for its action list aborts " <>
          "on that call, and computer use never asks it"

      {:ok, _release} ->
        version

      :error ->
        "#{version}, which does not say whether it is old enough to abort a GTK 3 " <>
          "application asked for its action list"
    end
  end

  # A Debian version: an optional epoch, then the upstream major and minor.
  defp bridge_release(version) do
    case Regex.run(~r/^(?:\d+:)?(\d+)\.(\d+)/, version) do
      [_match, major, minor] -> {:ok, {String.to_integer(major), String.to_integer(minor)}}
      nil -> :error
    end
  end

  defp toolkit_rows(notes) when is_list(notes),
    do: Enum.map(notes, &ok("toolkit #{&1.toolkit}", &1.note))

  defp toolkit_rows(nil), do: []

  # The route the helper took for pixels. A helper from before the pixel route
  # names none, and then there is no row. No route warns, as an unavailable
  # route does everywhere in these rows and in the `computer use` row: Fermix
  # still works by control, so nothing has failed.
  defp pixel_route_rows(nil), do: []
  defp pixel_route_rows(route), do: [pixel_route_row(route)]

  defp pixel_route_row(%{route: "x11"}),
    do: ok("pixel route", "X11, through this session's X server")

  # Whether the desktop asks is the portal screenshot row's to say: a stored answer
  # means it never asks again.
  defp pixel_route_row(%{route: "portal"}), do: ok("pixel route", "GNOME's desktop portal")

  defp pixel_route_row(%{route: "none"} = route) do
    warn(
      "pixel route",
      "none: #{no_route_reason(route)}; Fermix works by controls alone, wherever the " <>
        "accessibility bus answers"
    )
  end

  defp pixel_route_row(_unknown),
    do: warn("pixel route", "unknown: the helper named a pixel route this build does not know")

  # One sentence per closed cause. The portal interface is the helper's closed
  # word, backticked as the literal it is.
  defp no_route_reason(%{cause: "no_display"}),
    do: "no display answers this session, neither Wayland nor X11"

  defp no_route_reason(%{cause: "no_session_bus"}),
    do: "this Wayland session has no session bus to reach the desktop portal on"

  defp no_route_reason(%{cause: "unsupported_desktop", desktop: "kde"}),
    do: "on Wayland only GNOME's desktop portal gives Fermix pixels, and this desktop is KDE"

  defp no_route_reason(%{cause: "unsupported_desktop"}) do
    "on Wayland only GNOME's desktop portal gives Fermix pixels, and this desktop is not GNOME"
  end

  defp no_route_reason(%{cause: "portal_not_running"}),
    do: "the desktop portal is not running on this session and did not start"

  defp no_route_reason(%{cause: "portal_unanswered"}),
    do: "the desktop portal answered with an error that does not say whether it runs"

  defp no_route_reason(%{cause: "portal_no_registry"}) do
    "the desktop portal has no host registry, which only a newer portal has, so Fermix " <>
      "cannot ask it for pixels under its own app id"
  end

  defp no_route_reason(%{cause: "portal_missing", interface: nil}),
    do: "the desktop portal on this session lacks an interface the pixel route needs"

  defp no_route_reason(%{cause: "portal_missing", interface: interface}),
    do: "the desktop portal on this session has no `#{interface}` interface"

  defp no_route_reason(%{cause: nil}), do: "the helper gave no reason this build knows"

  # XTEST and the keyboard map are the X11 route's two needs. On Wayland the
  # route is the portal, so they are information there.
  defp x11_pixels_row(%{x11_pixels: pixels, display_server: server}) do
    detail = x11_pixels_text(pixels)

    if server == "x11" and pixels != %{xtest: true, keymap: true},
      do: warn("x11 pixels", detail <> x11_pixels_need(pixels)),
      else: ok("x11 pixels", detail)
  end

  defp x11_pixels_need(nil), do: "; the X11 pixel route needs one"
  defp x11_pixels_need(_pixels), do: "; the X11 pixel route needs both"

  defp x11_pixels_text(nil), do: "no X endpoint answers"

  defp x11_pixels_text(%{xtest: xtest, keymap: keymap}),
    do: "XTEST #{presence(xtest)}, keyboard map #{presence(keymap)}"

  defp presence(true), do: "present"
  defp presence(false), do: "missing"
  defp presence(nil), do: "unknown"

  # Without the host Registry (xdg-desktop-portal 1.18 and later) the helper would
  # share the empty app id with every host process, so it refuses pixels on
  # Wayland, as it does when no portal runs or none was read. On X11 the pixel
  # route never asks the portal.
  defp desktop_portal_row(%{portal: nil, display_server: server}),
    do: portal_status(server, false).("desktop portal", "not read: no session bus answered")

  defp desktop_portal_row(%{portal: portal, display_server: server}) do
    detail =
      Enum.join(
        [
          portal_version(portal.version),
          portal_running(portal.running),
          portal_registry(portal.registry)
        ],
        "; "
      )

    serves? = portal.running == true and portal.registry == true
    portal_status(server, serves?).("desktop portal", detail)
  end

  # The portal is the pixel route on Wayland alone: what keeps it from serving
  # warns there, and is information on X11.
  defp portal_status("wayland", false), do: &warn/2
  defp portal_status(_server, _serves?), do: &ok/2

  defp portal_version(nil), do: "xdg-desktop-portal version unknown"
  defp portal_version(version), do: "xdg-desktop-portal #{version}"

  # `false` is the bus saying nobody runs it; `nil` is an error that said neither.
  defp portal_running(true), do: "running"
  defp portal_running(false), do: "not running"
  defp portal_running(nil), do: "unknown whether it runs"

  defp portal_registry(true), do: "has the host registry"

  defp portal_registry(false),
    do: "no host registry, which only a newer portal has, so pixels on Wayland are refused"

  defp portal_registry(nil), do: "whether it has the host registry is unknown until it answers"

  # The helper never writes the permission store, so a stored no is the person's
  # to reset, and this is the one command that does it. It is backticked in the
  # sentence: a literal the person types, which the Linux app shows as code.
  @screenshot_reset "gdbus call --session --dest org.freedesktop.impl.portal.PermissionStore " <>
                      "--object-path /org/freedesktop/impl/portal/PermissionStore --method " <>
                      "org.freedesktop.impl.portal.PermissionStore.DeletePermission screenshot " <>
                      "screenshot io.tezra.fermix.ComputerUse"

  defp portal_screenshot_row(%{portal: nil}),
    do: ok("portal screenshot", "not read: no session bus answered")

  # A stored no keeps the portal from serving any screenshot, which refuses pixels
  # on Wayland and nothing yet on X11; the reset is there for either.
  defp portal_screenshot_row(%{portal: %{screenshot_permission: "no"}, display_server: server}) do
    portal_status(server, false).(
      "portal screenshot",
      "a stored no refuses every screenshot on Wayland until it is reset: `#{@screenshot_reset}`"
    )
  end

  defp portal_screenshot_row(%{portal: %{screenshot_permission: answer}}),
    do: ok("portal screenshot", stored_answer(answer))

  defp stored_answer("yes"), do: "allowed, by an answer the desktop keeps"

  defp stored_answer("unset"),
    do: "no answer stored; the desktop asks on the first screenshot on Wayland"

  defp stored_answer("not_running"),
    do: "the permission store is not running, so nothing was read"

  defp stored_answer(nil), do: "unknown: the permission store did not answer"

  @doc """
  Computer-use OS-permission state (docs/design/COMPUTER_USE_V2.md, Phase A). The
  load-bearing case is macOS: a GRANTED screen capture but DENIED input control is
  the silent-dropped-click symptom — `CGEventPost` is discarded without Accessibility,
  so a click returns ok yet nothing moves. The check names the exact fix. Probes the
  sidecar only when the feature is enabled and installed (otherwise it stays cheap).
  """
  @spec computer_use_permissions({:ok, map()} | {:error, term()}, keyword()) :: result()
  def computer_use_permissions(
        result \\ ProviderProbe.computer_use_permissions(),
        opts \\ []
      ) do
    case result do
      {:ok, %{state: :disabled}} ->
        ok("computer use", "disabled")

      {:ok, %{state: :not_installed}} ->
        not_installed_result(sidecar_target(opts))

      {:ok, %{state: :probed} = probe} ->
        format_computer_use_probe(probe)

      # The sidecar refuses every target but Apple-Silicon macOS and x86_64
      # Linux, and `linux_aarch64` is a first-class engine target — so this is
      # the architecture case, not a broken helper (M38 §8.2).
      {:error, {:unsupported_target, os, arch}} ->
        warn("computer use", unsupported_architecture_hint(os, arch))

      {:error, reason} ->
        fail("computer use", "could not probe the helper: #{inspect(reason)}")
    end
  end

  # Offering an install whose only outcome is `{:error, {:unsupported_target,
  # ...}}` is a lie told with a control. On a host the sidecar publishes no
  # build for, the row states the refusal instead of naming the setup pane.
  defp not_installed_result({:error, {:unsupported_target, os, arch}}) do
    warn("computer use", unsupported_architecture_hint(os, arch))
  end

  defp not_installed_result(_supported) do
    warn(
      "computer use",
      "enabled but the helper isn't installed — install it from setup#{install_version_note()}"
    )
  end

  # M38 §8.2's architecture sentence, verbatim for `linux_aarch64`: what is
  # refused, why, and what remains true. It names the platform the sidecar
  # refused rather than assuming one, because `macos_x86_64` is a first-class
  # engine target the sidecar publishes no build for either.
  defp unsupported_architecture_hint(os, arch) do
    "computer use is unavailable on this architecture. " <>
      "The computer-use sidecar publishes no #{platform_name(os, arch)} build, " <>
      "so there is nothing to install. Fermix itself is fully supported here."
  end

  defp platform_name("linux", "aarch64"), do: "arm64 Linux"
  defp platform_name("macos", "x86_64"), do: "Intel macOS"
  defp platform_name(os, arch), do: "#{os}-#{arch}"

  @doc """
  The experimental bound-window surface (M42 slice 5 §4): the flag, and what the
  installed helper says it can do.

  Facts come from `Setup.Doctor.computer_use_background/0` — the same positional
  seam `computer_use_permissions/2` takes — so the row is pure formatting and the
  tests inject every state. Read-only by construction: the deepest it goes is the
  `hello` the helper answers from its handshake identity, which captures nothing,
  clicks nothing and opens no consent dialog, and it only goes there when the flag
  is on. `:sidecar_target` is the platform seam `computer_use_permissions/2` takes:
  a Linux helper binds a window only under X11, so its reason for binding none is
  not an old build alone.
  """
  @spec computer_use_background({:ok, map()} | {:error, term()}, keyword()) :: result()
  def computer_use_background(
        result \\ ProviderProbe.computer_use_background(),
        opts \\ []
      )
      when is_list(opts) do
    case result do
      {:ok, %{state: :disabled}} ->
        ok("window binding", "computer use is off, so there is nothing to bind")

      {:ok, %{state: :off}} ->
        ok("window binding", "off (experimental; enable it in setup once qualified)")

      {:ok, %{state: :not_installed}} ->
        warn("window binding", "on, but the computer-use helper isn't installed")

      {:ok, %{state: :read, capabilities: capabilities}} ->
        background_capability_result(capabilities, sidecar_target(opts))

      {:error, reason} ->
        fail("window binding", "could not read what the helper supports: #{inspect(reason)}")
    end
  end

  # The flag is on; whether the surface RUNS is the helper's answer. Both halves
  # are named, because "nothing happens" with one of them missing is exactly the
  # silence this row exists to break.
  defp background_capability_result(capabilities, target) do
    case Background.unavailable_reason(capabilities) do
      nil ->
        ok(
          "window binding",
          "on; the helper can bind a window and its on-screen indicator is present" <>
            method_suffix(capabilities) <> sidecar_version_suffix()
        )

      reason ->
        warn(
          "window binding",
          background_unavailable_hint(reason, target) <> sidecar_version_suffix()
        )
    end
  end

  # A Linux helper binds a window under X11 alone, so on Wayland no update makes
  # it bind one; the display server row says which session this is.
  defp background_unavailable_hint(:no_targets, {:ok, "linux-" <> _arch}) do
    "on, but this computer-use helper cannot bind a window in this session, so select_target " <>
      "is not offered: on Linux a window binds only under X11, never on Wayland (the display " <>
      "server row says which this is). Under X11, update the helper from setup."
  end

  defp background_unavailable_hint(:no_targets, _target) do
    "on, but this computer-use helper cannot bind a window — it publishes no target support, " <>
      "so every select_target is refused. Update the helper from setup."
  end

  # A Linux helper's badge is a program installed beside it; a macOS helper's is
  # part of its bundle.
  defp background_unavailable_hint(:indicator_missing, {:ok, "linux-" <> _arch}) do
    "on, but this computer-use helper has no on-screen indicator installed beside it, and " <>
      "Fermix will not work inside a window without one visible. Reinstall the helper from setup."
  end

  defp background_unavailable_hint(:indicator_missing, _target) do
    "on, but this computer-use helper's bundle has no on-screen indicator, and Fermix will " <>
      "not work inside a window without one visible. Reinstall the helper from setup."
  end

  defp background_unavailable_hint(:indicator_unknown, _target) do
    "on, but this computer-use helper does not report an on-screen indicator, and Fermix will " <>
      "not work inside a window without one visible. Update the helper from setup."
  end

  # Which mechanisms the build really has, named rather than assumed: a helper
  # that cannot capture a window, or cannot act through accessibility, binds a
  # window that nothing can then be done in.
  defp method_suffix(%{capture_methods: capture, input_methods: input}) do
    " · capture #{method_list(capture)} · input #{method_list(input)}"
  end

  defp method_list([]), do: "none reported"
  defp method_list(methods), do: Enum.join(methods, "+")

  defp sidecar_target(opts) do
    Keyword.get_lazy(opts, :sidecar_target, &Compux.Binary.target/0)
  end

  # On GNOME Wayland the route is the desktop portal, which asks the person on the
  # first pixel action and keeps the answer, so the route being there is no grant.
  defp format_computer_use_probe(%{
         screen_capture: true,
         input_control: true,
         display_server: "wayland"
       }) do
    ok(
      "computer use",
      "screen capture and input control go through the desktop portal, which asks the " <>
        "person on first use (wayland)#{sidecar_version_suffix()}"
    )
  end

  # On X11 nothing is granted either: the route is the session's own X server.
  defp format_computer_use_probe(%{
         screen_capture: true,
         input_control: true,
         platform: "linux",
         display_server: "x11"
       }) do
    ok(
      "computer use",
      "screen capture and input control go through this session's X server " <>
        "(x11)#{sidecar_version_suffix()}"
    )
  end

  defp format_computer_use_probe(%{screen_capture: true, input_control: true} = probe) do
    ok(
      "computer use",
      "screen capture and input control granted (#{probe.display_server})#{sidecar_version_suffix()}"
    )
  end

  defp format_computer_use_probe(%{screen_capture: true, input_control: false} = probe) do
    warn("computer use", computer_use_input_hint(probe) <> sidecar_version_suffix())
  end

  defp format_computer_use_probe(%{screen_capture: false} = probe) do
    warn("computer use", computer_use_capture_hint(probe) <> sidecar_version_suffix())
  end

  # The compux sidecar version the daemon resolves the helper by (same source the
  # web setup shows) — appended so `fermix doctor` reveals which computer-use build
  # is actually installed/running. Empty when compux isn't loaded, so the suffix
  # simply drops.
  defp sidecar_version_suffix do
    case compux_version() do
      "" -> ""
      v -> " · sidecar compux v#{v}"
    end
  end

  defp install_version_note do
    case compux_version() do
      "" -> ""
      v -> " (installs compux v#{v})"
    end
  end

  defp compux_version, do: to_string(Application.spec(:compux, :vsn))

  # Platform-specific remediation: name the exact pane (macOS) so the fix is one
  # step, not a hunt. On X11 input alone has a cause of its own, XTEST or the
  # keyboard map, which the x11 pixels row names; on Wayland one route serves both
  # halves, so input alone has none to name.
  defp computer_use_input_hint(%{platform: "macos"}) do
    "screen capture OK but input control is NOT granted — clicks and keystrokes are " <>
      "silently dropped. Grant Accessibility: System Settings → Privacy & Security → Accessibility."
  end

  defp computer_use_input_hint(%{display_server: "x11"} = probe) do
    "input control is not available (#{probe.platform}/x11): the X11 pixel route needs XTEST " <>
      "and the keyboard map, and the x11 pixels row says what this session has."
  end

  defp computer_use_input_hint(probe) do
    "input control is not available (#{probe.platform}/#{probe.display_server})."
  end

  @doc """
  Browser launch health on macOS: the disclaim exec shim must be present and
  able to resolve the private disclaim API, or every browser launch refuses
  (Chrome is never spawned undisclaimed — spawned directly it would inherit the
  daemon as TCC responsible process and raise App Management prompts keyed to
  the versioned install path). Elsewhere the shim is not used.

  A shim that ran and refused and a shim that could not be run at all are
  different faults with different fixes, so each gets its own row detail. The
  shim path is injectable so both unit-test hermetically.
  """
  @spec browser_disclaim({atom(), atom()}, Path.t() | nil) :: result()
  def browser_disclaim(os_type \\ :os.type(), shim \\ nil)

  def browser_disclaim({:unix, :darwin}, shim) do
    shim = shim_path(shim)

    if File.regular?(shim) do
      checked_disclaim_result(shim)
    else
      fail("browser", "disclaim shim missing at #{shim} — rebuild fermix or reinstall")
    end
  end

  def browser_disclaim(_os_type, _shim),
    do: ok("browser", "disclaim shim not required on this OS")

  # Injectable so the unrunnable-shim row unit-tests hermetically, the same way
  # `harness/1` injects its probes.
  defp shim_path(nil), do: Application.app_dir(:fermix_nif, "priv/disclaim")
  defp shim_path(path) when is_binary(path), do: path

  # The browser tasks run in, in the sentence the settings row publishes, plus
  # where it lives. `resolve_default/0` answers a refused `[fermix_core.browser]`
  # section (out of range, or naming an unusable profile) with the refusal
  # itself — the exact host whose owner runs `fermix doctor` to find out why.
  # Binding it with `{:ok, _}` would kill the whole run with a MatchError and
  # print nothing.
  defp browser_chrome_result do
    case ChromeLauncher.resolve_default() do
      {:ok, found} = resolved ->
        ok("browser", "disclaim shim ready; #{ChromeLauncher.sentence(resolved)} (#{found.path})")

      {:error, _error} = refused ->
        warn("browser", "disclaim shim ready; #{ChromeLauncher.sentence(refused)}")
    end
  end

  defp checked_disclaim_result(shim) do
    case disclaim_check(shim) do
      :ok ->
        browser_chrome_result()

      {:error, detail} ->
        fail("browser", "disclaim shim --check #{detail}; browser launches refuse until fixed")
    end
  end

  # A present-but-unrunnable shim (e.g. lost exec bit) must surface as a fail
  # row, not crash the doctor run — but it is a DIFFERENT fault from a shim that
  # ran and refused, and only the row tells the operator which one to fix. The
  # command's own words carry the diagnosis, bounded so a chatty failure cannot
  # swamp the report.
  defp disclaim_check(shim) do
    case System.cmd(shim, ["--check"], stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, status} -> {:error, "exited #{status}: #{brief(output)}"}
    end
  rescue
    error -> {:error, "could not run: #{Exception.message(error)}"}
  end

  # The report prints one line per row, and a shim that cannot resolve the
  # private API fails with a multi-line loader message — collapse it to one.
  defp brief(output) do
    output |> String.replace(~r/\s+/u, " ") |> String.trim() |> String.slice(0, 200)
  end

  @doc """
  Coding-harness health (design §13): per-vendor binary + version + network-free
  auth state, boot-registry vs current-PATH mismatch (§7.3), run counts
  (active/pending/dead-letter), and artifact quota usage. Returns `nil` to skip
  when the harness is disabled AND no vendor CLI is present.

  Each vendor's sign-in reads in the owner's words (`Harness.SignIn.word/1`):
  "sign-in found" (a file Fermix never asks the vendor about), "sign-in not
  verified", "not signed in", or "signed out (a run failed to sign in)" from
  this machine's coding store, read on a connection of its own so a tree-less
  CLI reads it too; the last two warn.

  Vendor detection, the sign-in marks, the capability registry, run counts, and
  the quota probe are all injectable (`:detections`, `:sign_in_marks`,
  `:registry`, `:counts`, `:quota`, `:harness_enabled`) so the check unit-tests
  hermetically. Run counts and the
  registry lookup degrade to a skip when the memory repo / registry are
  unavailable (the tree-less CLI), never a crash.
  """
  @spec harness(keyword()) :: result() | nil
  def harness(opts \\ []) when is_list(opts) do
    enabled? = Keyword.get_lazy(opts, :harness_enabled, &HarnessConfig.enabled?/0)
    # `fermix doctor` is a tree-less CLI verb, so the vendor `--version` probe must
    # run unsupervised (a supervised host needs the daemon's CommandHost tree).
    detections = Keyword.get_lazy(opts, :detections, &harness_detect_all/0)

    cond do
      not enabled? and not any_vendor_available?(detections) -> nil
      enabled? -> enabled_harness_result(detections, harness_marks(opts), opts)
      true -> disabled_harness_result(detections, harness_marks(opts))
    end
  end

  defp harness_marks(opts),
    do: Keyword.get_lazy(opts, :sign_in_marks, fn -> HarnessSignIn.marks([]) end)

  @doc """
  Computer history (MILESTONE_32 §15.3): this machine's opt-in row, where it
  has a recorder (M97 §8.3, `ComputerHistory.recorder?/1`: a Mac, and a Linux
  computer, whose row also says which applications its recorder cannot see,
  M97 stage 4 D3; never an Always On server, which this tree-less verb tells
  by its home and host, `Home.AlwaysOn.here?/1`). Tree-less —
  reports config-level state (availability, on/off, summarizer posture, allowlist
  sizes) plus the chain posture (§9.4): an enabled rail whose primary is not
  granted for history captures and summarizes but never appears in a reply, which
  is a **warn** here, with the grant that would fix it named. Runtime detail
  (spool size, pause) integrates with the capturer stage over the control socket.
  `:recorder?`/`:system`/`:config`/`:routes` are injectable so the row is
  hermetic on any CI; `:routes` takes `Selection.ordered_routes/0`'s own shape.
  """
  @spec computer_history(keyword()) :: result()
  def computer_history(opts \\ []) when is_list(opts) do
    if Keyword.get_lazy(opts, :recorder?, &ComputerHistory.recorder?/0) do
      computer_history_result(opts)
    else
      ok(
        "computer history",
        "no recorder on this computer: a Mac or a Linux computer records, and an " <>
          "Always On server records none"
      )
    end
  end

  defp computer_history_result(opts) do
    config =
      Keyword.get_lazy(opts, :config, fn ->
        Application.get_env(:fermix_core, :computer_history, [])
      end)

    if ComputerHistoryConfig.enabled?(config) do
      enabled_history_result(config, opts)
    else
      ok("computer history", "off (opt-in; enable in setup)")
    end
  end

  defp enabled_history_result(config, opts) do
    posture =
      ComputerHistoryGate.chain_posture(
        [surfaces?: true, config: config] ++ Keyword.take(opts, [:routes])
      )

    detail =
      "on; summarizer #{summarizer_label(ComputerHistoryConfig.summarizer(config))}; " <>
        "#{length(ComputerHistoryConfig.apps(config))} app(s) allowlisted. " <>
        ComputerHistoryGate.chain_posture_sentence(posture) <>
        unseen_apps_sentence(Keyword.get_lazy(opts, :system, &history_system/0))

    history_row(posture.state, detail)
  end

  # compux never switches an application's accessibility on (M86 R8), so a Linux
  # recorder sees only what the person's session already publishes. The row is
  # tree-less and reads no store, so it says which applications that is, and
  # `/history status`, which reads this computer's store, names them.
  defp unseen_apps_sentence(:linux),
    do:
      " On Linux an application records only while it publishes its controls on the " <>
        "accessibility bus: Chromium, Electron and Qt applications do so only while " <>
        "accessibility is on in your session; /history status names the allowlisted " <>
        "applications that recorded nothing."

  defp unseen_apps_sentence(_system), do: ""

  defp history_system, do: if(ComputerHistory.macos?(), do: :macos, else: :linux)

  # Only "unsurfaceable" is this row's own warning: capture is working and the
  # operator has one config line to add. A broken provider chain is reported here
  # but owned by the provider rows.
  defp history_row(:unsurfaceable, detail), do: warn("computer history", detail)
  defp history_row(_state, detail), do: ok("computer history", detail)

  defp summarizer_label(:local), do: "on-device"

  # The shipped default (`summarizer` key absent or "default"). Resolved through
  # the one shared resolver (§22.1) so this row never names a different vendor
  # than the one raw activity actually reaches — and so doctor cannot die with a
  # FunctionClauseError on a default-configured install.
  defp summarizer_label(:default_provider) do
    case ComputerHistoryConfig.default_summarizer_provider() do
      {:ok, provider} -> "subagent/default (#{provider}; raw activity leaves this Mac)"
      {:error, _reason} -> "default provider (none configured)"
    end
  end

  defp summarizer_label({:provider, provider}),
    do: "#{provider} (remote, raw activity leaves this Mac)"

  @doc """
  Skill-curation delivery health (MILESTONE_26_SKILL_CURATION §6.6 rung 3):
  when the feature is on, name whether proposals have an owner-private
  delivery target — a CLI-only install would otherwise mine forever and
  deliver nothing, with the situation visible only here and in
  `/skills proposals`. Pure config reads, safe for the tree-less CLI. Returns
  `nil` to skip when curation is disabled.
  """
  @spec skill_curation(keyword()) :: result() | nil

  def skill_curation(opts \\ []) when is_list(opts) do
    enabled? = Keyword.get_lazy(opts, :skill_curation_enabled, &SkillCurationConfig.enabled?/0)
    memory? = Keyword.get_lazy(opts, :memory_enabled, &FermixCore.Memory.Config.enabled?/0)

    target =
      Keyword.get_lazy(opts, :delivery_target, fn ->
        SkillCurationDelivery.resolve_target()
      end)

    cond do
      not enabled? ->
        nil

      not memory? ->
        %{
          name: "skill curation",
          status: :warn,
          detail: "enabled but memory persistence is off — the curation clock will not run"
        }

      target == :no_delivery_target ->
        %{
          name: "skill curation",
          status: :warn,
          detail:
            "no owner-private delivery target; proposals will wait in /skills proposals — " <>
              "set owner_user_id on a channel or [fermix_core.jobs] default_delivery_target"
        }

      true ->
        {:ok, resolved} = target
        ok("skill curation", "proposals deliver to #{delivered_to(resolved)}")
    end
  end

  # The Fermix app's inbox is named as a place (M106 §8); every other target
  # as its platform and destination.
  defp delivered_to(target) do
    if OwnerInbox.app?(target),
      do: OwnerInbox.place(target),
      else: "#{target.platform}:#{target.destination}"
  end

  # `fermix doctor` is a tree-less CLI verb, so the default probe runs the vendor
  # `--version` unsupervised and reads `~/.codex`/`~/.claude`. `config/test.exs`
  # overrides `:harness_vendor_detector` with an inert stub so `mix test` never
  # spawns a real CLI or touches host auth (the SecretWriterStub precedent).
  defp harness_detect_all do
    case Application.get_env(:fermix_core, :harness_vendor_detector) do
      fun when is_function(fun, 0) -> fun.()
      _unset -> HarnessVendors.detect_all(supervised: false)
    end
  end

  defp any_vendor_available?(detections) do
    Enum.any?(detections, fn {_vendor, detection} -> detection.available? end)
  end

  # Enabled: the feature is on, so no CLI at all is a real fault (fail); an
  # installed-but-unauthenticated vendor, a boot/PATH mismatch, dead-lettered
  # deliveries, or a breached quota each warn; otherwise ok.
  defp enabled_harness_result(detections, marks, opts) do
    counts = harness_counts(opts)
    quota = harness_quota(opts)
    mismatch = harness_mismatch(detections, opts)

    detail =
      [
        harness_vendor_detail(detections, marks),
        harness_marks_detail(marks),
        harness_consent_detail(opts),
        harness_counts_detail(counts),
        harness_quota_detail(quota),
        mismatch
      ]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join("; ")

    %{
      name: "coding harness",
      status: harness_status({detections, marks}, counts, quota, mismatch),
      detail: detail
    }
  end

  # Disabled but a CLI is present (else `harness/1` skipped): a valid config, not
  # a fault — report the detected vendors and how to turn the feature on.
  defp disabled_harness_result(detections, marks) do
    ok(
      "coding harness",
      "disabled in config; #{harness_vendor_detail(detections, marks)} — enable " <>
        "[fermix_core.harness] to use"
    )
  end

  defp harness_status(sign_ins, counts, quota, mismatch) do
    cond do
      harness_quota_fail?(quota) -> :fail
      harness_warn?(sign_ins, counts, quota, mismatch) -> :warn
      true -> :ok
    end
  end

  # A breached artifact quota HARD-BLOCKS admission (no new run can start), so it
  # is the one harness fail. Everything else — no/absent CLI while enabled, a
  # boot/PATH mismatch, dead-letters, low free space — is operator-actionable but
  # not a hard block, so it warns (keeping `fermix doctor`'s exit code honest:
  # the on-by-default harness with no CLI installed must not fail the whole run).
  defp harness_quota_fail?({:error, {:artifact_quota, %{kind: :quota_exceeded}}}), do: true
  defp harness_quota_fail?(_other), do: false

  defp harness_warn?({detections, marks}, counts, quota, mismatch) do
    not any_vendor_available?(detections) or mismatch != nil or
      harness_quota_warn?(quota) or harness_dead_letter?(counts) or
      harness_not_signed_in?(detections, marks) or match?({:error, _reason}, marks)
  end

  # Installed and either with no sign-in at all or signed out by a failed run.
  defp harness_not_signed_in?(detections, marks) do
    Enum.any?(detections, fn {_vendor, detection} ->
      detection.available? and harness_sign_in(detection, marks) in [:not_signed_in, :signed_out]
    end)
  end

  defp harness_sign_in(%{vendor: vendor, auth: auth}, {:ok, marks}),
    do: HarnessSignIn.view(auth, Map.get(marks, vendor))

  defp harness_sign_in(%{auth: auth}, {:error, _reason}), do: HarnessSignIn.view(auth, nil)

  defp harness_dead_letter?(:skipped), do: false
  defp harness_dead_letter?(%{dead_letter: dead_letter}), do: dead_letter > 0

  defp harness_quota_warn?(:ok), do: false

  defp harness_quota_warn?({:error, {:artifact_quota, %{kind: kind}}}),
    do: kind in [:below_min_free, :free_space_unknown]

  # First-use consent state (design §22): info-grade only — never a warn/fail by
  # itself, so it never enters `harness_status/4`. Injectable (`:harness_approved`)
  # so the check unit-tests without touching Application env.
  defp harness_consent_detail(opts) do
    approved? = Keyword.get_lazy(opts, :harness_approved, &HarnessConfig.approved?/0)
    if approved?, do: "consent: approved", else: "consent: not yet approved"
  end

  # Per-vendor one-liner: name + version (or "not installed") + sign-in word.
  defp harness_vendor_detail(detections, marks) do
    detections
    |> Map.values()
    |> Enum.sort_by(& &1.vendor)
    |> Enum.map_join(", ", &harness_vendor_line(&1, marks))
  end

  defp harness_vendor_line(%{vendor: vendor, available?: false}, _marks),
    do: "#{vendor} not installed"

  defp harness_vendor_line(%{vendor: vendor, version: version} = detection, marks) do
    "#{vendor} #{version || "installed"} " <>
      "(#{HarnessSignIn.word(harness_sign_in(detection, marks))})"
  end

  # This machine's coding store could not be read: the marks are unknown, so
  # the row says so rather than read every agent as never marked.
  defp harness_marks_detail({:ok, _marks}), do: nil
  defp harness_marks_detail({:error, reason}), do: "sign-in marks unreadable (#{inspect(reason)})"

  # Boot registry (which run tools seeded at boot) vs current-PATH detection: a
  # disagreement means a CLI was installed/removed since boot and a restart syncs
  # the advertised tools. Skipped (nil) when the registry is unavailable.
  defp harness_mismatch(detections, opts) do
    registry = Keyword.get(opts, :registry, CapabilityRegistry)

    case harness_registry_snapshot(registry) do
      :unavailable -> nil
      registered -> mismatch_from_snapshot(detections, registered)
    end
  end

  defp harness_registry_snapshot(registry) do
    Map.new(@harness_run_tools, fn {_vendor, tool} ->
      {tool, match?({:ok, _capability}, CapabilityRegistry.find(registry, tool))}
    end)
  rescue
    ArgumentError -> :unavailable
  end

  defp mismatch_from_snapshot(detections, registered) do
    mismatched =
      @harness_run_tools
      |> Enum.filter(fn {vendor, tool} ->
        Map.fetch!(registered, tool) != vendor_available?(detections, vendor)
      end)
      |> Enum.map(fn {vendor, _tool} -> vendor end)

    case mismatched do
      [] ->
        nil

      vendors ->
        "restart to sync #{Enum.join(vendors, ", ")} (boot registry differs from current PATH)"
    end
  end

  defp vendor_available?(detections, vendor) do
    case Map.get(detections, vendor) do
      %{available?: available?} -> available?
      _absent -> false
    end
  end

  # Run counts via the ledger; the memory repo may be unavailable in this VM
  # (the tree-less CLI / bootstrap_template_drift pattern), so guard the exit and
  # skip honestly.
  defp harness_counts(opts) do
    case Keyword.fetch(opts, :counts) do
      {:ok, counts} -> counts
      :error -> fetch_harness_counts()
    end
  end

  defp fetch_harness_counts do
    with {:ok, active} <- HarnessLedger.active_runs(),
         {:ok, pending} <- HarnessLedger.list(%{delivery_status: "pending"}, limit: 200),
         {:ok, dead} <- HarnessLedger.list(%{delivery_status: "dead_letter"}, limit: 200) do
      %{active: length(active), pending: length(pending), dead_letter: length(dead)}
    else
      _unavailable -> :skipped
    end
  catch
    :exit, _reason -> :skipped
  end

  defp harness_counts_detail(:skipped), do: "run counts skipped (memory repo unavailable)"

  defp harness_counts_detail(%{active: active, pending: pending, dead_letter: dead_letter}) do
    "#{active} active, #{pending} pending delivery, #{dead_letter} dead-letter"
  end

  # Same rule as the vendor probe above: a tree-less CLI verb cannot spawn under
  # the daemon's CommandHost. Omitting this raised out of the whole `doctor` run.
  defp harness_quota(opts) do
    case Keyword.fetch(opts, :quota) do
      {:ok, quota} -> quota
      :error -> HarnessArtifacts.admission_check(supervised: false)
    end
  end

  defp harness_quota_detail(:ok), do: "artifacts within quota"

  defp harness_quota_detail({:error, {:artifact_quota, detail}}), do: harness_quota_issue(detail)

  defp harness_quota_issue(%{kind: :quota_exceeded, used_bytes: used, quota_bytes: quota}) do
    "artifact quota exceeded (#{harness_gb(used)}/#{harness_gb(quota)} GB)"
  end

  defp harness_quota_issue(%{kind: :below_min_free, free_bytes: free}) do
    "low free space (#{harness_gb(free)} GB free)"
  end

  defp harness_quota_issue(%{kind: :free_space_unknown}), do: "free space unknown"

  defp harness_gb(bytes), do: Float.round(bytes / @bytes_per_gb, 1)

  defp computer_use_capture_hint(%{platform: "macos"}) do
    "screen capture is NOT granted — captures return wallpaper only. Grant Screen " <>
      "Recording: System Settings → Privacy & Security → Screen Recording."
  end

  # With no pixel route the helper serves neither half, and the pixel route row
  # names the cause; this row never guesses it.
  defp computer_use_capture_hint(%{pixel_route: %{route: "none"}} = probe) do
    "#{unavailable_halves(probe)} (#{probe.platform}/#{probe.display_server}): this session " <>
      "has no pixel route, and the pixel route row says why. Controls still work wherever " <>
      "the accessibility bus answers."
  end

  # On the portal route a stored Screenshot no refuses screenshots, and on
  # Wayland a point comes only from a screenshot, so the helper refuses every
  # pointer verb until the no is reset; keys and the verbs on a control still act.
  # The helper never resets it, and the portal screenshot row carries the command.
  defp computer_use_capture_hint(
         %{pixel_route: %{route: "portal"}, portal: %{screenshot_permission: "no"}} = probe
       ) do
    "#{unavailable_halves(probe)} (#{probe.platform}/#{probe.display_server}): the desktop " <>
      "keeps a \"no\" for Fermix's screenshots, so nothing can be aimed by point until it is " <>
      "reset, and the portal screenshot row has the command that resets it." <>
      keys_still_work(probe)
  end

  # A helper from before the pixel route names no cause. One route serves both
  # halves on Wayland: GNOME's desktop portal under the helper's own app id. Where
  # that cannot be had (another compositor, a portal without its Registry, one
  # that does not run) the helper refuses it, and the portal rows say which.
  # Never "use an X11 session": GNOME 50 and later offer none. The row names only
  # the halves the probe says are missing.
  defp computer_use_capture_hint(%{display_server: "wayland"} = probe) do
    "#{unavailable_halves(probe)} on this Wayland session. Computer use reaches a Wayland " <>
      "screen only through GNOME's desktop portal, under its own app id, which needs " <>
      "xdg-desktop-portal 1.18 or later; the desktop portal row says what this one has. " <>
      "Controls still work wherever the accessibility bus answers."
  end

  # On X11 the x11 pixels row says what the X server answered: no endpoint at
  # all, or which of XTEST and the keyboard map it lacks.
  defp computer_use_capture_hint(%{display_server: "x11"} = probe) do
    "#{unavailable_halves(probe)} (#{probe.platform}/x11): the x11 pixels row says why."
  end

  defp computer_use_capture_hint(probe) do
    "screen capture is not available (#{probe.platform}/#{probe.display_server})."
  end

  # The halves a probe whose screen capture is false says are missing.
  defp unavailable_halves(%{input_control: false}),
    do: "screen capture and input control are not available"

  defp unavailable_halves(%{input_control: true}), do: "screen capture is not available"

  defp keys_still_work(%{input_control: true}),
    do: " Keys and typing still work, and controls wherever the accessibility bus answers."

  defp keys_still_work(%{input_control: false}), do: ""

  defp format_channel_health([]), do: ok("channel health", "no enabled channels configured")

  defp format_channel_health(probes) do
    detail = Enum.map_join(probes, "; ", &format_channel_probe/1)

    cond do
      Enum.any?(probes, &(&1.status == :error)) -> fail("channel health", detail)
      Enum.any?(probes, &(&1.status == :warn)) -> warn("channel health", detail)
      true -> ok("channel health", detail)
    end
  end

  defp format_channel_probe(probe), do: "#{probe.name}=#{probe.status} (#{probe.detail})"

  @doc """
  Enabled plugins (M27 §7.8): per plugin, the install/compat state and the
  static `Plugins.Status` ladder, plus — for `remote_mcp` plugins — the live
  runtime status.

  Two facts shape this check:

    * **The runtime status table lives in the daemon**, keyed by the
      source-qualified `{:plugin, name}`. A one-shot CLI VM has no such table,
      so it is asked for over the control socket (`plugins_runtime_status`). A
      locally absent table is reported as unknown; it is NEVER read as `:ready`.
    * **`fermix doctor` is a tree-less CLI verb.** The static ladder probes an
      mcp-rail plugin's declared host runtime, which spawns a command — and
      `CommandRunner.resolve_supervisor!/1` RAISES without the daemon's
      `CommandHost.Supervisor`. The probe must therefore run unsupervised, the
      same threading `PluginsCommand.plugin_row/1` and `harness/1` do.

  `:client` and `:installed_root` are injectable so each state unit-tests
  hermetically.
  """
  @spec plugins(keyword()) :: result()
  def plugins(opts \\ []) when is_list(opts) do
    case Enum.sort(PluginConfig.enabled_plugins()) do
      [] -> ok("plugins", "none enabled")
      names -> enabled_plugins_result(names, opts)
    end
  end

  defp enabled_plugins_result(names, opts) do
    root_opts = Keyword.take(opts, [:installed_root])

    case PluginRegistry.list(root_opts) do
      {:ok, plugins} ->
        index = Map.new(plugins, &{&1.name, &1})
        entries = Enum.map(names, &plugin_entry(&1, index, root_opts))
        render_plugins(entries, plugin_runtime_statuses(entries, opts))

      {:error, reason} ->
        fail("plugins", "plugin catalog unreadable: #{inspect(reason)}")
    end
  end

  # An enabled name with no loadable manifest is statusable too: `Status` reads
  # the store and distinguishes `:not_installed` from `:incompatible`. Only a
  # `%Plugin{}` can declare a runtime.
  defp plugin_entry(name, index, root_opts) do
    status_opts = [probe: [supervised: false]] ++ root_opts

    case Map.fetch(index, name) do
      {:ok, plugin} ->
        status = PluginStatus.status(plugin, status_opts)
        %{name: name, status: status, live: live_rail(plugin, status)}

      :error ->
        %{name: name, status: PluginStatus.status(name, status_opts), live: nil}
    end
  end

  # What the daemon keeps a live status for: a remote plugin's connection, and
  # the helper program of a local one it has been asked to run. A helper the
  # static ladder or the plugin's own setting holds back is not run.
  defp live_rail(plugin, status) do
    cond do
      McpSource.remote?(plugin) -> "remote"
      status == :ready and helper_wanted?(plugin) -> "helper"
      true -> nil
    end
  end

  defp helper_wanted?(plugin),
    do: is_map(plugin.runtime) and PluginStatus.runtime_setting_satisfied?(plugin)

  # Only those two register an owner in the daemon's status table, so a host
  # with neither never pays for the socket round trip — and an empty table is
  # the truthful answer there, since no entry will consult it.
  defp plugin_runtime_statuses(entries, opts) do
    if Enum.any?(entries, & &1.live) do
      fetch_runtime_statuses(Keyword.get(opts, :client, &Client.request/1))
    else
      {:ok, %{}}
    end
  end

  defp fetch_runtime_statuses(client) do
    case client.("plugins_runtime_status") do
      {:ok, %{"status" => "ok", "runtime_status" => rows}} when is_list(rows) ->
        index_runtime_rows(rows)

      {:error, :not_running} ->
        :daemon_down

      {:error, reason} ->
        {:error, inspect(reason)}

      {:ok, other} ->
        {:error, "unexpected reply: #{inspect(other)}"}
    end
  end

  # The required fields come from the daemon's own serializer, so a row missing
  # either is a broken or version-skewed build — reported as a failed query
  # rather than rendered as a plugin whose runtime state is blank. `detail` and
  # `subject` are optional (an older daemon omits `subject`), but when
  # present they must be renderable, for the same reason.
  defp index_runtime_rows(rows) do
    if Enum.all?(rows, &valid_runtime_row?/1) do
      {:ok, Map.new(rows, &{&1["source"], runtime_triple(&1)})}
    else
      {:error, "malformed runtime_status rows"}
    end
  end

  defp valid_runtime_row?(%{"source" => source, "status" => status} = row) do
    is_binary(source) and is_binary(status) and
      optional_string?(Map.get(row, "detail")) and
      optional_string?(Map.get(row, "subject"))
  end

  defp valid_runtime_row?(_row), do: false

  defp optional_string?(value), do: is_nil(value) or is_binary(value)

  # A daemon predating either field simply omits it, which reads as "this
  # refusal names nothing" — the same shape a `:ready` row has.
  defp runtime_triple(row),
    do: {row["status"], present(row["detail"]), present(row["subject"])}

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_value), do: nil

  defp render_plugins(entries, runtime) do
    details = Enum.map(entries, &plugin_detail(&1, runtime))

    %{
      name: "plugins",
      status: details |> Enum.map(& &1.status) |> worst_plugin_status(),
      detail: Enum.map_join(details, "; ", & &1.text)
    }
  end

  defp plugin_detail(%{live: nil} = entry, _runtime) do
    %{status: static_plugin_status(entry.status), text: "#{entry.name}: #{entry.status}"}
  end

  defp plugin_detail(entry, {:ok, live}) do
    case Map.fetch(live, "plugin:#{entry.name}") do
      {:ok, triple} -> live_detail(entry, triple)
      :error -> absent_detail(entry)
    end
  end

  # The design's exact wording (§7.8). The static ladder alone drives severity
  # here: a down daemon is the `daemon socket` check's finding, not this one's,
  # and repeating it once per live plugin would bury the plugin's own state.
  defp plugin_detail(entry, :daemon_down) do
    %{
      status: static_plugin_status(entry.status),
      text:
        "#{entry.name}: #{entry.status} " <>
          "(#{entry.live}; runtime status unavailable — daemon not running)"
    }
  end

  # A reachable daemon that cannot answer is a real fault (version skew, or a
  # build without the op) — never silently treated as "no live plugins".
  defp plugin_detail(entry, {:error, message}) do
    %{
      status: :fail,
      text:
        "#{entry.name}: #{entry.status} (#{entry.live}; runtime status query failed: #{message})"
    }
  end

  # Rendered by the shared resolver, so this row, the daemon's log line, and the
  # setup UI cannot describe the same refusal three different ways.
  defp live_detail(entry, {status, _detail, _subject} = triple) do
    %{
      status: worst_plugin_status([static_plugin_status(entry.status), runtime_status(status)]),
      text:
        "#{entry.name}: #{entry.status} " <>
          "(#{entry.live}; runtime #{RuntimeStatus.describe(triple)})"
    }
  end

  # The daemon is up and holds no owner for this source. When the plugin is not
  # startable the static ladder already says why; when it IS startable this is
  # the "enabled and credentialed but never connected" state — one reload or
  # restart away — which nothing else on the report would surface.
  defp absent_detail(entry) do
    %{
      status: worst_plugin_status([static_plugin_status(entry.status), :warn]),
      text: "#{entry.name}: #{entry.status} (#{entry.live}; no live client registered)"
    }
  end

  # Enabled but structurally unusable: the operator's config names a plugin this
  # build cannot run at all. Every other non-ready status is a setup step that
  # has not been finished yet.
  @plugin_broken_statuses [:not_installed, :incompatible, :error]

  defp static_plugin_status(:ready), do: :ok
  defp static_plugin_status(status) when status in @plugin_broken_statuses, do: :fail
  defp static_plugin_status(_status), do: :warn

  # The §7.8 terminal states that mean "do not call tools": a signed-contract,
  # collision, or endpoint-policy refusal is a defect, not a pending step.
  @remote_broken_statuses ~w(
    invalid_remote_config upstream_contract_mismatch capability_conflict
    remote_security_blocked remote_protocol_error
  )

  defp runtime_status("ready"), do: :ok
  defp runtime_status(status) when status in @remote_broken_statuses, do: :fail
  defp runtime_status(_status), do: :warn

  defp worst_plugin_status(statuses) do
    cond do
      :fail in statuses -> :fail
      :warn in statuses -> :warn
      true -> :ok
    end
  end

  @spec command_owner_config() :: result()
  def command_owner_config do
    report = ProviderProbe.command_owner_report()

    missing =
      report
      |> Enum.filter(&missing_command_owner?/1)
      |> Enum.map(& &1.channel)

    detail = Enum.map_join(report, ", ", &format_command_owner/1)

    case missing do
      [] ->
        ok("command owners", detail)

      # The gateway trusts only an explicit owner_user_id, so this is also the
      # row that tells an owner who allow-listed only their own id why chat
      # there cannot read their files.
      channels ->
        warn(
          "command owners",
          "owner_user_id not set for enabled channels: #{Enum.join(channels, ", ")}; " <>
            "their allow-listed senders chat at guest trust (no file access or " <>
            "attachments) until it is set; #{detail}"
        )
    end
  end

  defp missing_command_owner?(entry) do
    entry.enabled and is_nil(entry.owner_user_id) and
      CoreConfig.channel_ingress_authority(entry.channel) != :paired_device
  end

  @doc """
  Channel streaming configuration sanity (docs/design/CHANNEL_STREAMING.md §7):
  `streaming = "draft"` on a channel that cannot edit drafts is a silent no-op
  at runtime, so doctor is the loud boundary. `"block"` sends ordinary messages
  and works on every channel — nothing to validate. A configured channel that
  sets no `streaming` key reports its default, which is capability-derived
  ("draft" where the channel can edit in place, "block" otherwise), so only an
  explicit `streaming = "draft"` on an edit-less channel can be misconfigured.
  There is deliberately no
  provider-streaming check — env overrides and per-run profiles make a
  config-derived provider warning wrong in both directions; provider capability
  shows up in stream telemetry instead.
  """
  @spec streaming_config([FermixCore.Setup.Doctor.streaming_report()]) :: result()
  def streaming_config(report \\ ProviderProbe.streaming_config_report()) do
    misconfigured =
      Enum.filter(report, &(&1.streaming == "draft" and &1.capability != :draft_edit))

    enabled = Enum.filter(report, &(&1.streaming != "off"))

    cond do
      misconfigured != [] ->
        warn(
          "channel streaming",
          "streaming = \"draft\" on channels that cannot edit drafts (ignored at runtime): " <>
            Enum.map_join(misconfigured, ", ", & &1.name)
        )

      enabled == [] ->
        ok("channel streaming", "off (no configured channel streams)")

      true ->
        ok(
          "channel streaming",
          "streaming on: " <> Enum.map_join(enabled, ", ", &streaming_entry_detail/1)
        )
    end
  end

  # An explicit value that shadows a DIFFERENT derived default gets a hint, so
  # a default change ships visibly instead of silently bypassing everyone who
  # once wrote the key by hand. An explicit "off" is a clear opt-out and an
  # explicit value equal to the derived default changes nothing — neither is
  # hinted. Older report shapes without the annotation fields simply carry no
  # hint.
  defp streaming_entry_detail(entry) do
    base = "#{entry.name}=#{entry.streaming}"

    if Map.get(entry, :explicit?, false) and entry.streaming != Map.get(entry, :derived) do
      base <> " (explicit; unset derives #{entry.derived})"
    else
      base
    end
  end

  @spec sandbox_config() :: result()
  def sandbox_config do
    config = SandboxConfig.current()
    roots = SandboxMode.effective_roots(config)

    ok(
      "sandbox",
      "mode #{config.mode}, roots #{length(roots)}, env #{length(config.env.allow)}, " <>
        "presets #{length(config.commands.presets)}"
    )
  rescue
    error in ArgumentError -> fail("sandbox", Exception.message(error))
  end

  @doc """
  Whether the kernel holds the commands Fermix runs for the agent
  (OS_SANDBOX_ENFORCEMENT): on macOS `sandbox-exec` must apply a profile; on
  Linux the Landlock shim must report ABI 3 or later (Linux 6.2), asked of
  the shim the commands run through. Where it cannot, every confined command
  refuses, so the row fails with the sentence those commands get.
  `:seatbelt` and `:landlock` inject the probe's answer.
  """
  @spec os_sandbox({atom(), atom()}, keyword()) :: result()
  def os_sandbox(os_type \\ :os.type(), opts \\ [])

  def os_sandbox({:unix, :darwin}, opts) do
    case Keyword.get_lazy(opts, :seatbelt, &seatbelt_probe/0) do
      :ok ->
        ok("os sandbox", "commands are held by the kernel (Seatbelt)")

      {:error, detail} ->
        fail(
          "os sandbox",
          "sandbox-exec cannot apply a profile here (#{detail}); every command the agent " <>
            "runs fails until it can"
        )
    end
  end

  def os_sandbox({:unix, :linux}, opts) do
    case Keyword.get_lazy(opts, :landlock, fn -> Landlock.probe(Landlock.shim_path()) end) do
      {:ok, abi} ->
        ok("os sandbox", "commands are held by the kernel (Landlock ABI #{abi})")

      {:error, reason} ->
        fail(
          "os sandbox",
          Landlock.describe(reason) <>
            " Fermix needs Linux 6.2 or later with Landlock enabled (in the kernel's lsm= list)."
        )
    end
  end

  def os_sandbox(_os_type, _opts),
    do: not_applicable("os sandbox", "the kernel holds commands only on macOS and Linux")

  # The smallest profile, applied to a program that does nothing: what fails
  # here (a sandbox already around this process) fails every command.
  defp seatbelt_probe do
    probe = ["-p", "(version 1)(allow default)", "/usr/bin/true"]

    case System.cmd("/usr/bin/sandbox-exec", probe, stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, status} -> {:error, "exit #{status}: #{brief(output)}"}
    end
  rescue
    error in ErlangError -> {:error, "could not run sandbox-exec: #{inspect(error.original)}"}
  end

  @spec sandbox_trace_suggestions() :: result()
  def sandbox_trace_suggestions do
    suggestions =
      ConfigStore.workspace_paths().traces
      |> recent_sandbox_events()
      |> Enum.flat_map(&grant_suggestion/1)
      |> Enum.uniq()

    case suggestions do
      [] -> ok("sandbox traces", "no recent sandbox roadblocks")
      targets -> warn("sandbox traces", format_grant_suggestions(targets))
    end
  end

  @doc """
  Offline token-expiry sweep: flags any OAuth profile in the auth store whose
  access token is stale (well past expiry — `TokenExpiry.stale?/1`), i.e. dormant
  and likely needing re-auth. The cheap, no-network counterpart to `auth_probe`
  (which lives behind `--full`): a token that lapsed from disuse fails silently
  until its provider is next selected. Used providers refresh on access, so this
  only fires for genuinely idle ones.
  """
  @spec auth_token_expiry() :: result()
  def auth_token_expiry do
    case ProviderProbe.stale_token_profiles() do
      {:ok, []} ->
        ok("auth tokens", "no stale OAuth tokens")

      {:ok, names} ->
        warn("auth tokens", "stale, re-auth may be needed: #{Enum.join(names, ", ")}")

      {:error, reason} ->
        fail("auth tokens", "could not read auth store: #{inspect(reason)}")
    end
  end

  @spec auth_file_permissions() :: result()
  def auth_file_permissions do
    path = AuthStore.path()

    case AuthStore.validate_permissions(path) do
      :ok ->
        auth_ok_result(path)

      {:error, {:insecure_permissions, ^path, mode}} ->
        fail("auth perms", AuthStore.permissions_message(path, mode))

      {:error, reason} ->
        fail("auth perms", "stat #{path}: #{inspect(reason)}")
    end
  end

  @doc """
  Reports whether `FERMIX_HOME` itself is `0700`.

  The home holds `memory.db` — full conversation text — plus `config.toml` and
  every trace file; only `auth.json` carries its own `0600`. `ConfigStore`
  restricts the mode on every daemon boot, but deliberately only logs on
  failure, because returning an error there would take the supervision tree
  down. A home that could not be secured therefore has to surface here, which is
  the same division of labour `auth perms` already uses.
  """
  @spec home_permissions() :: result()
  def home_permissions do
    home = ConfigStore.fermix_home()

    case File.stat(home) do
      {:ok, %File.Stat{mode: mode}} ->
        home_permissions_result(home, Bitwise.band(mode, 0o777))

      {:error, reason} ->
        fail("home perms", "stat #{home}: #{inspect(reason)}")
    end
  end

  defp home_permissions_result(home, 0o700), do: ok("home perms", "#{home} is 0700")

  defp home_permissions_result(home, mode) do
    fail(
      "home perms",
      "#{home} is #{Integer.to_string(mode, 8)} — it holds memory.db, config.toml " <>
        "and traces. Fix with: chmod 700 #{home}"
    )
  end

  @doc """
  Reports the `cosign` executable this host actually resolves (M38 §11.3).

  Two shipped features shell out to it and fail closed without it: `fermix
  upgrade` verifies the downloaded binary's keyless signature, and every plugin
  install verifies the plugin's. A Homebrew install pulls cosign in as a formula
  dependency; `curl | sh` does not, and Homebrew installs are the ones that
  never reach `fermix upgrade` anyway. So on the install path that actually uses
  the verifier, cosign is absent by default — and without this row the operator
  discovers that only when an upgrade or a plugin install refuses.

  The row reports the **resolved path**, because on a packaged Linux host the
  answer can be the distribution's own cosign or the one the package bundles at
  `/usr/lib/fermix/cosign`, which the shared PATH baseline appends last, and
  which of the two answered is the fact an operator needs. The remedy names the
  install family's own command rather than Homebrew's on every host.
  """
  @spec cosign(keyword()) :: result()
  def cosign(opts \\ []) when is_list(opts) do
    opts
    |> Keyword.get_lazy(:cosign_path, fn -> System.find_executable("cosign") end)
    |> cosign_result(opts)
  end

  defp cosign_result(nil, opts) do
    warn(
      "cosign",
      "not on PATH — `fermix upgrade` and `fermix plugins install` both refuse " <>
        "without it. " <> cosign_remedy(opts)
    )
  end

  defp cosign_result(path, _opts) when is_binary(path), do: ok("cosign", "present at #{path}")

  # One sentence per install family, chosen by the distribution identity and the
  # host — the same two questions `Upgrade.InstallMethod` asks, in the same
  # order, so the row and the refusal cannot name different package managers.
  defp cosign_remedy(opts) do
    cond do
      packaged?(opts) ->
        "Install your distribution's own (`sudo apt install cosign`, " <>
          "`sudo dnf install cosign`, or `sudo zypper install cosign`), or the bundled " <>
          "`/usr/lib/fermix/cosign` is used."

      linux?(opts) ->
        "Install it from https://github.com/sigstore/cosign, or use the Linux package, " <>
          "which bundles its own."

      true ->
        "Install it from https://github.com/sigstore/cosign (`brew install cosign` on macOS)."
    end
  end

  @doc """
  Which store new secrets go to, whether it can be used right now, and where
  the secrets this home already has are kept (M38 §7.2). A store that cannot
  answer is a failure when secrets are waiting in it, because those channels
  and providers are down until it does; a warning when nothing is.
  """
  @spec secret_store() :: result()
  @spec secret_store(keyword()) :: result()
  def secret_store(opts \\ []) do
    case runtime_config_snapshot() do
      {:ok, snapshot} -> secret_store_result(snapshot, opts)
      {:error, detail} -> fail("secret store", "could not inspect config.toml: #{detail}")
    end
  end

  defp secret_store_result(snapshot, opts) do
    store = Keyword.get(opts, :store) || SecretWriter.store()
    # The command starts no supervision tree, so its question runs unsupervised.
    asked = [store: store, supervised: false] ++ Keyword.take(opts, [:impl])
    verdict = Keyword.get(opts, :verdict) || SecretWriter.probe(asked)
    counts = sentinel_counts(snapshot)
    waiting = Map.get(counts, verdict.store, 0)
    where = secret_store_summary(store, counts)

    cond do
      verdict.state == :available ->
        ok("secret store", "#{where}; #{verdict.sentence}")

      verdict.state == :unknown ->
        warn("secret store", "#{where}; #{verdict.sentence}#{evidence_suffix(verdict)}")

      waiting > 0 ->
        fail(
          "secret store",
          "#{where}; #{verdict.sentence}; #{waiting} secret(s) stay unreadable until then"
        )

      true ->
        warn("secret store", "#{where}; #{verdict.sentence}")
    end
  end

  # How many persisted secrets each store holds, by sentinel.
  defp sentinel_counts(snapshot) do
    SecretPaths.all()
    |> Enum.map(&SecretStore.get_snapshot_value(snapshot, &1.path))
    |> Enum.flat_map(fn value ->
      case SecretWriter.store_of_sentinel(value) do
        {:ok, store} -> [store]
        :error -> []
      end
    end)
    |> Enum.frequencies()
  end

  defp secret_store_summary(store, counts) do
    keyring = Map.get(counts, :keyring, 0)
    file = Map.get(counts, :file, 0)

    location =
      case store do
        :keyring -> "new secrets go to the OS keyring"
        :file -> "new secrets go to files under #{SecretWriter.File.directory()}"
      end

    "#{location}; stored: #{keyring} in the keyring, #{file} in files"
  end

  defp evidence_suffix(%{evidence: evidence}) when is_binary(evidence), do: " (#{evidence})"
  defp evidence_suffix(_verdict), do: ""

  @spec plaintext_secrets() :: result()
  def plaintext_secrets do
    case runtime_config_snapshot() do
      {:ok, snapshot} -> plaintext_secrets_result(snapshot)
      {:error, detail} -> fail("setup secrets", "could not inspect config.toml: #{detail}")
    end
  end

  defp plaintext_secrets_result(snapshot) do
    case SecretMigration.plaintext_secrets(snapshot) do
      [] ->
        ok("setup secrets", "no plaintext setup secrets in config.toml")

      secrets ->
        names = Enum.map_join(secrets, ", ", & &1.env)

        warn(
          "setup secrets",
          "plaintext setup secrets found in #{ConfigStore.path()}: #{names}; run `fermix setup --migrate-secrets`"
        )
    end
  end

  # `load_runtime_config` RAISES on a config its normalizers refuse (an unknown
  # section key, an invalid value) — the same refusal that stops the daemon's
  # boot. The diagnostic verb must render that refusal as a failed row, not die
  # of it with a stacktrace and zero output.
  #
  # Both exception kinds on that path have to be named: the normalizers raise
  # ArgumentError, while the legacy provider-layout refusal
  # (`raise_old_provider_layout!/0`) is a bare `raise`, i.e. a RuntimeError.
  # Catching one and not the other still dies on the other.
  #
  # Reachability, recorded so this is not mistaken for operator-visible
  # behaviour: in the shipped binary the release config provider evaluates the
  # same load_runtime_config at boot and raises before Fermix.CLI dispatches,
  # so this rescue fires only where that provider chain does not run.
  defp runtime_config_snapshot do
    case ConfigStore.load_runtime_config(resolve_secrets: false) do
      {:ok, snapshot} -> {:ok, snapshot}
      {:error, reason} -> {:error, ConfigStore.load_error_sentence(reason)}
    end
  rescue
    error in [ArgumentError, RuntimeError] -> {:error, Exception.message(error)}
  end

  defp recent_sandbox_events(trace_dir) do
    trace_dir
    |> recent_sandbox_trace_files()
    |> Enum.flat_map(&read_jsonl_file/1)
  end

  defp recent_sandbox_trace_files(trace_dir) do
    today = Date.utc_today()

    0..(@sandbox_trace_days - 1)
    |> Enum.map(fn days_ago ->
      date = today |> Date.add(-days_ago) |> Date.to_iso8601()
      Path.join([trace_dir, date, "sandbox_event.jsonl"])
    end)
    |> Enum.filter(&File.exists?/1)
  end

  defp read_jsonl_file(path) do
    case File.read(path) do
      {:ok, contents} ->
        contents
        |> String.split("\n", trim: true)
        |> Enum.flat_map(&decode_jsonl_line/1)

      {:error, _reason} ->
        []
    end
  end

  defp decode_jsonl_line(line) do
    case Jason.decode(line) do
      {:ok, row} when is_map(row) -> [row]
      _other -> []
    end
  end

  defp grant_suggestion(%{
         "decision" => "deny",
         "reason_tag" => tag,
         "resource" => resource,
         "capability" => capability
       })
       when tag in ["outside_root", "blocked_root"] and is_binary(resource) do
    grant_target(capability, resource)
  end

  defp grant_suggestion(_row), do: []

  defp grant_target("shell", path), do: [path]
  defp grant_target("git_write", path), do: [path]
  defp grant_target("file_write", path), do: [Path.dirname(path)]
  defp grant_target("file_edit", path), do: [Path.dirname(path)]
  defp grant_target(_capability, _path), do: []

  defp format_grant_suggestions(targets) do
    shown = Enum.take(targets, @sandbox_trace_limit)
    remaining = length(targets) - length(shown)

    commands =
      shown
      |> Enum.map_join("; ", &"fermix grant path #{&1}")

    if remaining > 0 do
      "recent sandbox roadblocks: #{commands}; +#{remaining} more"
    else
      "recent sandbox roadblocks: #{commands}"
    end
  end

  @spec upgrade_available?(keyword()) :: result()
  def upgrade_available?(opts \\ []) do
    if app_engine?(opts), do: app_managed_upgrade_row(), else: manifest_upgrade_row(opts)
  end

  defp app_managed_upgrade_row do
    not_applicable(
      "upgrade",
      "managed by Fermix.app; updates ship as whole-app releases, not standalone binaries"
    )
  end

  defp manifest_upgrade_row(opts) do
    case Manifest.fetch(opts) do
      {:ok, manifest} ->
        case Manifest.compare_versions(current_version(), manifest.latest) do
          :lt -> warn("upgrade", "#{current_version()} -> #{manifest.latest} available")
          :eq -> ok("upgrade", "on the latest version (#{manifest.latest})")
          :gt -> warn("upgrade", "current #{current_version()} > latest #{manifest.latest}")
          {:error, reason} -> fail("upgrade", inspect(reason))
        end

      {:error, reason} ->
        fail("upgrade", inspect(reason))
    end
  end

  defp compare_against_manifest(binary_path, opts) do
    actual = sha256_file(binary_path)

    case Manifest.fetch(opts) do
      {:ok, manifest} ->
        target_match = match_artifact_sha(manifest, actual, opts)
        format_integrity_result(binary_path, actual, target_match)

      {:error, reason} ->
        warn("binary integrity", "could not fetch manifest: #{inspect(reason)}")
    end
  end

  defp match_artifact_sha(manifest, actual_sha, opts) do
    target =
      case Keyword.get(opts, :target) do
        nil -> Manifest.target_for_host()
        explicit -> {:ok, explicit}
      end

    with {:ok, t} <- target,
         {:ok, release} <- Manifest.latest_release(manifest),
         {:ok, artifact} <- Manifest.select_artifact(release, t) do
      if String.downcase(artifact.sha256) == actual_sha,
        do: {:match, manifest.latest},
        else: {:mismatch, artifact.sha256, manifest.latest}
    end
  end

  defp format_integrity_result(binary_path, actual, {:match, version}) do
    ok("binary integrity", "sha256 matches manifest for #{version} (#{actual_short(actual)})")
    |> Map.put(:detail, "binary at #{binary_path} matches releases.json (v#{version})")
  end

  defp format_integrity_result(_binary_path, actual, {:mismatch, expected, version}) do
    fail(
      "binary integrity",
      "sha mismatch vs manifest #{version}: got #{actual_short(actual)}, expected #{actual_short(expected)}"
    )
  end

  defp format_integrity_result(_binary_path, _actual, {:error, reason}) do
    warn("binary integrity", "could not match against manifest: #{inspect(reason)}")
  end

  defp actual_short(hex), do: String.slice(hex, 0, 12)

  defp sha256_file(path) do
    path
    |> File.stream!([], 64 * 1024)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  # Injectable for the same reason every other platform predicate here is: the
  # real one answers from THIS host, so a Linux row is unreachable from a macOS
  # test run and a macOS row from a Linux one.
  defp linux?(opts) do
    Keyword.get_lazy(opts, :linux?, fn ->
      case :os.type() do
        {:unix, :linux} -> true
        _other -> false
      end
    end)
  end

  defp log_path do
    log_config = Application.get_env(:fermix_core, :log, [])
    Keyword.get(log_config, :file, default_log_file())
  end

  defp default_log_file do
    Path.join(ConfigStore.workspace_paths().logs, "fermix.log")
  end

  defp current_version do
    case Application.spec(:fermix_core, :vsn) do
      nil -> "0.0.0"
      vsn -> to_string(vsn)
    end
  end

  defp age_seconds(mtime) when is_tuple(mtime) do
    case NaiveDateTime.from_erl(mtime) do
      {:ok, ndt} ->
        seconds = NaiveDateTime.diff(NaiveDateTime.utc_now(), ndt, :second)
        max(seconds, 0)

      _ ->
        0
    end
  end

  defp format_threshold(value) when is_float(value) do
    :erlang.float_to_binary(value, [:short])
  end

  defp format_command_owner(%{
         channel: channel,
         enabled: enabled,
         owner_user_id: owner_user_id,
         sole_allowed_id?: sole_allowed_id?,
         command_allowlist: allowlist
       }) do
    owner_state = command_owner_state(channel, owner_user_id, sole_allowed_id?)

    "#{channel}=#{owner_state}, enabled=#{enabled}, allowlist=#{length(allowlist)}"
  end

  defp command_owner_state(channel, owner_user_id, sole_allowed_id?) do
    cond do
      CoreConfig.channel_ingress_authority(channel) == :paired_device ->
        "paired-device authority"

      sole_allowed_id? ->
        "owner missing (sole allowed id runs as guest)"

      is_nil(owner_user_id) ->
        "owner missing"

      true ->
        "owner set"
    end
  end

  defp auth_ok_result(path) do
    if File.exists?(path) do
      ok("auth perms", "auth.json is 0600 at #{path}")
    else
      ok("auth perms", "no auth.json present")
    end
  end

  @proxy_env_names ~w(HTTPS_PROXY https_proxy HTTP_PROXY http_proxy ALL_PROXY all_proxy)

  @doc """
  The outbound proxy (`[fermix_core.network]`): which one is set, what stays
  direct, and what cannot use it.

  Also the one place that says Fermix does not read `HTTPS_PROXY`: a host whose
  shell exports it and whose daemon cannot reach a provider looks, from every
  other check, like a provider outage. The variable is named, never printed.

  It describes the settings this process loaded. Run inside the daemon (the
  app's Doctor), it also sees when those differ from the egress the daemon
  started on. `fermix doctor` is its own process with no such history, so its
  row says the setting is read at start rather than claim it is in force. An
  unusable section never reaches here: the settings loader refuses it first.
  """
  @spec network_proxy(keyword()) :: result()
  def network_proxy(opts \\ []) when is_list(opts) do
    env = Keyword.get_lazy(opts, :env, &System.get_env/0)
    saved = Egress.new(Application.get_env(:fermix_core, :network, []))
    active = Egress.active()

    cond do
      saved != active -> warn("network", network_restart_detail(saved, active))
      Egress.describe(saved) == nil -> network_without_proxy(env, saved)
      true -> network_with_proxy(saved)
    end
  end

  # Either direction: a proxy saved and not yet in force, or one removed from
  # the settings that this process still sends traffic through.
  defp network_restart_detail(saved, active) do
    "the saved network settings take effect when Fermix restarts. " <>
      "Saved: #{network_label(saved)}. In force: #{network_label(active)}."
  end

  defp network_label(egress) do
    case Egress.describe(egress) do
      nil -> "no proxy"
      proxy -> "proxy #{proxy}"
    end
  end

  defp network_without_proxy(env, saved) do
    case Enum.find(@proxy_env_names, &(Map.get(env, &1, "") != "")) do
      nil ->
        not_applicable("network", "no outbound proxy configured" <> unused_bypass_note(saved))

      name ->
        warn(
          "network",
          "this environment sets #{name}, which Fermix does not read. To send traffic " <>
            "through a proxy, set proxy under [fermix_core.network] in config.toml and restart."
        )
    end
  end

  defp unused_bypass_note(%Egress{bypass: []}), do: ""
  defp unused_bypass_note(%Egress{}), do: " (proxy_bypass is set and has no effect without proxy)"

  defp network_with_proxy(saved) do
    summary =
      "#{network_label(saved)}, read when Fermix starts; direct: #{direct_summary(saved)}"

    case features_refused_by_proxy(saved) do
      [] ->
        ok(
          "network",
          "#{summary}. Voice, Discord, Zoom capture, streaming transcription, remote MCP " <>
            "plugins and iPhone push (APNs) cannot use a proxy."
        )

      refused ->
        warn(
          "network",
          "#{summary}. These are on and cannot use a proxy, so they will not connect: " <>
            "#{Enum.join(refused, ", ")}. If this machine reaches their hosts directly, " <>
            "list those hosts in proxy_bypass."
        )
    end
  end

  defp direct_summary(%Egress{bypass: []}), do: "this machine and private addresses"

  defp direct_summary(%Egress{bypass: bypass}),
    do: "this machine, private addresses, #{Enum.join(bypass, ", ")}"

  # The features an operator turned on whose transport refuses a proxied route
  # (`Egress.ensure_direct/2`), asked of the route itself, so a host listed in
  # `proxy_bypass` clears the warning.
  defp features_refused_by_proxy(egress) do
    realtime = RealtimeConfig.current()

    [
      {"voice", voice_wire(realtime.provider), realtime.enabled?},
      {"Discord", "wss://gateway.discord.gg", channel_enabled?(:discord)},
      {"Zoom capture", "wss://ws.zoom.us", MeetingsConfig.enabled?()}
    ]
    |> Enum.filter(fn {_name, url, enabled?} ->
      enabled? and Egress.ensure_direct(url, egress) != :ok
    end)
    |> Enum.map(fn {name, _url, _enabled?} -> name end)
  end

  # The host the voice engines of each provider dial.
  defp voice_wire("openai"), do: "wss://api.openai.com"
  defp voice_wire("xai"), do: "wss://api.x.ai"

  defp channel_enabled?(channel) do
    case CoreConfig.channel(channel) do
      {:ok, config} -> Keyword.get(config, :enabled, false) == true
      _absent -> false
    end
  end

  @doc """
  Validates the `[fermix_core.routing]` `subagent_*`/`cron_*`/`meeting_*`/
  `filter_*` model-routing keys. A typo'd provider/effort — especially in the
  UI-less `cron_*`, `meeting_*` and `filter_*` keys — is caught here at the
  operator's desk rather than at the next unattended job fire, meeting summary
  or cue filter call. (Whether a routing provider is actually authed is the
  `auth_probe` check's job.)
  """
  @spec routing_overrides() :: result()
  def routing_overrides do
    subagent = RoutingOverrides.subagent()
    cron = RoutingOverrides.cron()
    meeting = RoutingOverrides.meeting()
    filter = RoutingOverrides.filter()

    entries = [
      {"subagent_model", subagent},
      {"cron_model", cron},
      {"meeting_model", meeting},
      {"filter_model", filter}
    ]

    case validate_routing_models(entries) do
      :ok ->
        ok(
          "routing",
          "subagent: #{describe_override(subagent)}; cron: #{describe_override(cron)}; " <>
            "meeting: #{describe_override(meeting)}; filter: #{describe_override(filter)}"
        )

      {:error, message} ->
        fail("routing", message)
    end
  rescue
    error in ArgumentError -> fail("routing", Exception.message(error))
  end

  # Parsing only proves the provider/effort *atoms* are known. A model slug is
  # free-form, so a typo or a model removed from the catalog (or left pointing at
  # the wrong provider after a primary switch — design §9) passes parsing and
  # then fails at the next job/subagent spawn. Catch it here at the operator's
  # desk: an explicit provider must have facts for the model, an inferred one
  # some catalog provider must. Facts are `ModelCatalog.entry_for/2`'s (a
  # shipped id, or a newer version of one, as the vendor-listed pickers offer),
  # never a running engine's list, so the row says the same with or without one.
  defp validate_routing_models(entries) do
    Enum.reduce_while(entries, :ok, fn {label, override}, :ok ->
      case validate_routing_model(override) do
        :ok -> {:cont, :ok}
        {:error, detail} -> {:halt, {:error, "[fermix_core.routing] #{label} #{detail}"}}
      end
    end)
  end

  defp validate_routing_model(%{model: nil}), do: :ok

  defp validate_routing_model(%{provider: provider, model: model})
       when is_atom(provider) and not is_nil(provider) and is_binary(model) do
    cond do
      ModelCatalog.entry_for(provider, model) != nil ->
        :ok

      # A provider that ships no catalog (OpenAI Codex lists the signed-in
      # account's models live) has nothing to check a slug against here.
      ModelCatalog.models_for(provider) == [] ->
        :ok

      true ->
        {:error, "= #{inspect(model)} is not a model offered by provider #{inspect(provider)}"}
    end
  end

  defp validate_routing_model(%{provider: nil, model: model}) when is_binary(model) do
    if Enum.any?(ModelCatalog.providers(), &ModelCatalog.entry_for(&1, model)) do
      :ok
    else
      {:error,
       "= #{inspect(model)} is not a known model for any provider " <>
         "(stale or typo'd — e.g. left over after a primary switch)"}
    end
  end

  defp describe_override(%{provider: nil, model: nil, reasoning_effort: nil}), do: "inherits main"

  defp describe_override(override) do
    [
      override.provider && "provider=#{override.provider}",
      override.model && "model=#{override.model}",
      override.reasoning_effort && "effort=#{override.reasoning_effort}"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
  end

  defp ok(name, detail), do: %{name: name, status: :ok, detail: detail}
  defp warn(name, detail), do: %{name: name, status: :warn, detail: detail}
  defp fail(name, detail), do: %{name: name, status: :fail, detail: detail}

  # A check the distribution does not have. Distinct from `ok` (nothing was
  # verified) and from `warn` (there is nothing to act on).
  defp not_applicable(name, detail),
    do: %{name: name, status: :not_applicable, detail: detail}

  defp app_engine?(opts), do: Keyword.get(opts, :build_info, BuildInfo).app_engine?()

  # A Burrito binary (the formula's, or a Linux package's), as `Service` asks it.
  defp standalone?(opts),
    do: Keyword.get(opts, :standalone?, &Burrito.Util.running_standalone?/0).()

  defp packaged?(opts), do: Keyword.get(opts, :build_info, BuildInfo).linux_package?()
end
