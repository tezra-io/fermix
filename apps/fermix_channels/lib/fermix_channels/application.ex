defmodule FermixChannels.Application do
  @moduledoc false

  use Application

  alias FermixChannels.BrowserHost
  alias FermixChannels.Channels.Telegram
  alias FermixChannels.Channels.WhatsApp
  alias FermixChannels.Companion
  alias FermixChannels.Desktop.DeviceSupervisor
  alias FermixChannels.Desktop.Relay
  alias FermixChannels.Desktop.Relay.Media, as: RelayMedia
  alias FermixChannels.Gateway.AlbumBuffer
  alias FermixChannels.Gateway.ChannelRegistry
  alias FermixChannels.LinkPreviews
  alias FermixChannels.Mobile.MediaStore
  alias FermixChannels.Mobile.Served
  alias FermixChannels.Mobile.Supervisor, as: MobileSupervisor
  alias FermixCore.Application, as: CoreApplication
  alias FermixCore.EngineStop
  alias FermixCore.Home.DesktopLink
  alias FermixCore.Home.Role
  alias FermixCore.Readiness
  alias FermixCore.Setup.ConfigStore

  require Logger

  @compiled_env Mix.env()
  @held_key {__MODULE__, :held_at_boot}
  @started_key {__MODULE__, :started}

  # An orderly stop stops this application before the core it needs, and
  # with it the backend a phone call's turns run on, so the call in progress
  # and the coding turns are ended here first (`FermixCore.EngineStop`, which
  # finds nothing left when the web application ended them already).
  @impl true
  def prep_stop(state) do
    :ok = EngineStop.prepare()
    state
  end

  @impl true
  def start(_type, _args) do
    role = Role.current()
    readiness = Readiness.report(role: role)
    log_refusals(readiness, role)

    # Fail fast on a misconfigured command list: a duplicate name/alias would
    # silently shadow a command via the registry's first-match lookup.
    FermixChannels.Gateway.Commands.Registry.validate!()

    # The gateway owns the turn queue; core introspection reads its status
    # through this runtime-registered provider (no compile-time core→channels
    # dependency). Registered here so the provider is present iff the queue runs.
    Application.put_env(:fermix_core, :queue_status_provider, FermixChannels.Gateway.Queue)

    # Core tells the Mac of every committed change to the owner's lists through
    # this notifier (M85 §07), with no compile-time core→channels dependency.
    Application.put_env(
      :fermix_core,
      :checklists_notifier,
      FermixChannels.Companion.ChecklistNotifier
    )

    # Core's daemon control socket must not compile-depend on channels. Register
    # the mobile management facade only while this application is running; CLI
    # pair/devices requests resolve it dynamically through the daemon.
    Application.put_env(
      :fermix_core,
      :mobile_management_provider,
      FermixChannels.Mobile.Management
    )

    # The `accessories.*` methods (M91 E3) call the accessory link the same
    # way, by name, through the provider registered here.
    Application.put_env(
      :fermix_core,
      :accessories_management_provider,
      FermixChannels.Accessories.Management
    )

    # `/health` reports the Telegram poller's degraded posture. Core must not
    # compile-depend on channels, so the poller registers itself here; the
    # provider is present iff this application runs.
    Application.put_env(
      :fermix_core,
      :telegram_poll_health_provider,
      FermixChannels.Channels.Telegram.Poller
    )

    # Slack's Socket Mode connection reports its posture the same way (M75).
    Application.put_env(
      :fermix_core,
      :slack_socket_health_provider,
      FermixChannels.Channels.Slack.SocketMode
    )

    # iMessage a Mac carries for a server (M97 §6.4) reports its posture the
    # same way: away while that Mac is asleep; nothing on a Mac of its own.
    Application.put_env(
      :fermix_core,
      :imessage_health_provider,
      FermixChannels.Channels.IMessage.ComputerHelper
    )

    # The Live voice engine delegates every task back to a Core turn through
    # this bridge (M41 §6). Core owns the behaviour and resolves an
    # implementation; it must not compile-depend on channels, so the bridge
    # registers itself here and is present iff this application runs.
    Application.put_env(:fermix_core, :voice_bridge, FermixChannels.Voice.Bridge)

    # A mandate proposal (M60 §10.9) goes to the owner's DM through the
    # gateway's approval delivery. Core must not compile-depend on channels, so
    # the sender registers itself here and is present iff this application runs;
    # without it a proposal cannot reach the owner and is refused.
    Application.put_env(
      :fermix_core,
      :cue_proposal_sender,
      FermixChannels.Gateway.OwnerInboxApproval
    )

    # A watcher's card (a follow-up waiting to run, or an automatic
    # follow-up's approval prompt) goes the way a proposal goes, through this
    # sender beside it, registered here for the same reason.
    Application.put_env(
      :fermix_core,
      :cue_follow_up_sender,
      FermixChannels.Gateway.OwnerInboxApproval
    )

    # A heal's proposal waiting on its card in the Fermix app is resolved
    # there when it ends by any road (M106 §8): core tells this listener,
    # registered here for the same reason, and with none tells nobody.
    Application.put_env(
      :fermix_core,
      :app_approval_listener,
      FermixChannels.Companion.Approvals
    )

    # Every waiting proposal is offered to the Mac app's chat, and its end told
    # there (M60 app surface §3.7): core announces through this listener, which
    # registers itself here for the same reason.
    Application.put_env(
      :fermix_core,
      :cue_proposal_listener,
      FermixChannels.Companion.Proposals
    )

    # Core's restart state asks which transports wait for a restart: a boot
    # whose setup was not finished registers none, and finishing setup changes
    # no setting core could compare (`waiting_for_restart/1`). Registered here
    # for the same reason, so it is present iff this application runs.
    Application.put_env(:fermix_core, :transport_restart_provider, __MODULE__)

    plan = boot_plan(readiness, request_boot_epoch(), role, CoreApplication.daemon_boot?())

    # What this boot holds is decided here, once, and read from this record
    # rather than from the supervisor, which a read must never wait on.
    :persistent_term.put(@held_key, plan.held)

    opts = [strategy: :one_for_one, name: FermixChannels.Supervisor]

    with {:ok, _pid} = started <- Supervisor.start_link(plan.children, opts) do
      :persistent_term.put(@started_key, true)
      started
    end
  end

  @doc """
  Whether this engine's channels tree has started: false until every child
  of its boot has started, and in a process whose channels never start (a
  verb with no engine tree). The home's link (`FermixChannels.Home.Link`)
  reads it to tell a computer list asked for at boot, before the tree that
  holds it is up, from one whose rail stopped (M97 F9). Read from this record
  rather than from the supervisor, which a child starting under it must
  never wait on.
  """
  @spec started?() :: boolean()
  def started?, do: :persistent_term.get(@started_key, false)

  @doc """
  Says, at boot, which transports this boot refuses and why (an ingress with
  no owner, a helper not on disk). Only the primary starts transports
  (`FermixCore.Home.Role.children/2`), so only the primary says which it
  refuses: a computer that joined a home, whose readiness judges no channel,
  says none (M97 F8). `opts` go to `log_missing_helpers/2`.
  """
  @spec log_refusals(Readiness.report(), Role.role(), keyword()) :: :ok
  def log_refusals(readiness, role, opts \\ [])

  def log_refusals(readiness, :primary, opts) when is_map(readiness) and is_list(opts) do
    :ok = log_missing_ingress_authorization(readiness)
    log_missing_helpers(readiness, opts)
  end

  def log_refusals(readiness, role, opts)
      when is_map(readiness) and role in [:device, :candidate] and is_list(opts),
      do: :ok

  @doc """
  What a boot with this readiness starts and holds in the engine `role`, under
  one request epoch: its children, and the transports it holds for setup
  (`held_by/2`). A device leaves out every primary-only child
  (`FermixCore.Home.Role.children/2`), so it starts no transport and holds
  none: no restart would start one. Its companion socket never serves its own
  home, whose database it does not open: it is carried to the primary where
  the home holds its desktop link (`FermixCore.Home.DesktopLink.linked?/2`,
  M75 §6), and says why it is not where there is none
  (`Companion.Supervisor`'s `:serves`).

  Only the home's daemon (`daemon?`, `FermixCore.Application.daemon_boot?/0`,
  the question core's tree asks) serves a socket, starts a transport or a
  link to another computer, holds the enrollment window and runs a boot
  sweep. Any other boot (a source run, `mix test`) starts the rest, the same
  children in the same order, and holds no transport for setup, so it never
  waits for a restart: none of its restarts would start one.
  """
  @spec boot_plan(Readiness.report(), String.t(), Role.role(), boolean()) :: %{
          held: [module()],
          children: [Role.child()]
        }
  def boot_plan(readiness, request_boot_epoch, role, daemon?)
      when is_map(readiness) and is_binary(request_boot_epoch) and
             role in [:primary, :device, :candidate] and is_boolean(daemon?) do
    serves = serves(role, ConfigStore.fermix_home())

    %{
      held: Role.children(held(daemon?, readiness, request_boot_epoch), role),
      children: Role.children(children(readiness, request_boot_epoch, serves, daemon?), role)
    }
  end

  defp held(true, readiness, request_boot_epoch), do: held_by(readiness, request_boot_epoch)
  defp held(false, _readiness, _request_boot_epoch), do: []

  # Whose home the companion socket serves, decided once per boot, as the
  # daemon decides its management forwarding. A candidate starts no socket.
  defp serves(:primary, _home), do: :home

  defp serves(role, home) do
    if DesktopLink.linked?(%{role: role, primary: nil}, home),
      do: {:server, relay: Relay, staging: RelayMedia.staging_dir(home)},
      else: :none
  end

  defp code_dispatch(true), do: [Companion.CodeDispatcher]
  defp code_dispatch(false), do: []

  defp children(readiness, request_boot_epoch, serves, daemon?) do
    [
      # The Queue and the Task.Supervisor its turns run under, :one_for_all.
      FermixChannels.Gateway.QueueSupervisor,
      # After the queue, deliberately: the bridge ingests through it, so a
      # delegation accepted before the queue is up has nowhere to run.
      FermixChannels.Voice.Supervisor
    ] ++
      timeline_media() ++
      links(daemon?) ++
      [
        # Brings the device transport to whom the home serves when asked, and
        # starts nothing itself: where no transport runs it answers so.
        FermixChannels.Mobile.Served
      ] ++
      enrollment_window(daemon?) ++
      [
        # The companion chat socket, after the queue for the same reason. Its
        # registry is always present, the owner of its turns' settlement
        # starts in every build but a test's (the phone's requests settle
        # there too), and the socket runs whenever the daemon does.
        {Companion.Supervisor,
         serve?: daemon?,
         settle?: settles?(),
         boot_epoch: request_boot_epoch,
         serves: serves,
         approvals_durable: approvals_durable(settles?())},
        # The Fermix app's browser host socket; it runs whenever the daemon does.
        {BrowserHost.Supervisor, serve?: daemon?},
        FermixChannels.Gateway.BackgroundSupervisor,
        FermixChannels.Gateway.Commands.Sandbox.Confirmations,
        FermixChannels.Gateway.Commands.Soul.Confirmations,
        FermixChannels.Gateway.Idempotency
      ] ++
      album_buffers() ++
      accessories(daemon?) ++
      transports(daemon?, readiness, request_boot_epoch) ++
      code_dispatch(daemon?) ++ call_row_sweep(daemon?) ++ approval_backfill(daemon?)
  end

  # What carries the home to and from another computer, before the companion
  # socket that tunnels through it: a device's link to its primary (M75 §6;
  # the primary starts none); a Mac's Messages, carried for its server (M97
  # §6.4: device-only, and it starts only on a linked Mac with the helper
  # installed); a candidate's enrollment and the move it waits for (M75 §7;
  # only a candidate starts it, and it starts little else). Each dials,
  # listens or runs a helper for the home, so only its daemon starts them.
  defp links(true),
    do: [
      DeviceSupervisor,
      FermixChannels.Channels.IMessage.Bridge,
      FermixChannels.Home.CandidateSupervisor
    ]

  defp links(false), do: []

  # The primary's enrollment window (only the primary starts it), after the
  # process that aligns the device transport to it (`Mobile.Served`). Its
  # start drops an expired window's secret from the home's file or arms the
  # window's expiry, and tells the transport, so only the daemon starts it.
  defp enrollment_window(true), do: [FermixChannels.Home.Enrollment]
  defp enrollment_window(false), do: []

  # The accessories subtree (M91): registered for the whole boot, on or off,
  # so its setting is live, and needing no finished setup, since an attached
  # accessory is told voice is not ready rather than held. A primary's alone
  # (`Role`), and it starts only on a Mac. It opens this computer's accessory
  # ports, so only the home's daemon registers it: a test tree, which is no
  # daemon's, never does, and a suite run against a home with accessories on
  # opens no port.
  defp accessories(true), do: [FermixChannels.Accessories.Supervisor.boot_child()]
  defp accessories(false), do: []

  # Every transport this readiness starts (a poller, a socket, the phone's
  # subtree): only the home's daemon runs one.
  defp transports(true, readiness, request_boot_epoch),
    do: transport_children(readiness, request_boot_epoch)

  defp transports(false, _readiness, _request_boot_epoch), do: []

  # The timeline's media store and the bounded supervisor its rows' link
  # previews resolve under (M72): the phone and the Mac share both, so they run
  # whether or not a phone is paired, before the companion socket that grants
  # the store's files and previews its replies. A test tree starts the ones it
  # needs under its own names.
  defp timeline_media do
    if @compiled_env == :test,
      do: [],
      else: [MediaStore.boot_child(), LinkPreviews.supervisor_spec()]
  end

  # The chat rows Live calls still owe after a restart (M56 §4.2), written
  # last, once the companion channel that writes them and the phones' channel
  # that hears them are up. It settles what an ended engine left, so only the
  # home's daemon runs it; a test tree runs the pass each test drives.
  defp call_row_sweep(true), do: [FermixChannels.Voice.CallRowSweep]
  defp call_row_sweep(false), do: []

  # The card an answer given before rows kept one answered, on the home's
  # timeline: the daemon's to write, as every other row there is.
  defp approval_backfill(true), do: [Companion.ApprovalBackfill]
  defp approval_backfill(false), do: []

  # One non-blocking album buffer per channel that delivers a multi-image album
  # as separate inbound messages (Telegram media groups across poll cycles;
  # WhatsApp per-image webhooks with no media_group_id). Coalesced into one turn.
  # Distinct child ids let two instances of the same module run side by side.
  defp album_buffers do
    [
      Supervisor.child_spec(
        {AlbumBuffer,
         channel: Telegram, config_key: :telegram, name: AlbumBuffer.name_for(Telegram)},
        id: {AlbumBuffer, Telegram}
      ),
      Supervisor.child_spec(
        {AlbumBuffer,
         channel: WhatsApp,
         config_key: :whatsapp,
         idempotency_key: :whatsapp,
         name: AlbumBuffer.name_for(WhatsApp)},
        id: {AlbumBuffer, WhatsApp}
      )
    ]
  end

  @doc """
  The transports a boot with this readiness holds, by child id: those a boot
  whose setup was finished registers and this one does not. Empty once setup is
  finished. This boot's answer is recorded at boot (`held_at_boot/0`).
  """
  @spec held_by(Readiness.report(), String.t()) :: [module()]
  def held_by(readiness, request_boot_epoch) when is_map(readiness),
    do:
      ids(transport_children(%{status: :ready}, request_boot_epoch)) --
        ids(transport_children(readiness, request_boot_epoch))

  @doc """
  The transports this boot held because setup was not finished, as recorded at
  boot. Empty where setup was finished at boot, and before this application
  starts.
  """
  @spec held_at_boot() :: [module()]
  def held_at_boot, do: :persistent_term.get(@held_key, [])

  @doc """
  The transports this boot held that the next boot would start: setup is
  finished now, each is still set to start, and the device transport serves
  someone (its subtree is registered served or not, so a held one that serves
  nobody would start nothing; `Mobile.Served.anyone?/2`). Read by core's
  restart state through `:transport_restart_provider`, so finishing setup
  asks for the restart that starts them. Readiness is read only when this
  boot held something. `:held`, `:readiness` and `:anyone_served` replace the
  three reads in a test.
  """
  @spec waiting_for_restart(keyword()) :: [module()]
  def waiting_for_restart(opts \\ []) when is_list(opts) do
    case Keyword.get_lazy(opts, :held, &held_at_boot/0) do
      [] -> []
      held -> Enum.filter(held, &starts_at_next_boot?(&1, next_boot_ids(opts), opts))
    end
  end

  # What a boot with readiness as it stands now would register. The phone's
  # id is the registry's here as at boot: a held list never names it in a test
  # tree, which registers no phone (`phone_child/1`).
  defp next_boot_ids(opts) do
    opts
    |> Keyword.get(:readiness, &Readiness.report/0)
    |> then(& &1.())
    |> ChannelRegistry.transport_children()
    |> ids()
  end

  defp starts_at_next_boot?(MobileSupervisor, next_ids, opts),
    do: MobileSupervisor in next_ids and Keyword.get(opts, :anyone_served, &anyone_served?/0).()

  defp starts_at_next_boot?(transport, next_ids, _opts), do: transport in next_ids

  defp anyone_served?, do: Served.anyone?(ConfigStore.fermix_home())

  defp ids(children), do: Enum.map(children, &Supervisor.child_spec(&1, []).id)

  defp transport_children(readiness, request_boot_epoch) do
    readiness
    |> ChannelRegistry.transport_children()
    |> Enum.flat_map(fn
      {FermixChannels.Mobile.Supervisor, []} -> phone_child(request_boot_epoch)
      child -> [child]
    end)
  end

  # Registered whomever it serves, with the boot's epoch, so its switches are
  # live. A test tree never registers it, as it never registered it while the
  # switch was boot-bound and off there: a settings write in a test must not
  # start a phone listener or record a refusal under the operator's home.
  defp phone_child(request_boot_epoch) do
    if @compiled_env == :test,
      do: [],
      else: [FermixChannels.Mobile.Supervisor.boot_child(request_boot_epoch)]
  end

  # One epoch per boot for every transport's request coordinator: a request
  # running under it is this boot's and is never started twice, and one
  # running under any other epoch was left by an earlier boot.
  defp request_boot_epoch do
    32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
  end

  # A heal's proposals and the skill proposals waiting in the app are offered
  # again after every hello from their records (M106 §8) on every real boot; a
  # test tree offers what each test gives its own store.
  defp approvals_durable(true), do: &Companion.Approvals.waiting_cards/1
  defp approvals_durable(false), do: nil

  # Every build but a test's starts the owner of the companion and phone
  # turns' settlement, which ends the turns handed to it. A boot that is not
  # the daemon's runs neither transport, so its owner is handed none; a test
  # tree starts the settlement each test drives.
  defp settles?, do: @compiled_env != :test

  @doc false
  @spec log_missing_ingress_authorization(Readiness.report()) :: :ok
  def log_missing_ingress_authorization(%{status: :ready}) do
    Enum.each(ChannelRegistry.missing_ingress_authorizations(), &log_channel_refusal/1)
    :ok
  end

  def log_missing_ingress_authorization(_readiness_report), do: :ok

  defp log_channel_refusal(channel) do
    Logger.error(
      "#{channel} ingress is enabled but no owner_user_id or allowed_*_ids list is set. " <>
        "Refusing to start the #{channel} adapter. Run /whoami from that channel and set " <>
        "fermix_channels.#{channel}.owner_user_id, then restart the daemon."
    )
  end

  # An enabled channel whose helper is not on disk (MILESTONE_54 §14) boots
  # without its transport and says so; `macos?:` injects the host (tests).
  @doc false
  @spec log_missing_helpers(Readiness.report(), keyword()) :: :ok
  def log_missing_helpers(readiness, opts \\ [])

  def log_missing_helpers(%{status: :ready}, opts) when is_list(opts) do
    Enum.each(ChannelRegistry.missing_helpers(opts), &log_helper_refusal/1)
    :ok
  end

  def log_missing_helpers(_readiness_report, opts) when is_list(opts), do: :ok

  defp log_helper_refusal(channel) do
    Logger.warning(
      "#{channel} is enabled but the helper it needs is not installed. Not starting the " <>
        "#{channel} channel. Turn #{channel} on in Channels settings to install it, then restart."
    )
  end
end
