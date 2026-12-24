defmodule FermixCore.ComputerUse.SessionManager do
  @moduledoc """
  Finds or lazily starts the one `ComputerUse.Session` per conversation, so the
  long-lived OS-driver process is opened only when the tool is actually used (not
  per turn) and reused across actions in the same conversation.

  `ensure/3` is keyed by `conversation_key`; it asks whether the owner is at the
  screen for the call's turn (`Temporal.Access.owner_at_screen/1`, the test the
  person's own browser tab asks too) and **fails closed** for an unattended
  host-mode origin (§7.6) and for a voice task's turn whose call ended and
  handed it over to the chat (M119 decision 8), and for a turn from a shared
  Buzz channel (`Acp.Identity.multi_principal?/1`), before any process or
  sidecar is started or a running session is handed back. It also refuses while
  the global `CaptureHealth` breaker is open, so a wedged capture host stops
  being handed fresh sidecars (`WATCH_HARDENING.md` §3). The driver defaults to
  `PortDriver` (the real sidecar) in production; tests inject a stub driver, so
  the manager is fully exercised without the binary.

  `ensure_scope/3` is the one other door: a window-control scope's own
  session (M119 section 06), keyed by the scope, never by a conversation,
  behind the same prechecks (decision 8's hand-over check first) and a few of
  its own, bound to the chosen window before it is handed back.
  `name_turn/2`, `stop_scope/1` and `end_scope/1` are the scope owner's
  fence, Stop and hang-up.
  """

  require Logger

  alias FermixCore.Acp.Identity
  alias FermixCore.Computers.Computer
  alias FermixCore.Computers.Origin
  alias FermixCore.Computers.Remote
  alias FermixCore.ComputerTask.SurfacePolicy
  alias FermixCore.ComputerUse
  alias FermixCore.ComputerUse.CaptureHealth
  alias FermixCore.ComputerUse.Config
  alias FermixCore.ComputerUse.OperatorStop
  alias FermixCore.ComputerUse.Primitive
  alias FermixCore.ComputerUse.Session
  alias FermixCore.ComputerUse.Supervisor, as: CuSupervisor
  alias FermixCore.Temporal.Access

  @doc """
  Find or start the computer-use session for `context`'s conversation. Returns the
  session pid, or fails closed for an unattended host origin, a shared Buzz
  channel or a voice task's turn its call handed over (`:handed_over`) — also
  when a session is already running for the conversation.
  """
  #
  # `opts`' `:computer` is the computer whose screen the call drives (M97 §6.4,
  # its driver `ComputerDriver`), absent for this machine's own. Such a call
  # must also come from a turn the owner is in by every measure
  # (`Computers.Origin`: no delegated worker, cue or scheduled run), and one
  # conversation holds one screen at a time: a conversation that holds another
  # machine's, and a screen another conversation holds, are refused by name.
  @spec ensure(Config.t(), map(), keyword()) :: {:ok, pid()} | {:error, term()}
  def ensure(%Config{} = config, context, opts \\ []) when is_map(context) do
    key = conversation_key(context)
    computer = Keyword.get(opts, :computer)

    with :ok <- precheck_owner_at_screen(context),
         :ok <- precheck_shared_channel(context),
         :ok <- precheck_attended_turn(computer, context),
         :ok <- OperatorStop.check(key, Map.get(context, :session_id)) do
      case Registry.lookup(CuSupervisor.registry(), key) do
        [{pid, value}] -> same_screen(pid, value, {key, config, context, opts})
        [] -> start_session(key, config, context, opts)
      end
    end
  end

  @typedoc "A scope's session, bound: what its owner keeps as the scope's handle."
  @type scope_session :: %{session: pid(), scope: term(), generation: pos_integer()}

  @doc """
  Start the window-control scope `opts[:scope]`'s own session, owned by
  `opts[:owner]` (it ends when that process does), and bind the window
  `opts[:window_id]` from a fresh `windows` listing under `context`'s turn,
  which is then the turn named on it. Refused, before any driver starts, with
  Computer Use off (`:not_enabled`), in a build that admits no reviewed
  surface (`:no_surface`), for a turn with no id (`:no_turn`), for the
  conditions `ensure/3` refuses first (an unattended turn, a call handed
  over, a shared channel, the turn's Stop hold), for a linked computer's
  screen (`:other_computer`: window control is this machine's only) and while
  the scope already has a session (`:scope_open`). A window the listing does
  not show is `:window_not_listed`; a binding that fails returns its reason,
  and a session that ends under a bind step `{:helper_fault, exit_reason}`.
  Either way the session is ended before the error is returned. The bind's
  two requests (`windows`, `select_target`) count against the opening turn's
  request budget (`Scope.max_requests/0`). `opts[:parent_session]`, required,
  is the run that opened the scope (a call's own id), which the session's
  lifecycle rows name as their parent; `:driver` is a test's.
  """
  @spec ensure_scope(Config.t(), map(), keyword()) :: {:ok, scope_session()} | {:error, term()}
  def ensure_scope(%Config{} = config, context, opts) when is_map(context) and is_list(opts) do
    scope = Keyword.fetch!(opts, :scope)
    owner = Keyword.fetch!(opts, :owner)
    window_id = Keyword.fetch!(opts, :window_id)
    parent_session = Keyword.fetch!(opts, :parent_session)
    true = is_pid(owner) and is_integer(window_id) and is_binary(parent_session)
    key = scope_key(scope)
    turn = Map.get(context, :session_id)

    with :ok <- scope_allowed(config, turn),
         :ok <- precheck_owner_at_screen(context),
         :ok <- precheck_shared_channel(context),
         :ok <- precheck_this_machine(context),
         :ok <- OperatorStop.check(key, turn),
         {:ok, pid} <- start_scope(key, config, context, owner, opts) do
      bind_scope(pid, scope, window_id, context)
    end
  end

  @doc "The running session of window-control scope `scope`, if any."
  @spec scope_session(term()) :: {:ok, pid()} | :error
  def scope_session(scope) do
    with true <- registry_running?(),
         [{pid, _value}] <- Registry.lookup(CuSupervisor.registry(), scope_key(scope)) do
      {:ok, pid}
    else
      _ -> :error
    end
  end

  @doc """
  Name `turn` on scope `scope`'s session, before the owner dispatches work
  under it (`Session.name_turn/2`): a replaced revision is revoked this way,
  first. `:no_session` when the scope has none.
  """
  @spec name_turn(term(), String.t()) :: :ok | :no_session
  def name_turn(scope, turn) when is_binary(turn) do
    case scope_session(scope) do
      {:ok, pid} -> scope_call(fn -> Session.name_turn(pid, turn) end)
      :error -> :no_session
    end
  end

  @doc """
  Close `turn` on scope `scope`'s session when it is the turn named
  (`Session.close_turn/2`): the owner revokes a task's turn there first,
  before its cancel or its replacement, so nothing more under it is
  admitted. `:no_session` when the scope has none.
  """
  @spec close_turn(term(), String.t()) :: :ok | :no_session
  def close_turn(scope, turn) when is_binary(turn) do
    case scope_session(scope) do
      {:ok, pid} -> scope_call(fn -> Session.close_turn(pid, turn) end)
      :error -> :no_session
    end
  end

  @doc """
  The scope owner's Stop (`Session.stop/1`): the helper's barrier at once,
  the named turn held, the session ended. The barrier's verdict, or
  `:no_session`. A session that does not answer is ended (`:unconfirmed`).
  """
  @spec stop_scope(term()) :: verdict()
  def stop_scope(scope) do
    case scope_session(scope) do
      {:ok, pid} -> control(pid, &Session.stop/1)
      :error -> :no_session
    end
  end

  @doc """
  End scope `scope`'s session, which releases the helper: the scope's end,
  a hang-up, or its owner leaving. Idempotent.
  """
  @spec end_scope(term()) :: :ok
  def end_scope(scope) do
    case scope_session(scope) do
      {:ok, pid} -> end_scope_session(pid)
      :error -> :ok
    end
  end

  @doc """
  Ends the session of `conversation_key` if it is still the one minted as
  `session_id`: a computer let go of its screen (`ComputerDriver`), and a
  session started since must not be ended for it.
  """
  @spec end_session(term(), String.t()) :: :ok
  def end_session(conversation_key, session_id) when is_binary(session_id) do
    with true <- registry_running?(),
         [{pid, %{session_id: ^session_id}}] <-
           Registry.lookup(CuSupervisor.registry(), conversation_key) do
      _ = DynamicSupervisor.terminate_child(CuSupervisor.session_supervisor(), pid)
      :ok
    else
      _ -> :ok
    end
  end

  @doc "The running session for this conversation, if any."
  @spec lookup(map()) :: {:ok, pid()} | :error
  def lookup(context) when is_map(context) do
    case Registry.lookup(CuSupervisor.registry(), conversation_key(context)) do
      [{pid, _}] -> {:ok, pid}
      [] -> :error
    end
  end

  @doc """
  Tear down the computer-use session for `context`'s conversation, if one is
  running. Idempotent — a no-op when none exists (or the context carries no
  conversation key). An attended surface (e.g. the realtime voice session) calls
  this on end-of-call so a host session never outlives the attended human (§7.6).
  """
  @spec abort(map()) :: :ok
  def abort(context) when is_map(context) do
    with true <- registry_running?(),
         true <- Map.has_key?(context, :conversation_key),
         {:ok, pid} <- lookup(context) do
      # Tear down through the supervisor, NOT `Session.abort/1` (GenServer.stop):
      # `terminate_child` removes the child (runs `Session.terminate/2` to release
      # held input) and — unlike a pid `GenServer.stop` — returns `{:error,
      # :not_found}` rather than EXITING if the pid already died in a teardown
      # race, so this backstop never crashes its caller.
      DynamicSupervisor.terminate_child(CuSupervisor.session_supervisor(), pid)
      :ok
    else
      _ -> :ok
    end
  end

  @typedoc "What a `/pause` or `/resume` may tell the human about this conversation."
  @type verdict :: Session.control_verdict() | :no_session

  @doc """
  Pause the computer-use session for `context`'s conversation (`/pause`): the human
  is reclaiming the machine. Unlike `abort/1`, the session, its TCC-warm sidecar, and
  the task stay ALIVE and resumable — `pause` installs a barrier in the helper and
  flips the session's own guard so it refuses actions until `resume/1`. Idempotent +
  race-safe (a clean no-op when the registry is absent).

  The verdict is the helper's ACKNOWLEDGEMENT of the barrier: `:paused`,
  `:paused_in_flight` when the ack names an action already under way that will finish
  (which is the difference `/pause` has to tell the human), `:unconfirmed` when the
  barrier could not be proven installed — the session is then reset, which
  definitively returns the machine — or `:no_session`.
  """
  @spec pause(map()) :: verdict()
  def pause(context) when is_map(context) do
    case session(context) do
      {:ok, pid} -> control(pid, &Session.pause/1)
      :error -> :no_session
    end
  end

  @doc """
  Resume a paused session (`/resume`). `:resumed`; `:unconfirmed` when lifting the
  barrier was not acknowledged, in which case the session is reset so the next action
  starts a helper with no barrier on it; or `:no_session`.
  """
  @spec resume(map()) :: verdict()
  def resume(context) when is_map(context) do
    case session(context) do
      {:ok, pid} -> control(pid, &Session.resume/1)
      :error -> :no_session
    end
  end

  @doc """
  The `cua_…` lifecycle id a running session was minted with, read from its registry
  entry. `nil` for a session started outside the registry (tests, direct callers) and
  while computer-use is not running.

  Read rather than asked: the session may be blocked inside a driver call for the
  whole sidecar budget, and recording which session a tool call ran in must never
  wait on that.
  """
  @spec session_id(term()) :: String.t() | nil
  def session_id(pid) when is_pid(pid) do
    with true <- registry_running?(),
         [key] <- Registry.keys(CuSupervisor.registry(), pid),
         [{^pid, %{session_id: id}}] <- Registry.lookup(CuSupervisor.registry(), key) do
      id
    else
      _ -> nil
    end
  end

  # Total on purpose. A caller may put any `GenServer.server()` on the context as
  # `:computer_use_session` (a name, a via tuple, a stale term), and this is called
  # while RECORDING what a tool call did — raising here would lose the exec event
  # for the action that ran. An unresolvable session simply has no id to record.
  def session_id(_session), do: nil

  # A control is a call now, because the answer is the helper's acknowledgement and
  # the session has to wait for it. Two exits are possible between the registry read
  # and the reply, and they mean opposite things: a session that ENDED has already
  # handed the machine back (its teardown releases held input and ends the helper),
  # while a session that did not answer at all leaves the barrier unproven.
  defp control(pid, verb) do
    verb.(pid)
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal, :shutdown] -> :no_session
    :exit, _reason -> abandon(pid)
  end

  # `:unconfirmed` means ONE thing on every surface that renders it — the helper
  # was shut down — so it has to be true here too. A session that did not answer
  # inside the control budget is wedged on something other than the barrier, and
  # leaving it alive while telling the human it was ended is exactly the lie this
  # verdict exists to avoid. Synchronous and bounded by the session's own child
  # spec shutdown, so it returns only once the machine really is back.
  defp abandon(pid) do
    Logger.warning("computer_use: a session did not answer a control; ending it")
    DynamicSupervisor.terminate_child(CuSupervisor.session_supervisor(), pid)
    :unconfirmed
  end

  # The running session for this conversation, guarded: the registry only exists
  # while computer-use is enabled + ready, and a context need not carry a
  # conversation at all.
  defp session(context) do
    with true <- registry_running?(),
         true <- Map.has_key?(context, :conversation_key),
         [{pid, _value}] <- Registry.lookup(CuSupervisor.registry(), conversation_key(context)) do
      {:ok, pid}
    else
      _ -> :error
    end
  end

  # The registry only exists while computer-use is enabled + ready — its whole
  # supervisor is gated on `ComputerUse.ready?/0`. A teardown backstop runs on
  # EVERY attended-surface exit (incl. when CU is disabled), so it must be a clean
  # no-op — not an `ArgumentError` from `Registry.lookup` — when it isn't running.
  defp registry_running?, do: is_pid(Process.whereis(CuSupervisor.registry()))

  defp start_session(key, config, context, opts) do
    origin = origin(context)
    computer = Keyword.get(opts, :computer)

    with :ok <- capture_health(computer),
         :ok <- screen_free(key, computer),
         {:ok, driver} <- resolve_driver(opts) do
      child = {Session, session_opts(key, config, context, origin, driver) ++ remote(computer)}

      case DynamicSupervisor.start_child(CuSupervisor.session_supervisor(), child) do
        {:ok, pid} -> {:ok, pid}
        # A concurrent action started it first — reuse the winner.
        {:error, {:already_started, pid}} -> {:ok, pid}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp session_opts(key, config, context, origin, driver) do
    [
      name: {:via, Registry, {CuSupervisor.registry(), key}},
      config: config,
      driver: driver,
      origin: origin,
      parent_session: Map.get(context, :session_id),
      agent: to_string(Map.get(context, :agent_name, "computer_use"))
    ]
  end

  # Tests inject a stub driver via opts; production resolves the installed sidecar
  # binary through the plugin store and FAILS CLOSED if it's unavailable (covers a
  # TOCTOU between the ready? check that registered the tool and session start).
  defp resolve_driver(opts) do
    case Keyword.get(opts, :driver) do
      nil -> default_driver()
      driver -> {:ok, driver}
    end
  end

  # The Session re-checks the origin gate in init; prechecking here returns a clean
  # `{:error, _}` instead of a supervisor `{:stop, _}` for the common refusal.
  # Computer-use is host-desktop control only, so the gate applies uniformly. It
  # runs before the Stop hold and the registry lookup: a session outlives the turn
  # that opened it, so a turn that may not start one must neither drive the one
  # an attended turn left open nor lift that conversation's Stop hold. Its one
  # test is the screen's (`Temporal.Access.owner_at_screen/1`), whose origin half
  # is the §7.6 gate (`Safety.host_start_allowed?/1`).
  defp precheck_owner_at_screen(context) do
    case Access.owner_at_screen(context) do
      :ok -> :ok
      {:error, :handed_over} -> {:error, :handed_over}
      {:error, :unattended} -> {:error, {:host_start_refused, origin(context)}}
    end
  end

  # A Buzz-wired ACP session is a channel other people can post in, so its turn is
  # not proof the owner is present (owner decision, MOB-1), even though the turn is
  # attended by every other measure. Checked here, beside the origin gate and for
  # the same reasons, rather than by relabelling the origin: every other attended
  # feature but the owner's own browser tab (`Browser`) keeps working from Buzz.
  defp precheck_shared_channel(context) do
    if Identity.multi_principal?(Map.get(context, :session_env)),
      do: {:error, :shared_channel},
      else: :ok
  end

  defp default_driver, do: ComputerUse.driver_spec()

  # A scope's session is keyed apart from every conversation's.
  defp scope_key(scope), do: {:computer_task, scope}

  defp scope_allowed(%Config{enabled?: false}, _turn), do: {:error, :not_enabled}

  defp scope_allowed(%Config{}, turn) do
    cond do
      not SurfacePolicy.admits_any?() -> {:error, :no_surface}
      not (is_binary(turn) and turn != "") -> {:error, :no_turn}
      true -> :ok
    end
  end

  # Window control is this machine's own screen only, until a linked computer
  # is qualified for it (design step 4).
  defp precheck_this_machine(context) do
    if Remote.computer(context), do: {:error, :other_computer}, else: :ok
  end

  defp start_scope(key, config, context, owner, opts) do
    with :ok <- capture_health(nil),
         {:ok, driver} <- resolve_driver(opts) do
      session_opts =
        session_opts(key, config, context, origin(context), driver)
        |> Keyword.put(:agent, "computer_task")
        |> Keyword.put(:parent_session, Keyword.fetch!(opts, :parent_session))
        |> Keyword.put(:scope, %{key: key, owner: owner})

      case DynamicSupervisor.start_child(
             CuSupervisor.session_supervisor(),
             {Session, session_opts}
           ) do
        {:ok, pid} -> {:ok, pid}
        {:error, {:already_started, _pid}} -> {:error, :scope_open}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # The turn that opened the scope is the first named on it; the window is
  # chosen by id from a listing read now, never a stale one. Its two requests
  # count against that turn's budget. Both are semantic, as a scope's session
  # names them (`Session`): nothing of the window is captured.
  defp bind_scope(pid, scope, window_id, context) do
    with :ok <- bind_call(fn -> Session.name_turn(pid, Map.fetch!(context, :session_id)) end),
         {:ok, windows} <- bind_step(pid, %{"action" => "windows"}, context),
         :ok <- listed(windows, window_id),
         {:ok, _bound} <-
           bind_step(pid, %{"action" => "select_target", "window_id" => window_id}, context),
         {:ok, %{target: %{kind: :window, generation: generation}}} <-
           bind_call(fn -> Session.scope_status(pid) end) do
      {:ok, %{session: pid, scope: scope, generation: generation}}
    else
      failure ->
        :ok = end_scope_session(pid)
        {:error, bind_failure(failure)}
    end
  end

  # A scope's session that ended on its own first is already what was asked.
  defp end_scope_session(pid) do
    case DynamicSupervisor.terminate_child(CuSupervisor.session_supervisor(), pid) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end
  end

  defp bind_step(pid, params, context) do
    case bind_call(fn -> Primitive.run(pid, params, context) end) do
      {:executed, _request, {:ok, %{reply: reply}}} -> {:ok, reply}
      {:executed, _request, {:error, reason}} -> {:error, reason}
      {:refused, reason} -> {:error, reason}
      {:error, {:helper_fault, _reason}} = fault -> fault
    end
  end

  # The session ended under a bind step, whatever the exit: the helper's
  # fault, as the session answers a caller its worker left, and the bind ends
  # the half-started session.
  defp bind_call(call) do
    call.()
  catch
    :exit, {reason, {GenServer, :call, _args}} -> {:error, {:helper_fault, reason}}
  end

  # A listing names each window by `id` (compux `windows`); `select_target`
  # takes it back as `window_id`.
  defp listed(%{"windows" => windows}, window_id) when is_list(windows) do
    if Enum.any?(windows, &match?(%{"id" => ^window_id}, &1)),
      do: :ok,
      else: {:error, :window_not_listed}
  end

  defp listed(_reply, _window_id), do: {:error, :window_not_listed}

  defp bind_failure({:error, reason}), do: reason
  defp bind_failure({:ok, _status_without_a_window}), do: :target_not_bound

  # A scope's session that ended between the lookup and the call, however it
  # ended, or that did not answer, has nothing left to name: the executor's
  # `session_call` reads every exit the same way.
  defp scope_call(call) do
    call.()
  catch
    :exit, {_reason, {GenServer, :call, _args}} -> :no_session
  end

  # This machine's capture breaker says nothing of a computer's helper.
  defp capture_health(nil), do: CaptureHealth.status()
  defp capture_health(%Computer{}), do: :ok

  # What a session on a computer's screen carries: the computer, and the
  # platform its helper was built for, which a binding it cannot carry is
  # worded by.
  defp remote(nil), do: []

  defp remote(%Computer{} = computer) do
    [
      computer: %{device_id: computer.device_id, name: computer.name},
      sidecar_target: {:ok, sidecar_target(computer.platform)}
    ]
  end

  defp sidecar_target(:linux), do: "linux-x86_64"
  defp sidecar_target(_macos_or_unknown), do: "macos-aarch64"

  # A computer's screen is driven only from a turn the owner is in by every
  # measure the computer checks again (`Computers.Origin`).
  defp precheck_attended_turn(nil, _context), do: :ok

  defp precheck_attended_turn(%Computer{}, context) do
    origin = Origin.of(context)
    if Origin.attended?(origin), do: :ok, else: {:error, {:host_start_refused, origin}}
  end

  # The conversation's session drives one screen. Turning to another ends it
  # first, once no action is under way on it; while one is, the other screen
  # is refused by the name of the one it holds.
  defp same_screen(pid, value, {key, config, context, opts}) do
    value = if is_map(value), do: value, else: %{}
    wanted = Keyword.get(opts, :computer)

    cond do
      Map.get(value, :computer) == (wanted && wanted.device_id) ->
        {:ok, pid}

      Session.idle?(pid) ->
        _ = DynamicSupervisor.terminate_child(CuSupervisor.session_supervisor(), pid)
        start_session(key, config, context, opts)

      true ->
        {:error, {:screen_in_use, Map.get(value, :computer_name) || "this server"}}
    end
  catch
    # The session ended between the lookup and the question: there is none now.
    :exit, {reason, _call} when reason in [:noproc, :normal, :shutdown] ->
      start_session(key, config, context, opts)
  end

  # Another conversation holds this computer's screen. This machine's own is
  # arbitrated by its input seat (`InputOwner`) as it always was.
  defp screen_free(_key, nil), do: :ok

  defp screen_free(key, %Computer{device_id: device_id, name: name}) do
    holders =
      Registry.select(CuSupervisor.registry(), [
        {{:"$1", :_, %{computer: device_id}}, [], [:"$1"]}
      ])

    case Enum.reject(holders, &(&1 == key)) do
      [] -> :ok
      [holder | _more] -> {:error, {:screen_held, name, holder}}
    end
  end

  # Fail closed by default: a turn must EXPLICITLY declare an attended origin
  # (`:interactive`/`:voice`) to start or drive a host session. Anything that never
  # set `:computer_use_origin` — a scheduled job, an unforeseen call path — is treated as
  # `:unattended` and refused in host mode (§7.6), never silently granted control.
  defp origin(context), do: Map.get(context, :computer_use_origin, :unattended)

  defp conversation_key(context), do: Map.fetch!(context, :conversation_key)
end
