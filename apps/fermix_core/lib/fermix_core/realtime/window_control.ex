defmodule FermixCore.Realtime.WindowControl do
  @moduledoc """
  Window control in a call (M119 sections 04, 06 and 08; Realtime v7): the
  offer, the owner's list of windows, and the scope that controls the one
  they picked, held by the call's own session process. `LiveSessionServer`
  and `GrokSessionServer` keep one of these each and hand it every ask and
  every message tagged `:window_control`; this module is the one
  implementation of both.

  **The offer** is decided once, as `call_ready` goes out (`decide/1`): the
  Mac's own call (`Endpoint.window_control?/1`) whose client said at version
  7 that it has the picker (`CallClient` passes `window_control: true`), on
  macOS, Computer Use on and not looking only in a build whose surface policy
  admits a window (`Tools.ComputerTask.offered?/2`), and a helper that can
  bind a window by its controls alone with its indicator on screen
  (`Background.semantic?/1` over `HelperActions.window_binding/1`): control
  binds semantic and captures nothing, and has no visual binding to fall back
  on, so a helper that binds visual only (X11, a macOS without the private
  window-id function) is not offered. Nothing polls Computer Use while it
  stands: applying a Computer Use change pushes it to every task-engine call
  (`Realtime.SessionSupervisor.computer_use_changed/1`), and
  `computer_use_changed/2` reads it again. Turned off, or to look only, it
  withdraws the offer for the rest of the call and ends control
  `computer_use_off`. An offer withheld is logged once, with its reason.

  **The asks** (`ask/3`) are the client's `window_list` and `window_control`,
  answered one at a time in order, each with exactly one frame. A list is a
  fresh helper read (`ComputerUse.WindowPicker.list/1`); its ids are minted
  for that list alone, under a random prefix of the call's own, and mapped
  back to the helper's window ids only here.
  `on` binds the window through the scope's own session
  (`WindowPicker.bind/1`, S1b's `SessionManager.ensure_scope/3`), refused
  `busy` while a task is running or waiting, as it is asked and again as its
  bind is done (the window just bound then let go); a second `on` swaps, the old
  window let go first; `off` ends it. The helper's work runs in tasks, so the
  session process never waits on the helper and answers every call meanwhile;
  a list or a bind not done within its deadline is answered
  `helper_unavailable` well inside the app's 5 s wait.

  **The endings**: asked (`ended`), the badge's Stop (`stopped`, the scope's
  session ends `{:shutdown, :operator_stopped}`), Computer Use turned off
  (`computer_use_off`), a session that ended any other way
  (`helper_unavailable`), and the window going away under a task
  (`window_closed/1`, which the call's task path calls). Each sends
  `window_control` with `on: false` and its reason. The call's own end ends
  control first and says nothing (`end_call/1`).

  **One closed set of reasons** (`reasons/0`), each with the sentence the
  voice says for it (`sentence/1`), the wording provisional and the owner's.

  **Titles stay in memory.** A window's title reaches the client's frame and
  the target this module holds while control is on, and nothing else: no log
  line, no telemetry, no crash report (`printable/1`, `printable_message/1`).
  """

  require Logger

  alias FermixCore.ComputerTask.SurfacePolicy
  alias FermixCore.ComputerUse.Background
  alias FermixCore.ComputerUse.Config, as: ComputerUseConfig
  alias FermixCore.ComputerUse.HelperActions
  alias FermixCore.ComputerUse.WindowPicker
  alias FermixCore.Realtime.Endpoint
  alias FermixCore.Realtime.Protocol
  alias FermixCore.Tools.ComputerTask

  # Provisional, the owner's to word: what the voice says for each reason.
  # The Mac app spec's sentences (its section 07), so the app and the voice
  # call the feature the same thing. In the order the wire's schema lists
  # the reasons.
  @sentences [
    ended: "Window control ended.",
    window_gone: "That window is no longer open. Choose again.",
    app_not_approved: "Fermix can't control that app yet.",
    busy: "Finish or cancel the running task first.",
    window_closed: "The window closed, so window control ended.",
    stopped: "You stopped Fermix in that window.",
    computer_use_off: "Computer Use was turned off, so window control ended.",
    helper_unavailable: "Fermix can't control windows right now.",
    screen_recording_missing: "Computer Use needs Screen Recording to list windows."
  ]
  @reasons Keyword.keys(@sentences)

  # Asks waiting behind the one being answered; past it an ask is answered at
  # once. A person clicking a menu never gets near it.
  @max_queued 4
  # Inside the app's 5 s wait, so the answer to an ask taken up at once
  # reaches it first.
  @list_deadline_ms 4_000
  @bind_deadline_ms 4_500

  defstruct asked?: false,
            offer: :undecided,
            scope: nil,
            call_id: nil,
            prefix: nil,
            picks: 0,
            lists: 0,
            ids: %{},
            control: nil,
            op: nil,
            queue: [],
            deps: %{}

  @type reason ::
          :ended
          | :window_gone
          | :app_not_approved
          | :busy
          | :window_closed
          | :stopped
          | :computer_use_off
          | :helper_unavailable
          | :screen_recording_missing

  @typedoc "The client's asks: the list, a window by its list id, or the end."
  @type ask :: :list | {:on, String.t()} | :off

  @typedoc "Whether the call offers control, decided at `call_ready`."
  @type offer ::
          :undecided
          | :offered
          | {:withheld, reason() | :not_asked}
          | {:withdrawn, reason()}
          | :ended

  @type target :: %{app: String.t(), title: String.t()}

  @type t :: %__MODULE__{
          asked?: boolean(),
          offer: offer(),
          scope: String.t() | nil,
          call_id: String.t() | nil,
          prefix: String.t() | nil,
          picks: non_neg_integer(),
          lists: non_neg_integer(),
          ids: %{String.t() => integer()},
          control: map() | nil,
          op: map() | nil,
          queue: [ask() | {:release, reason() | nil}],
          deps: map()
        }

  @doc "Every reason window control is refused or ends with."
  @spec reasons() :: [reason()]
  def reasons, do: @reasons

  @doc "The sentence the voice says for `reason` (provisional, the owner's)."
  @spec sentence(reason()) :: String.t()
  def sentence(reason) when reason in @reasons, do: Keyword.fetch!(@sentences, reason)

  @typedoc "The scope a window is controlled under: its key and its session."
  @type scope :: %{scope: String.t(), session: pid()}

  @doc """
  The scope while control is on, for the call's tasks (`CallTasks`): the
  scope's key and the session that holds the window. `nil` while control is
  off, as soon as a window is let go and before its release is done.
  """
  @spec scope(t()) :: scope() | nil
  def scope(%__MODULE__{control: nil}), do: nil

  def scope(%__MODULE__{control: %{session: session}, scope: scope}),
    do: %{scope: scope, session: session}

  @doc """
  The call's window control, before `call_ready`. `:endpoint`, `:scope` (the
  call's UUID: one scope per call, whichever window it controls) and
  `:call_id` are required; `:window_control` is the client's ask
  (`CallClient`), and `:window_control_deps` a test's seams.
  """
  @spec new(keyword()) :: t()
  def new(opts) when is_list(opts) do
    endpoint = Keyword.fetch!(opts, :endpoint)
    scope = Keyword.fetch!(opts, :scope)
    call_id = Keyword.fetch!(opts, :call_id)
    true = is_binary(scope) and is_binary(call_id)

    %__MODULE__{
      asked?:
        Keyword.get(opts, :window_control, false) == true and Endpoint.window_control?(endpoint),
      scope: scope,
      call_id: call_id,
      # Each call's ids start with a random prefix of their own, so an id an
      # earlier call sent never picks a window in this one.
      prefix: Base.encode16(:crypto.strong_rand_bytes(4), case: :lower),
      deps: deps(Keyword.get(opts, :window_control_deps, []))
    }
  end

  defp deps(overrides) do
    defaults = %{
      computer_use: &ComputerUseConfig.current/0,
      binding: &HelperActions.window_binding/0,
      policy: SurfacePolicy,
      macos?: match?({:unix, :darwin}, :os.type()),
      driver: nil,
      task_supervisor: FermixCore.TaskSupervisor,
      # A test reads each timer's token from the state and delivers it.
      list_deadline_ms: @list_deadline_ms,
      bind_deadline_ms: @bind_deadline_ms
    }

    overrides = Map.new(overrides)

    case Map.keys(overrides) -- Map.keys(defaults) do
      [] -> Map.merge(defaults, overrides)
      unknown -> raise ArgumentError, "unknown window control deps: #{inspect(unknown)}"
    end
  end

  @doc """
  Whether a call offers window control, from its facts: `:offered`, or why
  not. `:not_asked` is a client that did not ask, which hears nothing of it.
  """
  @spec offer(map()) :: :offered | {:withheld, reason() | :not_asked}
  def offer(%{asked?: false}), do: {:withheld, :not_asked}
  def offer(%{macos?: false}), do: {:withheld, :helper_unavailable}

  def offer(%{computer_use: %ComputerUseConfig{} = computer_use, policy: policy} = facts) do
    case ComputerTask.unoffered(computer_use, policy) do
      :computer_use_off ->
        {:withheld, :computer_use_off}

      :no_surface ->
        {:withheld, :app_not_approved}

      nil ->
        if Background.semantic?(facts.binding),
          do: :offered,
          else: {:withheld, :helper_unavailable}
    end
  end

  @doc """
  Decide the offer as `call_ready` goes out: `call_ready`'s `window_control`,
  `true` when offered and `nil` (absent) otherwise. Asked again, it answers
  what was decided.
  """
  @spec decide(t()) :: {t(), true | nil}
  def decide(%__MODULE__{offer: :undecided, asked?: false} = wc),
    do: {%{wc | offer: {:withheld, :not_asked}}, nil}

  def decide(%__MODULE__{offer: :undecided} = wc) do
    facts = facts(wc)

    case offer(facts) do
      :offered ->
        {%{wc | offer: :offered}, true}

      {:withheld, reason} ->
        Logger.info(
          "voice: window control is not offered on this call (#{withheld(reason, facts)})"
        )

        {%{wc | offer: {:withheld, reason}}, nil}
    end
  end

  def decide(%__MODULE__{offer: :offered} = wc), do: {wc, true}
  def decide(%__MODULE__{} = wc), do: {wc, nil}

  # The reason, and for a helper that cannot take control which of its facts
  # failed: not macOS, no window binding, no badge, or no binding by controls
  # alone. Fixed words only; nothing of any window.
  defp withheld(:helper_unavailable, %{macos?: false}), do: "helper_unavailable: not macOS"

  defp withheld(:helper_unavailable, %{binding: binding}) do
    case Background.unavailable_reason(binding) do
      nil -> "helper_unavailable: binds no window by its controls alone"
      :no_targets -> "helper_unavailable: binds no window"
      badge -> "helper_unavailable: #{badge}"
    end
  end

  defp withheld(reason, _facts), do: Atom.to_string(reason)

  defp facts(wc) do
    %{
      asked?: wc.asked?,
      macos?: wc.deps.macos?,
      computer_use: wc.deps.computer_use.(),
      policy: wc.deps.policy,
      binding: wc.deps.binding.()
    }
  end

  @doc """
  One ask from the client, with whether a task is running or waiting: the
  frames to send now. An ask that comes while another is being answered
  waits its turn and is answered then.
  """
  @spec ask(t(), ask(), boolean()) :: {t(), [map()]}
  def ask(%__MODULE__{} = wc, ask, busy?) when is_boolean(busy?) do
    true = valid_ask?(ask)

    cond do
      wc.op == nil -> run(wc, ask, busy?)
      length(wc.queue) >= @max_queued -> {wc, [refusal(wc, ask, :helper_unavailable)]}
      true -> {%{wc | queue: wc.queue ++ [ask]}, []}
    end
  end

  defp valid_ask?(:list), do: true
  defp valid_ask?(:off), do: true
  defp valid_ask?({:on, id}), do: is_binary(id) and id != ""
  defp valid_ask?(_other), do: false

  @doc """
  A message tagged `:window_control` the session process received (a task's
  result, its deadline, its monitor, the scope session's monitor), with
  whether a task is running or waiting: the frames to send.
  """
  @spec message(t(), tuple(), boolean()) :: {t(), [map()]}
  def message(
        %__MODULE__{op: %{token: token}} = wc,
        {:window_control, {:done, token, result}},
        busy?
      ) do
    {wc, frames} = finish(clear_op(wc), wc.op, result, busy?)
    drain(wc, busy?, frames)
  end

  def message(%__MODULE__{op: %{token: token}} = wc, {:window_control, {:deadline, token}}, busy?) do
    Logger.warning("voice: window control's #{wc.op.kind} was not done in time; it is given up")
    give_up(wc, busy?)
  end

  def message(
        %__MODULE__{op: %{monitor: ref}} = wc,
        {:window_control, ref, :process, _pid, why},
        busy?
      ) do
    Logger.warning(
      "voice: window control's #{wc.op.kind} ended with no answer (#{describe(why)})"
    )

    give_up(wc, busy?)
  end

  def message(
        %__MODULE__{control: %{monitor: ref}} = wc,
        {:window_control, ref, :process, _pid, why},
        _busy?
      ),
      do: ended_by_itself(%{wc | control: nil}, ended_by(why))

  # A stale result or deadline, or a monitor already let go.
  def message(%__MODULE__{} = wc, _message, _busy?), do: {wc, []}

  @doc """
  Computer Use's settings changed (pushed to the call by the config's apply):
  read them again. Turned off, or to look only, the offer is withdrawn for
  the rest of the call; anything else changes nothing, and an offer once
  withheld is never made mid-call.
  """
  @spec computer_use_changed(t(), boolean()) :: {t(), [map()]}
  def computer_use_changed(%__MODULE__{offer: :offered} = wc, busy?) when is_boolean(busy?) do
    if ComputerTask.offered?(wc.deps.computer_use.(), wc.deps.policy),
      do: {wc, []},
      else: withdraw(wc, busy?)
  end

  def computer_use_changed(%__MODULE__{} = wc, busy?) when is_boolean(busy?), do: {wc, []}

  @doc """
  The controlled window went away under a task (the task path calls this on
  an outcome's `:target_lost`): control ends `window_closed`.
  """
  @spec window_closed(t(), boolean()) :: {t(), [map()]}
  def window_closed(%__MODULE__{control: nil} = wc, _busy?), do: {wc, []}

  def window_closed(%__MODULE__{} = wc, busy?) do
    wc = %{let_go(wc) | queue: [{:release, :window_closed} | wc.queue]}
    if wc.op == nil, do: drain(wc, busy?, []), else: {wc, []}
  end

  @doc """
  The call ends: control ends first and silently, the scope's session gone
  before this returns, nothing left for the next call. Idempotent.
  """
  @spec end_call(t()) :: t()
  def end_call(%__MODULE__{offer: offer} = wc) when offer in [:offered] or is_tuple(offer) do
    wc = wc |> abort_op() |> let_go()
    if released?(wc.offer), do: :ok = WindowPicker.release(wc.scope)
    %{wc | offer: :ended, queue: [], ids: %{}}
  end

  def end_call(%__MODULE__{} = wc), do: %{wc | offer: :ended}

  # A scope could have been opened only under an offer.
  defp released?(:offered), do: true
  defp released?({:withdrawn, _reason}), do: true
  defp released?({:withheld, _reason}), do: false

  @doc "This state as a crash report may print it: no window's title."
  @spec printable(t()) :: map()
  def printable(%__MODULE__{} = wc) do
    control = wc.control && %{wc.control | target: :redacted}
    %{wc | ids: {:windows, map_size(wc.ids)}, control: control}
  end

  @doc "A message as a crash report may print it: a list's or a bind's result redacted."
  @spec printable_message(term()) :: term()
  def printable_message({:window_control, {:done, token, _result}}),
    do: {:window_control, {:done, token, :redacted}}

  def printable_message(message), do: message

  @doc "The `window_list` frame: the windows of one list, or why there is none."
  @spec list_frame([%{id: String.t(), app: String.t(), title: String.t()}] | reason()) :: map()
  def list_frame(windows) when is_list(windows), do: %{type: "window_list", windows: windows}

  def list_frame(reason) when reason in @reasons,
    do: %{type: "window_list", reason: Atom.to_string(reason)}

  @doc """
  The `window_control` frame, the whole truth: `on` with the target, plus the
  reason an ask to swap was refused, or `off` with its reason.
  """
  @spec control_frame(target() | nil, reason() | nil) :: map()
  def control_frame(nil, reason) when reason in @reasons,
    do: %{type: "window_control", on: false, reason: Atom.to_string(reason)}

  def control_frame(%{app: app, title: title}, nil) when is_binary(app) and is_binary(title),
    do: %{type: "window_control", on: true, target: %{app: app, title: title}}

  def control_frame(%{} = target, reason) when reason in @reasons,
    do: Map.put(control_frame(target, nil), :reason, Atom.to_string(reason))

  # --- asks ---------------------------------------------------------------------------

  defp run(wc, {:release, ending}, _busy?), do: start(wc, :end, nil, %{ending: ending})
  defp run(%{offer: :offered} = wc, ask, busy?), do: offered(wc, ask, busy?)
  defp run(wc, ask, _busy?), do: {wc, [refusal(wc, ask, closed_by(wc.offer))]}

  defp closed_by({:withheld, :not_asked}), do: :helper_unavailable
  defp closed_by({:withheld, reason}), do: reason
  defp closed_by({:withdrawn, reason}), do: reason
  defp closed_by(_undecided_or_ended), do: :helper_unavailable

  defp offered(wc, :list, _busy?), do: start(wc, :list, :list, %{})

  defp offered(%{control: nil} = wc, :off, _busy?), do: {wc, [control_frame(nil, :ended)]}
  defp offered(wc, :off, _busy?), do: start(let_go(wc), :end, :off, %{ending: :ended})

  defp offered(wc, {:on, _id} = ask, true), do: busy(wc, ask, :asked)

  defp offered(wc, {:on, id} = ask, false) do
    case Map.fetch(wc.ids, id) do
      :error -> {wc, [refusal(wc, ask, :window_gone)]}
      {:ok, helper_id} -> pick(wc, helper_id)
    end
  end

  # The window already controlled stays controlled; another is a swap, the
  # old one let go first, inside the bind.
  defp pick(%{control: %{helper_id: helper_id}} = wc, helper_id),
    do: {wc, [control_frame(wc.control.target, nil)]}

  defp pick(wc, helper_id) do
    wc = %{let_go(wc) | picks: wc.picks + 1}
    start(wc, :bind, {:on, helper_id}, %{helper_id: helper_id})
  end

  # Control starts only with both task slots empty (M119 §06), checked as a
  # pick is asked for and again as its bind is done: no window is controlled
  # while one is being bound, so a task the voice raised meanwhile ran as
  # ordinary work. Refused as it is asked, the window controlled stays; as
  # its bind is done, the window just bound is let go, as a swap's old one
  # already was, and control is off.
  defp busy(wc, ask, :asked), do: {wc, [refusal(wc, ask, :busy)]}

  defp busy(wc, ask, :bound),
    do: {%{wc | queue: [{:release, nil} | wc.queue]}, [refusal(wc, ask, :busy)]}

  defp refusal(_wc, :list, reason), do: list_frame(reason)
  defp refusal(%{control: nil}, _ask, reason), do: control_frame(nil, reason)
  defp refusal(%{control: control}, _ask, reason), do: control_frame(control.target, reason)

  # --- the helper's work, one task at a time --------------------------------------------

  defp start(wc, kind, ask, extra) do
    token = make_ref()
    work = work(wc, kind, extra)
    server = self()
    send_result = fn -> send(server, {:window_control, {:done, token, work.()}}) end

    case Task.Supervisor.start_child(wc.deps.task_supervisor, send_result) do
      {:ok, pid} ->
        op =
          Map.merge(extra, %{
            kind: kind,
            ask: ask,
            token: token,
            pid: pid,
            monitor: Process.monitor(pid, tag: :window_control),
            timer: deadline(wc.deps, kind, token)
          })

        {%{wc | op: op}, []}

      {:error, reason} ->
        Logger.warning("voice: window control could not start its #{kind}: #{describe(reason)}")
        {wc, unanswered(wc, ask)}
    end
  end

  defp work(wc, :list, _extra) do
    opts = [driver: wc.deps.driver, policy: wc.deps.policy]
    fn -> WindowPicker.list(opts) end
  end

  defp work(wc, :bind, %{helper_id: helper_id}) do
    opts = [
      config: wc.deps.computer_use.(),
      scope: wc.scope,
      owner: self(),
      window_id: helper_id,
      turn: "#{wc.call_id}:window_control:#{wc.picks}",
      call_id: wc.call_id,
      driver: wc.deps.driver,
      policy: wc.deps.policy
    ]

    # Every bind lets the scope go first, whatever this state believes: a
    # swap's old window, a session a given-up bind started after its deadline,
    # or one a swap that could not start left behind. One path, so the next
    # pick heals any of them.
    fn ->
      :ok = WindowPicker.release(wc.scope)
      WindowPicker.bind(opts)
    end
  end

  defp work(wc, :end, _extra), do: fn -> WindowPicker.release(wc.scope) end

  defp deadline(deps, :list, token), do: deadline_in(deps.list_deadline_ms, token)
  defp deadline(deps, :bind, token), do: deadline_in(deps.bind_deadline_ms, token)

  # Letting a window go is never given up: the scope's key must be free
  # before the next pick.
  defp deadline(_deps, :end, _token), do: nil

  defp deadline_in(ms, token),
    do: {Process.send_after(self(), {:window_control, {:deadline, token}}, ms), token}

  defp finish(wc, %{kind: :list}, {:ok, windows}, _busy?) do
    lists = wc.lists + 1
    numbered = Enum.with_index(windows, 1)
    ids = Map.new(numbered, fn {window, n} -> {list_id(wc, lists, n), window.helper_id} end)

    shown =
      Enum.map(numbered, fn {window, n} ->
        %{id: list_id(wc, lists, n), app: window.app, title: window.title}
      end)

    {%{wc | lists: lists, ids: ids}, [list_frame(shown)]}
  end

  defp finish(wc, %{kind: :list}, {:error, reason}, _busy?),
    do: {%{wc | ids: %{}}, [list_frame(reason)]}

  # Not handled: the badge's Stop landing after the bind's task answered and
  # before this monitor is set. The session is then already gone, so the
  # monitor fires at once with `:noproc` and control ends
  # `helper_unavailable` rather than `stopped`; the window is let go either
  # way, and only the reason the voice says differs.
  defp finish(
         wc,
         %{kind: :bind, helper_id: helper_id},
         {:ok, %{session: session, target: target}},
         false
       ) do
    monitor = Process.monitor(session, tag: :window_control)
    control = %{session: session, monitor: monitor, target: target, helper_id: helper_id}
    {%{wc | control: control}, [control_frame(target, nil)]}
  end

  defp finish(wc, %{kind: :bind, ask: ask}, {:ok, _bound}, true), do: busy(wc, ask, :bound)

  defp finish(wc, %{kind: :bind}, {:error, reason}, _busy?),
    do: {wc, [control_frame(nil, reason)]}

  defp finish(wc, %{kind: :end, ending: nil}, :ok, _busy?), do: {wc, []}

  defp finish(wc, %{kind: :end, ending: ending}, :ok, _busy?),
    do: {wc, [control_frame(nil, ending)]}

  # The wire bounds an id (`Protocol.window_id_max_bytes/0`): eight hex
  # characters, the list's number and the window's leave it ample room.
  defp list_id(wc, list, n) do
    id = "#{wc.prefix}-#{list}-#{n}"
    true = byte_size(id) <= Protocol.window_id_max_bytes()
    id
  end

  # A task that did not answer in time, or ended without answering: its ask
  # is answered `helper_unavailable`, and a bind's half-opened scope let go.
  defp give_up(%{op: op} = wc, busy?) do
    wc = abort_op(wc)
    wc = if op.kind == :bind, do: %{wc | queue: [{:release, nil} | wc.queue]}, else: wc
    drain(wc, busy?, unanswered(wc, op.ask))
  end

  defp unanswered(_wc, nil), do: []
  defp unanswered(wc, :list), do: [refusal(wc, :list, :helper_unavailable)]
  defp unanswered(wc, ask), do: [refusal(wc, ask, :helper_unavailable)]

  defp drain(%{op: nil, queue: [next | rest]} = wc, busy?, frames) do
    {wc, more} = run(%{wc | queue: rest}, next, busy?)
    drain(wc, busy?, frames ++ more)
  end

  defp drain(wc, _busy?, frames), do: {wc, frames}

  defp clear_op(%{op: op} = wc) do
    Process.demonitor(op.monitor, [:flush])
    cancel_timer(op.timer)
    %{wc | op: nil}
  end

  defp abort_op(%{op: nil} = wc), do: wc

  defp abort_op(%{op: op} = wc) do
    Process.exit(op.pid, :kill)
    clear_op(wc)
  end

  defp cancel_timer({timer, _token}), do: Process.cancel_timer(timer)
  defp cancel_timer(nil), do: false

  # --- control's own end ----------------------------------------------------------------

  defp let_go(%{control: nil} = wc), do: wc

  defp let_go(%{control: control} = wc) do
    Process.demonitor(control.monitor, [:flush])
    %{wc | control: nil}
  end

  # The badge's Stop ends the scope's session saying so; any other end of a
  # session nobody asked to end is the helper's.
  defp ended_by({:shutdown, :operator_stopped}), do: :stopped

  defp ended_by(why) do
    Logger.warning("voice: the controlled window's session ended (#{describe(why)})")
    :helper_unavailable
  end

  defp ended_by_itself(wc, reason) do
    Logger.info("voice: window control ended (#{reason})")
    {wc, [control_frame(nil, reason)]}
  end

  # --- the offer withdrawn ---------------------------------------------------------------

  # Computer Use turned off, or to look only: the offer goes for the rest of
  # the call. A list or a bind being read is given up and answered so; a
  # release running or waiting goes on and says its own ending; control, if
  # on, ends `computer_use_off` once its window is let go. The asks waiting
  # keep their turn and are answered `computer_use_off` when it comes.
  defp withdraw(wc, busy?) do
    Logger.info("voice: Computer Use is off, so window control is withdrawn for this call")
    {wc, frames, half_open} = give_up_reading(wc)
    ending = if wc.control != nil, do: [{:release, :computer_use_off}], else: []
    queue = ending ++ half_open ++ wc.queue
    wc = %{let_go(wc) | offer: {:withdrawn, :computer_use_off}, queue: queue}
    drain(wc, busy?, frames)
  end

  defp give_up_reading(%{op: %{kind: kind, ask: ask}} = wc) when kind in [:list, :bind] do
    wc = abort_op(wc)
    half_open = if kind == :bind, do: [{:release, nil}], else: []
    {wc, [refusal(wc, ask, :computer_use_off)], half_open}
  end

  defp give_up_reading(wc), do: {wc, [], []}

  # What a log line may say of an exit: its word, never a term that could
  # carry a window's title.
  defp describe(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp describe({:shutdown, reason}) when is_atom(reason), do: "shutdown: #{reason}"
  defp describe({tag, _detail}) when is_atom(tag), do: Atom.to_string(tag)
  defp describe(_other), do: "an unexpected reason"
end
