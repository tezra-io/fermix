defmodule Fermix.CLI.Daemon do
  @moduledoc """
  Control-socket listener for `fermix status` and `fermix stop`.

  Listens on a Unix domain socket at `~/.fermix/daemon.sock` (user
  scope) or `/var/run/fermix.sock` (system scope) and serves a tiny
  4-byte-length-prefixed JSON request/response protocol in two versions.
  Management v1 (`FermixCore.Management.Protocol`) answers `hello`,
  `overview.get`, `doctor.*`, `logs.query`, `lifecycle.*`, and
  `diagnostics.build`. The historical unversioned protocol answers the
  remaining introspection verbs plus:

      {"method":"shutdown"}  -> {"status":"shutting_down"}  then :init.stop()

  and the two a sibling CLI VM sends after changing state on disk:
  `plugins_apply` (re-read the config) and `auth_forget` (let go of the tokens
  of a profile the CLI just signed out of). `home_link` answers this engine's
  own view of its link to an Always On server (`home.status`'s `primary`, its
  path included) for Doctor's `server link` row: unlike `home.status`, which a
  linked desktop composes with the server's own part, it asks the server
  nothing.

  `status` and `overview` were unversioned methods until `fermix status` moved
  onto `hello` plus `overview.get`; they were deleted rather than kept, so one
  answer never has two live paths.

  Mobile pairing and device-management methods are routed through an injected
  channels-side provider so this core application never compile-depends on
  `fermix_channels`.

  After a move (M75 §6, B12) a desktop's engine runs in the device role and
  its app keeps speaking this socket. When the boot found the desktop link
  (`FermixCore.Home.Link.forwarding/0`, decided once), a request that
  passed this socket's own owner placement is answered here when it is
  device-class (`FermixCore.Management.Placement`) and sent to the primary
  through `FermixCore.Home.Link` when it is primary-class; no request takes
  both paths. A device with no link refuses a method whose state is the
  primary's database (`Placement.database_family?/1`) as retired. The server's
  Always On steps (`Placement.rail_only?/1`) are
  refused here by name in every role: a linked desktop's own `home.act`
  sends them over the link, and keeps a move back's start in its record itself.
  A composed request (`home.status`, `settings.sections`, `job.list`) is
  answered here, and the router asks the primary for its part through the
  same link (`:primary_forward`). On the primary, `serve_forwarded/3` answers a
  request a desktop forwarded exactly as this socket would, with the router's
  options and the actor `{:desktop, device_id}`, refusing a device-class one.

  Started only inside `fermix run` (the supervision tree branches on
  `:fermix_core, :daemon_socket_enabled`). Stale sockets from prior
  crashes are removed on boot; double-binding fails fast on
  EADDRINUSE rather than silently overwriting. The lock beside the socket
  (`Fermix.CLI.Daemon.Lock`), which a client asks when the socket turns it
  away, is the engine's, not this process's: a daemon boot takes it before it
  reads or writes anything else in the home and before any child starts, and
  holds it until the application stops (`FermixCore.Application`). A second
  daemon that finds it held starts nothing, this process included, so it
  never removes the socket of one too busy to accept. Both name the path
  `default_socket_path/0` gives.
  """

  use GenServer

  alias FermixCore.Agents.MainAgent
  alias FermixCore.Agents.SkillRegistry
  alias FermixCore.Auth.TokenSupervisor
  alias FermixCore.BuildInfo
  alias FermixCore.Capabilities.MCP.RuntimeStatus, as: McpRuntimeStatus
  alias FermixCore.Health
  alias FermixCore.Home.Link, as: HomeLink
  alias FermixCore.Home.Role
  alias FermixCore.Introspection.Agents
  alias FermixCore.Introspection.Capabilities
  alias FermixCore.Introspection.Wire
  alias FermixCore.Management.Accessories, as: ManagementAccessories
  alias FermixCore.Management.ComputerSettings
  alias FermixCore.Management.Cues, as: ManagementCues
  alias FermixCore.Management.HarnessUpdate
  alias FermixCore.Management.Home, as: ManagementHome
  alias FermixCore.Management.HomeMove, as: ManagementHomeMove
  alias FermixCore.Management.HomeSummary
  alias FermixCore.Management.Lifecycle
  alias FermixCore.Management.Mobile, as: ManagementMobile
  alias FermixCore.Management.Placement
  alias FermixCore.Management.Protocol, as: ManagementProtocol
  alias FermixCore.Management.Router, as: ManagementRouter
  alias FermixCore.Management.Secrets, as: ManagementSecrets
  alias FermixCore.Management.Settings.Cues, as: SettingsCues
  alias FermixCore.Management.Text
  alias FermixCore.Observability
  alias FermixCore.Plugins.Runtime, as: PluginsRuntime
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.SocketPath
  alias FermixCore.SocketPeer
  alias FermixCore.Trace

  require Logger

  @recv_timeout_ms 5_000
  @accept_retry_ms 1_000
  # The connections the kernel queues while the acceptor is at another:
  # macOS's cap (`kern.ipc.somaxconn`). macOS refuses a connect beyond it at
  # once, and its default of 5 did so on a busy daemon.
  @listen_backlog 128
  @skill_name_pattern ~r/^[A-Za-z0-9_-]{1,64}$/
  @skill_view_max_bytes 65_536
  @mobile_pair_wait_ms 120_000
  @mobile_pair_task_timeout_ms @mobile_pair_wait_ms + 2_000
  @session_id_pattern ~r/^[A-Za-z0-9_-]{1,128}$/
  @uuid_pattern ~r/^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/
  # Upper bound on one request frame. A corrupt or version-skewed header
  # (e.g. an old line-framed client's JSON read as a ~2 GB length) fails
  # immediately with :emsgsize instead of buffering until timeout.
  @max_frame_bytes 4_194_304
  @route_failure_frames 5
  @route_failure_reason_bytes 512
  # An auth profile is a provider's fixed name or an operator-set plugin
  # profile; either is a short printable string.
  @max_profile_bytes 256
  # The owner's decisions on the phone channel, in both protocol versions:
  # opening a pairing window (its link carries the pairing secret), deciding
  # on the phone that asked, closing the window, and forgetting a device.
  @mobile_decisions_v1 ~w(mobile.pair.start mobile.pair.decide mobile.pair.cancel
                          mobile.devices.revoke)
  # The owner's decisions on an accessory (M91 §07 and the E3 review): every
  # `accessories.*` method but the status pairs, forgets, calls, sounds, moves
  # or frees the robot, so a process the daemon started never sends one. Only
  # `accessories.status` stays open.
  @accessory_reads_v1 ~w(accessories.status)
  # Every Always On step (Always On setup §6): opening a code that lets a
  # server take this home, reviewing a move (the review reads every keychain
  # secret it would carry), starting it, moving back and restoring here; and
  # replacing the recovery key (M75); and this computer joining a home or
  # leaving it (M97 §3.1, §3.3). The reads stay open.
  @home_decisions_v1 ~w(home.act home.snapshots.passphrase computer.join.start
                        computer.join.cancel computer.disconnect)
  # Opening the setup page: its session drives every decision the page offers,
  # the owner's included (Always On setup §6). `fermix setup` mints its own
  # launch token in-process and never asks here; the Mac app's agent is an
  # independent peer.
  @setup_decisions_v1 ~w(setup.session.create)
  @setup_capability "setup_session"
  @setup_owner_sentence "Only the owner can open the setup page: use the Fermix app or your " <>
                          "own terminal."
  # What Fermix on the server may use on this computer (M97 §7.2): no Always
  # On step, so a sentence of its own, under the Always On capability.
  @computer_owner_sentence "Only the person at this computer can change what Fermix on your " <>
                             "server may use on it: use the Fermix app or the setup page."
  # A machine's own settings (M97 §19.3, D28): its sandbox, browser, coding
  # agents' approval, screen, history and accessory link, the server's or
  # this computer's, and a sandbox value of either.
  @machine_owner_sentence "Only the owner can change a computer's own settings, its sandbox " <>
                            "among them: use the Fermix app or the setup page."
  @owner_decisions_v0 ~w(mobile_pair_begin mobile_pair_decide mobile_pair_cancel
                         mobile_device_revoke)
  # The cue writes that widen what reaches a task or what a task may do, the
  # two values handed out (a source's token and a webhook's address), the
  # answer to a proposal (M60 app surface §3.6) and taking back a follow-up's
  # Always allow, which is the owner's as the rest are. Reads stay open.
  @cue_decisions_v1 ~w(cues.sources.add cues.sources.update cues.sources.remove
                       cues.sources.enable cues.sources.disable cues.sources.token.new
                       cues.sources.url.get cues.mandates.add cues.mandates.update
                       cues.mandates.remove cues.mandates.enable cues.mandates.disable
                       cues.mandates.approve cues.proposals.decide
                       cues.watchers.always_allow.revoke)
  # A coding CLI's update (M127) puts another program in its place, here or on
  # the server this computer is linked to, so it is the owner's press alone.
  # The agent's shell and a coding session's own CLI are the daemon's children.
  @coding_decisions_v1 ~w(coding_agents.update)
  # A cue source's secret rides the generic secret writes, so its id, spelled
  # by the module that stores it, is what makes one of them a cue write.
  @secret_writes ~w(secret.set secret.clear)
  @cue_secret_prefix ManagementSecrets.cue_prefix()

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  The function that stops this daemon when a v0 `shutdown` is accepted.

  It is `FermixCore.Management.Lifecycle`'s stopper, the same one a committed
  `lifecycle.commit` runs — `fermix stop` and the app's drain transaction must
  not be two different ways to stop one daemon.
  """
  @spec default_stopper() :: (-> :ok)
  def default_stopper, do: Lifecycle.default_stopper()

  @doc """
  The control socket this daemon listens on when `start_link/1` names none:
  `daemon.sock` in the home `ConfigStore.fermix_home/0` names. The engine's boot
  takes the home's lock beside the same path (`FermixCore.Application`), so the
  lock and the socket can never name two places.
  """
  @spec default_socket_path() :: Path.t()
  def default_socket_path, do: Path.join(ConfigStore.fermix_home(), "daemon.sock")

  @doc """
  Answers one management request a desktop forwarded over the rail (M75 §6),
  on the primary: `frame` is the request as this socket would read it, and the
  answer is the response this socket would send. It runs in the caller with
  the options this daemon passes its router, and the actor
  `{:desktop, device_id}`. The desktop's engine placed its own caller before
  forwarding, so an owner decision is served; a device-class request (a
  `computer` or `computer.<id>` setting among them, M97 §19.3) is refused with
  `device_class_method`. `computer` is who sent it: its device id, and
  whether its `hello` said it applies §19.3's rule (`machine_settings`); a
  sandbox value from one that did not is refused (`Placement.older_computer/0`).
  """
  @spec serve_forwarded(
          binary(),
          %{device_id: String.t(), machine_settings: boolean()},
          GenServer.server()
        ) :: map()
  def serve_forwarded(frame, computer, server \\ __MODULE__)

  def serve_forwarded(frame, %{device_id: device_id, machine_settings: takes?} = computer, server)
      when is_binary(frame) and is_binary(device_id) and device_id != "" and is_boolean(takes?) do
    opts = GenServer.call(server, :management_opts)

    case ManagementProtocol.decode_request(frame) do
      {:ok, {:v1, request}} ->
        management_response(request.request_id, forwarded_result(request, computer, opts))

      {:error, {:v1, response}} ->
        response

      {:ok, {:v0, _request}} ->
        management_response(nil, {:error, :invalid_request, %{"field" => "protocol_version"}})

      {:error, :invalid_v0_request} ->
        management_response(nil, {:error, :invalid_request, %{"field" => "request"}})
    end
  end

  defp forwarded_result(request, computer, opts) do
    cond do
      not Placement.served_forwarded?(request.method, request.params) ->
        Placement.device_class_refusal(request.method)

      older_computer?(request, computer) ->
        Placement.older_computer()

      true ->
        route_management_request(
          request,
          Keyword.put(opts, :actor, {:desktop, computer.device_id})
        )
    end
  end

  # A computer without §19.3's rule answers its own sandbox itself, so a
  # sandbox value it sends was typed in its own Sandbox pane.
  defp older_computer?(request, %{machine_settings: takes?}) do
    not takes? and request.method in @secret_writes and
      Placement.server_machine_request?(request.method, request.params)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    socket_path = Keyword.get(opts, :socket_path, default_socket_path())

    case check_socket_path(socket_path) do
      :ok -> bind(socket_path, opts)
      {:error, reason} -> {:stop, reason}
    end
  end

  # Before `mkdir_p` and before bind: an over-long address fails the bind with a
  # bare `:einval`, and every client then reports the daemon as not running.
  # The pre-flight measures the path string and touches no filesystem object.
  defp check_socket_path(socket_path) do
    case SocketPath.check(socket_path) do
      :ok ->
        :ok

      {:error, {:path_too_long, bytes, limit}} ->
        Logger.error(
          "Daemon control socket refused: " <>
            SocketPath.refusal("daemon.sock", bytes, limit) <> ". Path: #{socket_path}"
        )

        {:error, {:socket_path_too_long, bytes, limit, socket_path}}
    end
  end

  # No lock is taken here: the engine takes the home's lock
  # (`Fermix.CLI.Daemon.Lock`) before its first child starts and holds it until
  # the application stops (`FermixCore.Application`), so in a daemon's tree this
  # process starts only once no other daemon holds it, however busy that one is.
  defp bind(socket_path, opts) do
    File.mkdir_p!(Path.dirname(socket_path))

    case clear_stale_socket(socket_path) do
      :ok -> do_listen(socket_path, opts)
      {:error, reason} -> {:stop, reason}
    end
  end

  defp do_listen(socket_path, opts) do
    listen_opts = [
      :binary,
      {:active, false},
      {:backlog, @listen_backlog},
      {:ifaddr, {:local, socket_path}},
      {:packet, 4},
      {:packet_size, @max_frame_bytes},
      {:reuseaddr, true}
    ]

    case :gen_tcp.listen(0, listen_opts) do
      {:ok, listen_socket} ->
        File.chmod!(socket_path, 0o600)
        Logger.info("Daemon control socket listening at #{socket_path}")

        {:ok,
         %{
           listen_socket: listen_socket,
           socket_path: socket_path,
           task_supervisor: Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor),
           plugins_runtime: Keyword.get(opts, :plugins_runtime, PluginsRuntime),
           token_supervisor: Keyword.get(opts, :token_supervisor, TokenSupervisor),
           runtime_status: Keyword.get(opts, :runtime_status, McpRuntimeStatus),
           mobile_provider: Keyword.get(opts, :mobile_provider),
           management_opts: Keyword.get(opts, :management_opts, []),
           # The process an `agent_message` sender is placed beneath, or not, and
           # the platform it is placed on (`FermixCore.SocketPeer`); a test stands
           # a different one in.
           daemon_os_pid: Keyword.get(opts, :daemon_os_pid, String.to_integer(System.pid())),
           os: Keyword.get(opts, :os, :os.type()),
           # Whether this socket answers a peer at all (`SocketPeer.admit/2`).
           peer_gate: Keyword.get(opts, :peer_gate, &SocketPeer.admit/1),
           stopper: Keyword.get(opts, :stopper, default_stopper()),
           started_at_ms: System.monotonic_time(:millisecond),
           # M75 §6: decided once, at boot (`Home.Link.forwarding/0`). A
           # device-role engine holding its desktop link forwards primary-class
           # requests (`:primary_forward`, the rail's, given the request and its
           # options); any other engine answers every one here.
           forwarding: Keyword.get_lazy(opts, :forwarding, &HomeLink.forwarding/0)
         }, {:continue, :accept}}

      {:error, reason} ->
        {:stop, {:listen_failed, reason, socket_path}}
    end
  end

  # In a daemon's tree the engine has held the home's lock since before its
  # first child started (`FermixCore.Application`), so no daemon that holds one
  # lives here, and a socket file here is one that crashed left, or one a daemon
  # from before the lock listens on, which answers. A daemon started outside
  # that tree (a test's) takes no lock at all. Either way, probe it before
  # deleting: unlinking a live socket would let us bind the same path while the
  # original daemon stays running but unreachable via status/stop.
  defp clear_stale_socket(socket_path) do
    cond do
      not File.exists?(socket_path) -> :ok
      live_daemon?(socket_path) -> {:error, {:another_daemon_running, socket_path}}
      true -> rm_stale(socket_path)
    end
  end

  defp live_daemon?(socket_path) do
    case :gen_tcp.connect(
           {:local, to_charlist(socket_path)},
           0,
           [:binary, {:active, false}, {:packet, 4}],
           500
         ) do
      {:ok, conn} ->
        _ = :gen_tcp.close(conn)
        true

      {:error, _} ->
        false
    end
  end

  defp rm_stale(socket_path) do
    case File.rm(socket_path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, {:stale_socket_unlink_failed, reason, socket_path}}
    end
  end

  # The options this daemon passes its router, for a request a desktop
  # forwarded (`serve_forwarded/3`).
  @impl true
  def handle_call(:management_opts, _from, state), do: {:reply, management_opts(state), state}

  # Connections are accepted by a linked process of the daemon's own, so the
  # daemon takes a call the moment it comes (`serve_forwarded/3` asks it for
  # its options on every forwarded request), never once an accept's wait
  # ends. The acceptor serves each connection with the state init left,
  # which nothing changes after.
  @impl true
  def handle_continue(:accept, state) do
    acceptor = spawn_link(fn -> accept_loop(state) end)
    {:noreply, Map.put(state, :acceptor, acceptor)}
  end

  # The acceptor ends once the listening socket closed, or by a crash; the
  # daemon ends with it.
  @impl true
  def handle_info({:EXIT, acceptor, reason}, %{acceptor: acceptor} = state),
    do: {:stop, reason, state}

  # The lock is not this process's to let go of: the engine holds it until the
  # application stops (`FermixCore.Application.stop/1`), after this process and
  # every other child are down, so a home whose socket is gone still reads as
  # running while any of its tree does.
  @impl true
  def terminate(_reason, %{listen_socket: socket, socket_path: path}) do
    close_result = :gen_tcp.close(socket)
    unlink_result = unlink_socket(path)
    report_cleanup(close_result, unlink_result)
  end

  defp unlink_socket(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp report_cleanup(:ok, :ok), do: :ok

  defp report_cleanup(close_result, unlink_result) do
    Logger.error(
      "Daemon socket cleanup failed: " <>
        "listener_close=#{inspect(close_result)} socket_unlink=#{inspect(unlink_result)}"
    )

    :ok
  end

  defp accept_loop(state) do
    case :gen_tcp.accept(state.listen_socket) do
      {:ok, conn} ->
        serve_admitted(state, conn)
        accept_loop(state)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        Logger.warning("Daemon accept error: #{inspect(reason)}")
        Process.sleep(@accept_retry_ms)
        accept_loop(state)
    end
  end

  # A command Fermix confines gets no answer here, whatever it asks.
  defp serve_admitted(state, conn) do
    case state.peer_gate.(conn) do
      :ok -> spawn_handler(state, conn)
      {:error, reason} -> SocketPeer.refuse(conn, state.socket_path, reason)
    end
  end

  defp spawn_handler(%{task_supervisor: sup} = state, conn) do
    case Task.Supervisor.start_child(sup, fn -> await_socket_handoff() end) do
      {:ok, pid} -> handoff_socket(conn, pid, state)
      {:error, reason} -> close_unhandled_socket(conn, reason)
    end
  end

  defp await_socket_handoff do
    receive do
      {:serve_daemon_socket, conn, state} -> handle_connection(conn, state)
      {:abort_daemon_socket, _reason} -> :ok
    after
      @recv_timeout_ms -> :ok
    end
  end

  defp handoff_socket(conn, pid, state) do
    case :gen_tcp.controlling_process(conn, pid) do
      :ok ->
        send(pid, {:serve_daemon_socket, conn, state})

      {:error, reason} ->
        send(pid, {:abort_daemon_socket, reason})
        close_unhandled_socket(conn, reason)
    end
  end

  defp close_unhandled_socket(conn, reason) do
    Logger.warning("Daemon connection handoff failed: #{inspect(reason)}")
    :gen_tcp.close(conn)
  end

  defp handle_connection(conn, state) do
    case receive_request(conn, @recv_timeout_ms) do
      {:ok, {:v0, request}} -> handle_v0_initial_request(conn, request, state)
      {:ok, {:v1, request}} -> handle_v1_request(conn, request, state)
      {:error, :invalid_v0_request} -> send_response(conn, invalid_request_reply())
      {:error, {:v1, response}} -> send_response(conn, response)
      {:error, _reason} -> :ok
    end
  after
    :gen_tcp.close(conn)
  end

  defp receive_request(conn, timeout_ms) do
    with {:ok, frame} <- :gen_tcp.recv(conn, 0, timeout_ms) do
      ManagementProtocol.decode_request(frame)
    end
  end

  # The local control socket has no per-request auth; the trust boundary is the
  # 0600 socket file under FERMIX_HOME. v0 `agent_message` remains a deliberate
  # operator action from `fermix ask` and can trigger LLM or tool work.
  defp handle_v0_initial_request(conn, request, state) do
    response = dispatch_initial_request(request, conn, state)

    case opened_pair_session(request, response) do
      {:ok, session_id} -> handle_pair_lease(conn, response, session_id, state)
      :none -> send_response(conn, response)
    end

    maybe_finalize(response, state)
  end

  # The server's Always On steps answer a desktop's forward alone (Always On
  # setup §3.5), so this socket refuses each by name before anything else.
  defp handle_v1_request(conn, request, state) do
    result =
      if Placement.rail_only?(request.method),
        do: Placement.rail_only_refusal(request.method),
        else: placed_request(request, conn, state)

    response = management_response(request.request_id, result)
    send_response(conn, response)
  end

  defp placed_request(request, conn, state) do
    family = owner_family(request.method, request.params)

    case owner_caller(family, request.method, conn, state) do
      :ok -> dispatch_management_request(request, state)
      {:error, _verdict} -> owner_decision_refusal(family)
    end
  end

  # Whose decision a v1 request is, or nil when it is nobody's. The generic
  # writes are judged by what they write, not by their method: a cue source's
  # secret and the `cues` section are cue writes, since switching
  # `cues_mandates_enabled` back on undoes the owner's stop of every mandate.
  # Every other secret and section stays open, as it was.
  defp owner_family(method, _params) when method in @mobile_decisions_v1, do: :mobile

  defp owner_family("accessories." <> _rest = method, _params)
       when method not in @accessory_reads_v1,
       do: :accessories

  defp owner_family(method, _params) when method in @home_decisions_v1, do: :home
  defp owner_family(method, _params) when method in @cue_decisions_v1, do: :cues
  defp owner_family(method, _params) when method in @setup_decisions_v1, do: :setup
  defp owner_family(method, _params) when method in @coding_decisions_v1, do: :coding

  defp owner_family(method, %{"id" => @cue_secret_prefix <> _ref}) when method in @secret_writes,
    do: :cues

  # What Fermix on the server may use on this computer (M97 §7.2) widens only
  # here, by the owner: never by a process the daemon started, the server's
  # own work run on this computer among them.
  defp owner_family("settings.apply", %{"section" => "computer"}), do: :computer

  # A machine's own settings, the server's or this computer's, and a sandbox
  # value of either (M97 §19.3, `Placement.machine_write?/2`): a process the
  # daemon started never asks this computer's engine to widen the server.
  defp owner_family(method, params) when method in ["settings.apply" | @secret_writes] do
    cond do
      Placement.machine_write?(method, params) -> :machine
      method == "settings.apply" and cue_section?(params) -> :cues
      true -> nil
    end
  end

  defp owner_family(_method, _params), do: nil

  defp cue_section?(%{"section" => section}) when is_binary(section),
    do: SettingsCues.owns?(section)

  defp cue_section?(_params), do: false

  # v0 carries the phone's decisions alone.
  defp owner_family_v0(method) when method in @owner_decisions_v0, do: :mobile
  defp owner_family_v0(_method), do: nil

  # M19 §6.2: pairing is the owner's interactive decision, never the agent's.
  # The socket's trust boundary is its 0600 file, which every process of the
  # owner's account can open, so the kernel's peer is placed (SIDE-V1): a
  # process the daemon started is the agent or a harness, and nobody watches a
  # detached one. Either is refused, as is a peer that cannot be placed.
  defp owner_caller(nil, _method, _conn, _state), do: :ok

  defp owner_caller(_family, method, conn, state),
    do: placed_owner(method, SocketPeer.classify(conn, state.daemon_os_pid, state.os))

  # The same code as a channel that cannot answer, with its own sentence: the
  # channel is fine and doctor says so, so "not running" would send the
  # operator after the wrong fault. The capability and the sentence are the
  # request's family's: the phone's own pair for its pairing methods, the
  # cues' for theirs and for a cue write that rides a generic method, for
  # Always On's and the recovery key the home's, for this computer's
  # switches the home's capability with a sentence of their own, and for a
  # coding CLI's update the update's.
  defp owner_decision_refusal(:home) do
    {:error, :unavailable,
     %{
       "capability" => ManagementHomeMove.capability(),
       "sentence" => ManagementHomeMove.owner_only_sentence()
     }}
  end

  defp owner_decision_refusal(:computer) do
    {:error, :unavailable,
     %{"capability" => ManagementHomeMove.capability(), "sentence" => @computer_owner_sentence}}
  end

  defp owner_decision_refusal(:machine),
    do:
      {:error, :unavailable, %{"capability" => "settings", "sentence" => @machine_owner_sentence}}

  defp owner_decision_refusal(:cues) do
    {:error, :unavailable,
     %{
       "capability" => ManagementCues.capability(),
       "sentence" => ManagementCues.owner_only_sentence()
     }}
  end

  defp owner_decision_refusal(:setup) do
    {:error, :unavailable,
     %{"capability" => @setup_capability, "sentence" => @setup_owner_sentence}}
  end

  defp owner_decision_refusal(:coding) do
    {:error, :unavailable,
     %{
       "capability" => HarnessUpdate.capability(),
       "sentence" => HarnessUpdate.owner_only_sentence()
     }}
  end

  defp owner_decision_refusal(:accessories) do
    {:error, :unavailable,
     %{
       "capability" => ManagementAccessories.capability(),
       "sentence" => ManagementAccessories.owner_only_sentence()
     }}
  end

  defp owner_decision_refusal(:mobile) do
    {:error, :unavailable,
     %{"capability" => "mobile", "sentence" => ManagementMobile.owner_only_sentence()}}
  end

  defp placed_owner(_method, {:ok, :independent}), do: :ok

  defp placed_owner(method, verdict) do
    Logger.warning(
      "Refused #{method}: only the owner may make this decision, " <>
        "and the caller was placed as #{inspect(verdict)}"
    )

    {:error, verdict}
  end

  # M75 §6, B12: a linked device answers a device-class request here and sends
  # a primary-class one to the primary, never both; any other engine routes
  # every request here. A composed request is answered here, and the router
  # asks the primary for its part through the same link.
  defp dispatch_management_request(request, %{forwarding: [primary_forward: forward]} = state) do
    case Placement.place(request.method, request.params) do
      :device ->
        opts = Keyword.put(management_opts(state), :primary_forward, forward)
        route_management_request(request, opts)

      :primary ->
        guarded(request.method, fn ->
          request |> forward.([]) |> server_answer(request, state)
        end)
    end
  end

  # A device with no link opens no database: a method whose state is the
  # primary's memory.db is refused as retired, before anything reads it,
  # with the sentence this computer's summary says.
  defp dispatch_management_request(request, state) do
    if device?(state) and Placement.database_family?(request.method),
      do: Placement.retired(retired_sentence(state)),
      else: route_management_request(request, management_opts(state))
  end

  # The summary's own `retired` sentence, from this home's files at the
  # request (`HomeSummary.retired_sentence/2`): the home and its reads are
  # `home.status`'s, the machine this host's.
  defp retired_sentence(state) do
    home_opts =
      state.management_opts |> Keyword.get(:operation_opts, []) |> Keyword.get(:home, [])

    home = Keyword.get_lazy(home_opts, :home, &ConfigStore.fermix_home/0)
    reads = Keyword.take(home_opts, [:unreadable_files])
    HomeSummary.retired_sentence(home, [host_os: host_os(state.os)] ++ reads)
  end

  defp host_os({:unix, :darwin}), do: :macos
  defp host_os(_os_type), do: :linux

  defp route_management_request(request, opts),
    do: guarded(request.method, fn -> ManagementRouter.route(request, opts) end)

  # What a linked computer adds to the server's answer (M97 §19): a machine
  # section's title names the server (`ComputerSettings.server_title/3`), as
  # the composed list does, and the restart state the server reports carries
  # the step that restarts it (`Placement.decorated?/1`, D28c): the record
  # this computer's summary offers, so the app presses one step everywhere.
  defp server_answer(
         {:ok, %{"id" => id, "title" => title} = view},
         %{method: "settings.get"},
         state
       )
       when is_binary(id) and is_binary(title) do
    if Placement.machine_section?(id),
      do:
        {:ok, %{view | "title" => ComputerSettings.server_title(id, title, server_name(state))}},
      else: {:ok, view}
  end

  defp server_answer({:ok, %{} = answer}, %{method: method}, state) do
    if Placement.decorated?(method),
      do: {:ok, with_restart_step(method, answer, fn -> offered_restart(state) end)},
      else: {:ok, answer}
  end

  defp server_answer(result, _request, _state), do: result

  defp with_restart_step("setup.state.get", answer, offered),
    do:
      Map.put(
        answer,
        "restart_step",
        restart_step(get_in(answer, ["restart", "required"]), offered)
      )

  defp with_restart_step("overview.get", %{"health" => %{} = health} = answer, offered) do
    step = restart_step(health["restart_required"], offered)
    %{answer | "health" => Map.put(health, "restart_step", step)}
  end

  defp with_restart_step(_method, answer, _offered), do: answer

  # The summary is read only while the server says its restart is required.
  defp restart_step(true, offered), do: offered.()
  defp restart_step(_required, _offered), do: nil

  # The `restart_server` record this computer's Always On summary offers now,
  # read from the `home.status` it composes as the apps draw it, or nil where
  # it offers none: a server whose own home.status says no restart (one
  # before D28), one whose part is missing, a server this computer knows no
  # name for. `home.act` takes the step only where the summary offers it.
  defp offered_restart(%{forwarding: [primary_forward: forward]} = state) do
    request = %{
      request_id: "restart-step",
      protocol_version: ManagementProtocol.protocol_version(),
      method: "home.status",
      params: %{}
    }

    opts = Keyword.put(management_opts(state), :primary_forward, forward)

    case ManagementRouter.route(request, opts) do
      {:ok, %{"summary" => %{"detail" => detail} = summary}} when is_map(detail) ->
        summary |> HomeSummary.offered() |> Enum.find(&match?(%{"id" => "restart_server"}, &1))

      other ->
        Logger.warning("the summary's Restart <server> could not be read: #{inspect(other)}")
        nil
    end
  end

  # The server's name as this computer's link knows it, nil when it says none.
  defp server_name(state) do
    case home_link_status(state) do
      %{primary: %{name: name}} when is_binary(name) -> name
      _no_name -> nil
    end
  end

  defp home_link_status(state) do
    state.management_opts
    |> Keyword.get(:operation_opts, [])
    |> Keyword.get(:home, [])
    |> Keyword.get(:link_status, fn -> HomeLink.impl().status() end)
    |> safe_daemon_call()
    |> case do
      {:ok, status} -> status
      {:error, reason} -> Logger.warning("the link's status did not answer: #{inspect(reason)}")
    end
  end

  defp guarded(method, answer) do
    answer.()
  rescue
    exception ->
      log_management_route_failure(method, :exception, exception, __STACKTRACE__)
      {:error, :internal_error, %{}}
  catch
    kind, reason ->
      log_management_route_failure(method, kind, reason, __STACKTRACE__)
      {:error, :internal_error, %{}}
  end

  # A failure kind is not a diagnosis. `failure=exception` alone gave the
  # operator nothing to search for and nothing to report, so a management fault
  # could repeat every few seconds and still be un-debuggable. The raiser's own
  # words and the frames that produced them are logged with it; both are bounded
  # so one oversized reason cannot flood the log it is written to.
  defp log_management_route_failure(method, kind, reason, stacktrace) do
    frames =
      stacktrace
      |> Enum.take(@route_failure_frames)
      |> Exception.format_stacktrace()

    Logger.error(
      "Management route failed: method=#{method} failure=#{kind} " <>
        "reason=#{describe_route_failure(reason)}\n#{frames}"
    )
  end

  defp describe_route_failure(reason) when is_exception(reason),
    do: Text.truncate(Exception.message(reason), @route_failure_reason_bytes)

  defp describe_route_failure(reason),
    do: Text.truncate(inspect(reason), @route_failure_reason_bytes)

  defp management_response(request_id, result) do
    case ManagementProtocol.respond(request_id, result) do
      {:ok, response} ->
        response

      {:error, reason} ->
        Logger.error("Management response rejected: #{inspect(reason)}")
        internal_management_error(request_id)
    end
  end

  defp internal_management_error(request_id) do
    {:ok, response} =
      ManagementProtocol.respond(request_id, {:error, :internal_error, %{}})

    response
  end

  defp management_opts(state) do
    overview_opts =
      state.management_opts
      |> Keyword.get(:overview_opts, [])
      |> Keyword.put(:daemon, daemon_snapshot(state))

    Keyword.put(state.management_opts, :overview_opts, overview_opts)
  end

  # A candidate primary (M75 §2) runs no agent, no phone channel and no
  # plugins until its move: of the unversioned methods it answers `shutdown`
  # alone and refuses the rest by name, as the router refuses its v1 methods,
  # rather than calling a process it never started.
  defp dispatch_initial_request(%{"method" => method} = request, conn, state) do
    if method != "shutdown" and candidate?(state),
      do: %{status: "error", reason: "candidate", error: ManagementRouter.candidate_sentence()},
      else: dispatch_served_request(request, conn, state)
  end

  defp device?(state) do
    match?(
      %{role: :device},
      Keyword.get_lazy(state.management_opts, :engine_role, &Role.booted/0)
    )
  end

  # `:engine_role` stands in for the role this boot recorded (tests), as the
  # router's own seam; an engine that recorded none is served as before.
  defp candidate?(state) do
    case Keyword.get_lazy(state.management_opts, :engine_role, &Role.booted/0) do
      %{role: :candidate} -> true
      _primary_device_or_unrecorded -> false
    end
  end

  # `agent_message` is the one method whose answer depends on the connection: a
  # prompt is attended only when a person sent it, and the kernel, not the
  # request, says which process did (SIDE-V1).
  defp dispatch_served_request(%{"method" => "agent_message"} = request, conn, state) do
    case SocketPeer.classify(conn, state.daemon_os_pid, state.os) do
      {:ok, caller} -> agent_message_reply(request, caller)
      {:error, reason} -> unidentified_caller_reply(request, reason)
    end
  end

  defp dispatch_served_request(%{"method" => method} = request, conn, state) do
    case owner_caller(owner_family_v0(method), method, conn, state) do
      :ok -> dispatch_request(request, state)
      {:error, _verdict} -> error_reply(:owner_decision_refused)
    end
  end

  defp dispatch_request(%{"method" => method} = request, state),
    do: handle_method(method, request, state)

  defp opened_pair_session(%{"method" => "mobile_pair_begin"}, %{status: "ok"} = response) do
    case response |> Map.get(:result, %{}) |> map_value(:session_id) do
      session_id when is_binary(session_id) -> {:ok, session_id}
      _invalid -> :none
    end
  end

  defp opened_pair_session(_request, _response), do: :none

  defp handle_pair_lease(conn, begin_response, session_id, state) do
    lease_key = {:fermix_mobile_pair_lease, make_ref()}
    Process.put(lease_key, session_id)

    try do
      with :ok <- send_response(conn, begin_response) do
        pair_request_loop(conn, state, session_id, lease_key)
      end
    after
      lease_key
      |> Process.delete()
      |> cancel_abandoned_pair(state)
    end
  end

  defp pair_request_loop(conn, state, session_id, lease_key) do
    case receive_request(conn, @mobile_pair_wait_ms) do
      {:ok, {:v0, request}} ->
        handle_pair_request(conn, request, state, session_id, lease_key)

      {:ok, {:v1, request}} ->
        reject_v1_pair_request(conn, request)

      {:error, :invalid_v0_request} ->
        send_response(conn, invalid_request_reply())

      {:error, {:v1, response}} ->
        send_response(conn, response)

      {:error, _reason} ->
        :ok
    end
  end

  defp reject_v1_pair_request(conn, request) do
    response =
      management_response(
        request.request_id,
        {:error, :invalid_request, %{"field" => "method"}}
      )

    send_response(conn, response)
  end

  defp handle_pair_request(conn, %{"method" => method} = request, state, session_id, lease_key)
       when method in ["mobile_pair_wait", "mobile_pair_decide", "mobile_pair_cancel"] do
    with :ok <- require_pair_session(request, session_id) do
      dispatch_pair_request(conn, request, state, session_id, lease_key)
    else
      {:error, reason} -> send_response(conn, error_reply(reason))
    end
  end

  defp handle_pair_request(conn, _request, _state, _session_id, _lease_key) do
    send_response(conn, error_reply(:pair_connection_method_not_allowed))
  end

  defp dispatch_pair_request(
         conn,
         %{"method" => "mobile_pair_wait"} = request,
         state,
         session_id,
         lease_key
       ) do
    case interruptible_pair_wait(conn, request, state) do
      {:ok, response} ->
        with :ok <- send_response(conn, response) do
          pair_request_loop(conn, state, session_id, lease_key)
        end

      {:error, _reason} ->
        :ok
    end
  end

  defp dispatch_pair_request(conn, request, state, session_id, lease_key) do
    response = dispatch_request(request, state)

    if successful_reply?(response) do
      _session_id = Process.delete(lease_key)
      send_response(conn, response)
    else
      with :ok <- send_response(conn, response) do
        pair_request_loop(conn, state, session_id, lease_key)
      end
    end
  end

  defp interruptible_pair_wait(conn, request, state) do
    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        dispatch_request(request, state)
      end)

    case :inet.setopts(conn, active: :once) do
      :ok -> await_pair_wait(conn, task)
      {:error, reason} -> stop_pair_wait(task, reason)
    end
  end

  defp await_pair_wait(conn, task) do
    receive do
      {ref, response} when ref == task.ref ->
        Process.demonitor(task.ref, [:flush])
        pair_wait_response(conn, response)

      {:DOWN, ref, :process, _pid, reason} when ref == task.ref ->
        pair_wait_response(conn, error_reply({:pair_wait_failed, reason}))

      {:tcp_closed, ^conn} ->
        stop_pair_wait(task, :closed)

      {:tcp_error, ^conn, reason} ->
        stop_pair_wait(task, reason)

      {:tcp, ^conn, _unexpected_frame} ->
        stop_pair_wait(task, :pipelined_pair_request)
    after
      @mobile_pair_task_timeout_ms -> stop_pair_wait(task, :pair_wait_timeout)
    end
  end

  defp pair_wait_response(conn, response) do
    case :inet.setopts(conn, active: false) do
      :ok -> {:ok, response}
      {:error, reason} -> {:error, reason}
    end
  end

  defp stop_pair_wait(task, reason) do
    _ = Task.shutdown(task, :brutal_kill)
    {:error, reason}
  end

  defp require_pair_session(request, expected) do
    case mobile_session_id(request) do
      {:ok, ^expected} -> :ok
      {:ok, _other} -> {:error, :pair_session_mismatch}
      {:error, reason} -> {:error, reason}
    end
  end

  defp cancel_abandoned_pair(nil, _state), do: :ok

  defp cancel_abandoned_pair(session_id, state) do
    case mobile_call(state, :cancel_pairing, [session_id]) do
      %{status: "ok"} ->
        :ok

      response ->
        Logger.warning(
          "Failed to cancel abandoned mobile pairing #{session_id}: #{inspect(response)}"
        )
    end
  end

  defp send_response(conn, response), do: :gen_tcp.send(conn, Jason.encode!(response))
  defp invalid_request_reply, do: %{status: "error", reason: "invalid request"}
  defp successful_reply?(%{status: "ok"}), do: true
  defp successful_reply?(_response), do: false
  defp map_value(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp handle_method("health", _request, _state), do: health_reply()
  defp handle_method("agents", _request, _state), do: agents_reply()
  defp handle_method("capabilities", request, _state), do: capabilities_reply(request)
  defp handle_method("skills_list", _request, _state), do: skills_list_reply()
  defp handle_method("skills_view", request, _state), do: skills_view_reply(request)
  defp handle_method("skills_reload", _request, _state), do: skills_reload_reply()
  defp handle_method("plugins_apply", _request, state), do: plugins_apply_reply(state)

  defp handle_method("plugins_runtime_status", _request, state),
    do: plugins_runtime_status_reply(state)

  defp handle_method("auth_forget", request, state), do: auth_forget_reply(request, state)

  defp handle_method("observability", _request, _state), do: observability_reply()
  defp handle_method("mobile_pair_begin", _request, state), do: mobile_begin_reply(state)
  defp handle_method("mobile_pair_wait", request, state), do: mobile_wait_reply(request, state)

  defp handle_method("mobile_pair_decide", request, state),
    do: mobile_decide_reply(request, state)

  defp handle_method("mobile_pair_cancel", request, state),
    do: mobile_cancel_reply(request, state)

  defp handle_method("mobile_devices_list", _request, state), do: mobile_list_reply(state)

  defp handle_method("mobile_device_revoke", request, state),
    do: mobile_revoke_reply(request, state)

  defp handle_method("mobile_status", _request, state), do: mobile_status_reply(state)
  defp handle_method("home_link", _request, state), do: home_link_reply(state)

  defp handle_method("shutdown", _request, _state) do
    Trace.record(:agent_event, "daemon", %{event: "shutdown_requested"})
    %{status: "shutting_down"}
  end

  defp handle_method(method, _request, _state) do
    %{status: "error", reason: "unknown method", method: method}
  end

  defp mobile_begin_reply(state) do
    mobile_call(state, :begin_pairing, [])
  end

  defp mobile_wait_reply(request, state) do
    with {:ok, session_id} <- mobile_session_id(request) do
      mobile_call(state, :await_pairing, [session_id, @mobile_pair_wait_ms])
    else
      {:error, reason} -> error_reply(reason)
    end
  end

  defp mobile_decide_reply(request, state) do
    with {:ok, session_id} <- mobile_session_id(request),
         {:ok, approved?} <- mobile_approval(request) do
      mobile_call(state, :decide_pairing, [session_id, approved?])
    else
      {:error, reason} -> error_reply(reason)
    end
  end

  defp mobile_cancel_reply(request, state) do
    with {:ok, session_id} <- mobile_session_id(request) do
      mobile_call(state, :cancel_pairing, [session_id])
    else
      {:error, reason} -> error_reply(reason)
    end
  end

  defp mobile_list_reply(state), do: mobile_call(state, :list_devices, [])

  defp mobile_revoke_reply(request, state) do
    case request |> request_params() |> Map.get("device_id") do
      device_id when is_binary(device_id) ->
        if Regex.match?(@uuid_pattern, device_id) do
          mobile_call(state, :revoke_device, [String.downcase(device_id)])
        else
          error_reply("invalid device_id")
        end

      _ ->
        error_reply("invalid device_id")
    end
  end

  defp mobile_status_reply(state), do: mobile_call(state, :status, [])

  # The relay's own view of the link (`Home.Link`'s `status/0`, the seam
  # `home.status` reads too), never the server's part.
  defp home_link_reply(state) do
    link_status =
      state.management_opts
      |> Keyword.get(:operation_opts, [])
      |> Keyword.get(:home, [])
      |> Keyword.get(:link_status, fn -> HomeLink.impl().status() end)

    case safe_daemon_call(link_status) do
      {:ok, %{primary: primary}} ->
        %{status: "ok", result: %{"primary" => ManagementHome.primary_view(primary)}}

      {:error, reason} ->
        error_reply(reason)
    end
  end

  defp mobile_call(state, function, args) do
    provider = state.mobile_provider || runtime_mobile_provider()

    if mobile_provider_available?(provider, function, length(args)) do
      provider |> call_mobile_provider(function, args) |> mobile_provider_reply()
    else
      error_reply({:mobile_provider_unavailable, provider, function, length(args)})
    end
  end

  defp call_mobile_provider(provider, function, args) do
    safe_daemon_call(fn -> apply(provider, function, args) end)
  end

  defp mobile_provider_reply({:ok, {:ok, result}}) when is_map(result) do
    %{status: "ok", result: Wire.json_safe(result)}
  end

  defp mobile_provider_reply({:ok, {:error, reason}}), do: error_reply(reason)

  defp mobile_provider_reply({:ok, other}),
    do: error_reply({:invalid_mobile_provider_reply, other})

  defp mobile_provider_reply({:error, reason}), do: error_reply(reason)

  defp mobile_provider_available?(provider, function, arity)
       when is_atom(provider) and is_atom(function) and is_integer(arity) do
    Code.ensure_loaded?(provider) and function_exported?(provider, function, arity)
  end

  defp mobile_session_id(request) do
    case Map.get(request_params(request), "session_id") do
      value when is_binary(value) ->
        if Regex.match?(@session_id_pattern, value),
          do: {:ok, value},
          else: {:error, "invalid session_id"}

      _ ->
        {:error, "invalid session_id"}
    end
  end

  defp mobile_approval(request) do
    case Map.get(request_params(request), "approved") do
      value when is_boolean(value) -> {:ok, value}
      _ -> {:error, "invalid approved flag"}
    end
  end

  defp request_params(request) do
    case Map.get(request, "params", %{}) do
      params when is_map(params) -> params
      _ -> %{}
    end
  end

  defp error_reply(reason), do: %{status: "error", reason: reason_to_string(reason)}

  defp runtime_mobile_provider,
    do: Application.get_env(:fermix_core, :mobile_management_provider)

  defp health_reply do
    %{status: "ok", health: Health.report() |> Wire.json_safe()}
  end

  # Answered from the daemon process so env/loaded-app/handler state reflect the
  # daemon, not the CLI that asked. Jason renders the atom status as a string.
  defp observability_reply do
    %{status: "ok", observability: Observability.report()}
  end

  defp agents_reply do
    with {:ok, agents} <- Agents.snapshot() do
      %{status: "ok", agents: Wire.json_safe(agents)}
    else
      {:error, reason} -> %{status: "error", reason: inspect(reason)}
    end
  end

  defp capabilities_reply(request) do
    kind = request |> Map.get("params", %{}) |> Map.get("kind", "all")

    with {:ok, capabilities} <- Capabilities.snapshot(kind: kind) do
      %{status: "ok", capabilities: Wire.json_safe(capabilities)}
    else
      {:error, reason} -> %{status: "error", reason: inspect(reason)}
    end
  end

  defp skills_list_reply do
    case safe_daemon_call(fn -> SkillRegistry.snapshot() end) do
      {:ok, {:ok, snapshot}} ->
        %{status: "ok", skills: skill_snapshot(snapshot)}

      {:error, reason} ->
        %{status: "error", reason: inspect(reason)}
    end
  end

  defp skills_view_reply(request) do
    name = request |> Map.get("params", %{}) |> Map.get("name", "") |> to_string()

    with :ok <- validate_skill_name(name),
         {:ok, {:ok, definition}} <- safe_daemon_call(fn -> SkillRegistry.load(name) end),
         :ok <- within_skill_view_size(definition) do
      %{status: "ok", skill: skill_detail(definition)}
    else
      {:ok, {:error, {:unknown_skill, skill_name}}} ->
        %{status: "error", reason: "unknown_skill: #{skill_name}"}

      {:error, reason} ->
        %{status: "error", reason: inspect(reason)}
    end
  end

  defp within_skill_view_size(%{system_prompt: body}) when is_binary(body) do
    if byte_size(body) <= @skill_view_max_bytes do
      :ok
    else
      {:error,
       "skill_body_too_large: #{byte_size(body)} bytes exceeds #{@skill_view_max_bytes}; " <>
         "split the skill or move long references into separate files"}
    end
  end

  defp skills_reload_reply do
    case safe_daemon_call(fn -> MainAgent.reload_skills() end) do
      {:ok, {:ok, summary}} ->
        %{status: "ok", reload: reload_summary(summary)}

      {:ok, {:error, reason}} ->
        %{status: "error", reason: inspect(reason)}

      {:error, reason} ->
        %{status: "error", reason: inspect(reason)}
    end
  end

  # Re-read persisted config from disk and fan the reload out to the daemon's
  # runtime surfaces. This is how a sibling CLI VM's plugin mutations
  # (install/enable/disable/uninstall/...) reach the running daemon.
  defp plugins_apply_reply(state) do
    case safe_daemon_call(fn -> state.plugins_runtime.apply_persisted() end) do
      {:ok, {:ok, summary}} -> %{status: "ok", reload: plugins_apply_summary(summary)}
      {:ok, {:error, reason}} -> %{status: "error", reason: inspect(reason)}
      {:error, reason} -> %{status: "error", reason: inspect(reason)}
    end
  end

  # A sibling CLI VM signed a profile out (`fermix auth logout`, `fermix plugins
  # auth logout): it deleted the stored entry itself, and this is how the
  # daemon's manager learns it at once rather than at its next refresh. A
  # forget that does not finish is an error the CLI reports, never an "ok".
  defp auth_forget_reply(request, state) do
    case forget_profile(request) do
      {:ok, profile} -> forget_signed_out(profile, state)
      {:error, reason} -> error_reply(reason)
    end
  end

  defp forget_signed_out(profile, state) do
    case safe_daemon_call(fn -> state.token_supervisor.forget_signed_out(profile) end) do
      {:ok, :ok} ->
        %{status: "ok"}

      {:error, reason} ->
        Logger.warning("Daemon kept the #{profile} tokens after a CLI logout: #{inspect(reason)}")
        error_reply(reason)
    end
  end

  defp forget_profile(request) do
    case Map.get(request_params(request), "profile") do
      profile when is_binary(profile) and byte_size(profile) in 1..@max_profile_bytes ->
        if String.printable?(profile), do: {:ok, profile}, else: {:error, "invalid profile"}

      _other ->
        {:error, "invalid profile"}
    end
  end

  # The skill surfaces of the runtime summary are raw SkillRegistry reload
  # summaries whose `errors` hold tuples — Wire.json_safe raises on tuples, so
  # shape them through the same picker skills_reload uses before serializing.
  defp plugins_apply_summary(summary) do
    %{
      capabilities: Wire.json_safe(Map.get(summary, :capabilities)),
      skills: skill_surface(Map.get(summary, :skills)),
      main_agent: skill_surface(Map.get(summary, :main_agent)),
      realtime: Wire.json_safe(Map.get(summary, :realtime))
    }
  end

  defp skill_surface(summary) when is_map(summary), do: reload_summary(summary)
  defp skill_surface(other), do: Wire.json_safe(other)

  # The live remote-MCP status table (M27 §7.8) lives in THIS process's memory.
  # A one-shot CLI VM (`fermix doctor`, `fermix plugins status`) has no such
  # table, so this op is the only honest way for it to learn a remote plugin's
  # runtime state — the alternative, reading a locally absent table, would
  # report every remote plugin as never-connected or, worse, infer `:ready`.
  defp plugins_runtime_status_reply(state) do
    case safe_daemon_call(fn -> McpRuntimeStatus.list(state.runtime_status) end) do
      {:ok, entries} -> %{status: "ok", runtime_status: runtime_status_rows(entries)}
      {:error, reason} -> %{status: "error", reason: inspect(reason)}
    end
  end

  # Entries are keyed by the source-qualified `{:plugin, "acme"}` id and carry a
  # `generation_ref`, an owner pid, and a monitor ref — `Wire.json_safe/1` RAISES
  # on the tuple key and on both refs. Flatten to a list, render the id as the
  # same stable string the lifecycle telemetry uses ("plugin:acme"), and drop the
  # generation/owner: neither is an operator-facing fact, and §11.1 forbids
  # exporting generation references at all.
  defp runtime_status_rows(entries) do
    Enum.map(entries, fn {{kind, name}, entry} ->
      %{
        source: "#{kind}:#{name}",
        plugin: Wire.json_safe(Map.get(entry, :plugin)),
        status: Wire.json_safe(Map.get(entry, :status)),
        detail: Wire.json_safe(Map.get(entry, :detail)),
        subject: Wire.json_safe(Map.get(entry, :subject)),
        updated_at: Wire.json_safe(Map.get(entry, :updated_at))
      }
    end)
  end

  defp agent_message_reply(request, caller) do
    params = Map.get(request, "params", %{})
    content = params |> Map.get("content", "") |> to_string() |> String.trim()
    session_id = normalize_session_id(Map.get(params, "session_id"))

    timeout_ms =
      normalize_timeout_ms(
        Map.get(params, "timeout_ms"),
        cli_channel_bridge().default_timeout_ms()
      )

    case request_attachments(params) do
      {:ok, attachments} ->
        if content == "" and attachments == [] do
          %{status: "error", error: "empty_input", session_id: session_id}
        else
          cli_bridge_reply(content,
            session_id: session_id,
            timeout_ms: timeout_ms,
            attachments: attachments,
            cwd: Map.get(params, "cwd"),
            caller: caller
          )
        end

      {:error, reason} ->
        %{status: "error", error: reason_to_string(reason), session_id: session_id}
    end
  end

  defp unidentified_caller_reply(request, reason) do
    session_id =
      request |> Map.get("params", %{}) |> Map.get("session_id") |> normalize_session_id()

    %{
      status: "error",
      error:
        "the daemon could not identify the process that sent this prompt: #{inspect(reason)}",
      session_id: session_id
    }
  end

  # The image-only `images` parameter is retired (M67): a client still sending it
  # is refused by name rather than having its pictures dropped.
  defp request_attachments(%{"images" => _retired}),
    do:
      {:error,
       ~s(the "images" parameter is retired; send each file as "attachments" ) <>
         "(file_name + data_base64), as fermix ask --attach does"}

  defp request_attachments(params),
    do: decode_attachments(Map.get(params, "attachments", []))

  # Decode `fermix ask --attach` payloads (file name + base64) into the
  # attachments the CLI channel declares; the gateway's attachment pipeline then
  # names, caps and renders them as it does for any channel (M67). Fail loud on
  # a malformed payload.
  defp decode_attachments(attachments) when is_list(attachments) do
    attachments
    |> Enum.reduce_while({:ok, []}, fn attachment, {:ok, acc} ->
      case decode_attachment(attachment) do
        {:ok, declared} -> {:cont, {:ok, [declared | acc]}}
        :error -> {:halt, {:error, :invalid_attachment_payload}}
      end
    end)
    |> case do
      {:ok, declared} -> {:ok, Enum.reverse(declared)}
      other -> other
    end
  end

  defp decode_attachments(_attachments), do: {:error, :invalid_attachment_payload}

  defp decode_attachment(%{"file_name" => name, "data_base64" => b64})
       when is_binary(name) and name != "" and is_binary(b64) do
    case Base.decode64(b64) do
      {:ok, data} -> {:ok, %{file_name: name, data: data, size_bytes: byte_size(data)}}
      :error -> :error
    end
  end

  defp decode_attachment(_attachment), do: :error

  defp cli_bridge_reply(content, opts) do
    session_id = Keyword.fetch!(opts, :session_id)

    case cli_channel_bridge().dispatch_input_sync(content, opts) do
      {:ok, %{response: response, session_id: session_id}} ->
        %{status: "ok", response: response, session_id: session_id}

      {:error, reason} ->
        %{
          status: "error",
          error: reason_to_string(reason),
          session_id: session_id
        }
    end
  end

  defp cli_channel_bridge,
    do: Application.get_env(:fermix_core, :cli_channel_bridge, default_cli_channel_bridge())

  defp default_cli_channel_bridge do
    Module.concat(["FermixChannels", "CLI"])
  end

  defp normalize_session_id(nil), do: "cli"

  defp normalize_session_id(session_id) do
    session_id = session_id |> to_string() |> String.trim()
    if session_id == "", do: "cli", else: session_id
  end

  defp normalize_timeout_ms(timeout_ms, _default_timeout_ms)
       when is_integer(timeout_ms) and timeout_ms >= 0 do
    timeout_ms
  end

  defp normalize_timeout_ms(_timeout_ms, default_timeout_ms), do: default_timeout_ms

  defp validate_skill_name(name) do
    if String.match?(name, @skill_name_pattern) do
      :ok
    else
      {:error, :invalid_skill_name}
    end
  end

  defp skill_snapshot(snapshot) do
    %{
      version: Map.get(snapshot, :version),
      count: length(Map.get(snapshot, :skills, [])),
      skills: snapshot |> Map.get(:skills, []) |> Enum.map(&skill_summary/1),
      errors: snapshot |> Map.get(:errors, []) |> Enum.map(&inspect/1)
    }
  end

  defp skill_summary(skill) do
    %{
      name: skill.name,
      description: skill.description,
      trust: Atom.to_string(skill.trust || :operator),
      source_path: skill.source_path,
      model: skill.model,
      allowed_tools: skill.allowed_tools,
      capabilities: skill.capabilities,
      max_iterations: skill.max_iterations,
      timeout_seconds: skill.timeout_seconds
    }
  end

  defp skill_detail(skill) do
    skill
    |> skill_summary()
    |> Map.put(:body, skill.system_prompt)
  end

  defp reload_summary(summary) do
    %{
      version: Map.get(summary, :version),
      count: length(Map.get(summary, :names, [])),
      names: Map.get(summary, :names, []),
      added: Map.get(summary, :added, []),
      removed: Map.get(summary, :removed, []),
      changed: Map.get(summary, :changed, []),
      errors: summary |> Map.get(:errors, []) |> Enum.map(&inspect/1)
    }
  end

  defp safe_daemon_call(fun) when is_function(fun, 0) do
    {:ok, fun.()}
  catch
    :exit, reason -> {:error, reason}
  end

  defp reason_to_string(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_to_string(reason) when is_binary(reason), do: reason
  defp reason_to_string(reason), do: inspect(reason)

  defp daemon_snapshot(state) do
    %{
      status: :running,
      version: BuildInfo.product_version(),
      uptime_ms: System.monotonic_time(:millisecond) - state.started_at_ms,
      pid: System.pid()
    }
  end

  defp maybe_finalize(%{status: "shutting_down"}, state), do: state.stopper.()
  defp maybe_finalize(_response, _state), do: :ok
end
