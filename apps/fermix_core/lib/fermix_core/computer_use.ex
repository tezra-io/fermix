defmodule FermixCore.ComputerUse do
  @moduledoc """
  Top-level entry points for the computer-use subsystem (GUI control of the host
  desktop — docs/design/COMPUTER_USE_V2.md).

  `ready?/0` is the single gate that decides whether the session supervisor boots
  and whether the `computer_use` tool is registered for the model: the feature must
  be enabled AND the OS-driver sidecar binary installed (downloaded via the `compux`
  library — see `SidecarInstaller`). It is false by default (the feature is off), so
  nothing boots and the tool is never advertised until an operator turns it on AND
  the sidecar is installed — wiring the subsystem in activates nothing on its own.

  OS-permission state is deliberately NOT part of this gate (see `ready?/0`).
  """

  alias FermixCore.Computers.Switches
  alias FermixCore.ComputerUse.Config
  alias FermixCore.ComputerUse.Grant
  alias FermixCore.ComputerUse.PortDriver
  alias FermixCore.ComputerUse.SessionManager
  alias FermixCore.ComputerUse.SidecarInstaller
  alias FermixCore.Home.Role

  require Logger

  # The bound on the one-shot sidecar ensure below. Nothing waits for it, so it
  # leaves a slow line the time to finish; past it the download is killed and
  # what needs the sidecar stays off (fail-closed) until the next boot.
  @sidecar_ensure_timeout_ms 600_000

  @doc """
  Whether computer use is switched on here, the one answer the helper's fetch,
  its permissions and the setup state share. On a linked computer (the device
  role) only its server uses the screen, so that is the switch that lets it
  (`Computers.Switches`); its own setting is kept, unread, for a move back. On
  any other engine it is that setting, `[fermix_core.computer_use] enabled`.

  Seam: `:role`, which a verb that boots no engine also names from its home
  (`Home.Role.configured/1`).
  """
  @spec enabled?(keyword()) :: boolean()
  def enabled?(opts \\ []) when is_list(opts) do
    case Keyword.get_lazy(opts, :role, &booted_role/0) do
      :device -> Switches.on?(Switches.current(), :computer_use)
      _own_screen -> Config.enabled?()
    end
  end

  defp booted_role do
    case Role.booted() do
      %{role: role} -> role
      nil -> nil
    end
  end

  @doc """
  Ensure the compux OS-driver sidecar matching the COMPILED-IN version is
  installed, so a daemon that just upgraded (new compux ref -> new sidecar
  version) downloads the matching sidecar at boot instead of silently losing the
  features that need it until the operator re-runs setup. The one binary is
  shared by computer-use AND computer-history, so `:wanted?` decides whether the
  sidecar is needed at all (default: computer-use enabled); the boot caller
  (`ComputerUse.HelperFetch`) ORs in computer-history so either feature triggers
  the download.

  Answers `:unwanted` or `:present` at once with NO network when the sidecar is
  not wanted or is already installed. Otherwise it downloads once, BOUNDED by
  `:timeout_ms` and FAIL-SOFT, and answers `:installed`, or `:failed` for a
  slow, failed, or crashing download, which is logged and leaves the dependent
  features off (the existing fail-closed state, retried on the next boot or via
  the setup card). `:installer` (default `SidecarInstaller`) is injectable for
  tests.
  """
  @spec ensure_sidecar_installed(keyword()) :: :unwanted | :present | :installed | :failed
  def ensure_sidecar_installed(opts \\ []) when is_list(opts) do
    installer = Keyword.get(opts, :installer, SidecarInstaller)
    timeout = Keyword.get(opts, :timeout_ms, @sidecar_ensure_timeout_ms)
    wanted? = Keyword.get_lazy(opts, :wanted?, fn -> Config.current().enabled? end)

    cond do
      not wanted? -> :unwanted
      installer.installed?() -> :present
      true -> download_sidecar(installer, timeout)
    end
  end

  defp download_sidecar(installer, timeout) do
    task = Task.async(fn -> safe_install(installer) end)
    result = Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill)
    :ok = log_ensure_result(result)
    if match?({:ok, {:ok, _path}}, result), do: :installed, else: :failed
  end

  # The task body must never raise: `Task.async` links to its caller, so an
  # install exception here would otherwise end it with no word of why.
  defp safe_install(installer) do
    installer.install()
  rescue
    error -> {:error, {:exception, Exception.message(error)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp log_ensure_result({:ok, {:ok, path}}),
    do: Logger.info("compux sidecar ensured at boot (#{path})")

  defp log_ensure_result({:ok, {:error, reason}}),
    do:
      Logger.warning(
        "compux sidecar ensure failed at boot (#{inspect(reason)}); " <>
          "features needing it stay off until the next boot or re-enable"
      )

  defp log_ensure_result({:exit, reason}),
    do:
      Logger.warning(
        "compux sidecar ensure crashed at boot (#{inspect(reason)}); features needing it stay off"
      )

  defp log_ensure_result(nil),
    do: Logger.warning("compux sidecar ensure timed out at boot; features needing it stay off")

  # Catch-all so an unexpected install return is logged too, never raised.
  defp log_ensure_result(other),
    do:
      Logger.warning(
        "compux sidecar ensure returned an unexpected result at boot " <>
          "(#{inspect(other)}); features needing it stay off"
      )

  @doc """
  Pause the computer-use session for a conversation `context` (the `/pause` command):
  the human is reclaiming the machine. The session, its sidecar, and the task stay
  ALIVE and resumable — this installs a barrier in the helper and flips the session's
  guard so it refuses actions until `resume/1` (contrast the interactive `/stop`,
  which tears the session down). A safe no-op when computer-use isn't running.

  The verdict is the helper's acknowledgement: `:paused`, `:paused_in_flight` when one
  action is already under way and will finish, `:unconfirmed` when the barrier could
  not be proven installed (the session is reset), or `:no_session`.
  """
  @spec pause(map()) :: SessionManager.verdict()
  def pause(context) when is_map(context), do: SessionManager.pause(context)

  @doc """
  Resume a paused computer-use session (`/resume`). `:resumed`, `:unconfirmed` when
  lifting the barrier was not acknowledged (the session is reset), or `:no_session`.
  """
  @spec resume(map()) :: SessionManager.verdict()
  def resume(context) when is_map(context), do: SessionManager.resume(context)

  @doc """
  Actively PROMPT for the macOS Screen Recording + Accessibility grants and report the
  resulting state. Registers the sidecar bundle with LaunchServices, then raises the OS
  dialogs (see `Grant`). Called from the setup card / `fermix doctor` at enable time so
  permissions register up front rather than on the model's first screenshot. A no-op
  prompt off macOS. Returns `{:error, reason}` if the sidecar is unavailable.
  """
  @spec request_permissions() :: {:ok, Grant.result()} | {:error, term()}
  def request_permissions, do: Grant.request()

  @doc """
  Whether computer-use can actually run: enabled and the sidecar binary installed
  (existing + executable, resolved through the plugin store). Drives the supervisor
  and tool registration.

  OS-permission state is deliberately NOT part of this gate. It is surfaced as an
  operator-facing diagnostic instead (`ComputerUse.Probe`, shown in `fermix doctor`
  and the setup card) for two reasons: probing requires spawning the sidecar — too
  heavy for this hot path — and a read-only `screenshot` works without the
  Accessibility grant, so a missing grant must INFORM the operator, not silently
  hide the tool. See docs/design/COMPUTER_USE_V2.md, Phase A.
  """
  @spec ready?() :: boolean()
  def ready? do
    Config.current().enabled? and SidecarInstaller.installed?()
  end

  @doc """
  Whether this engine may drive a computer's screen (M97 §6.4): it is the
  primary, so a computer of the home may offer its screen even when this host
  has none. Whether one does is a turn's question
  (`ComputerUse.Reach.reachable?/1`); this is the boot's, for the tool's
  registration and the session tree. Seam: `:role`.
  """
  @spec drives_computers?(keyword()) :: boolean()
  def drives_computers?(opts \\ []) when is_list(opts),
    do: Keyword.get_lazy(opts, :role, &Role.current/0) == :primary

  @doc """
  Whether this engine's own screen can be driven by its server now (M97 §6.4):
  a linked computer (the device role) with the helper installed. Its switch is
  read at each request, so it can be turned on without a restart. Seams:
  `:role`, `:installed?`.
  """
  @spec driven?(keyword()) :: boolean()
  def driven?(opts \\ []) when is_list(opts) do
    Keyword.get_lazy(opts, :role, &Role.current/0) == :device and
      Keyword.get_lazy(opts, :installed?, &SidecarInstaller.installed?/0)
  end

  @doc """
  The production OS-driver spec — `{PortDriver, binary_path: path}` — resolved
  from the installed sidecar, or `{:error, {:sidecar_unavailable, reason}}`.

  One resolver for every driver owner: the per-conversation `SessionManager` and
  the realtime `ScreenFeed`'s dedicated capture port both start their OWN driver
  instance (separate Ports, one purpose each) but must resolve the SAME installed
  binary the same way, including the fail-closed shape when it is missing.
  """
  @spec driver_spec() :: {:ok, {module(), keyword()}} | {:error, term()}
  def driver_spec do
    case SidecarInstaller.binary_path() do
      {:ok, path} -> {:ok, {PortDriver, [binary_path: path]}}
      {:error, reason} -> {:error, {:sidecar_unavailable, reason}}
    end
  end
end
