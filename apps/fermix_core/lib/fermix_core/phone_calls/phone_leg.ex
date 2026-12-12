defmodule FermixCore.PhoneCalls.PhoneLeg do
  @moduledoc """
  The telephone of one call Fermix places itself: the GenServer that owns the
  `fermix-sip` helper process for that call, holds it to `PhoneLeg.Protocol`,
  and tells its owner what the call does.

  One leg is one helper process is one call, and neither is ever restarted: a
  leg whose helper is gone has told its owner so and stopped.

  ## Lifetime

  `start_link/1` plans the spawn in the caller's own process and refuses at
  once, starting nothing, when this build carries no helper (`:helper_missing`)
  or macOS has no `disclaim` shim to spawn it through
  (`{:disclaim_shim_missing, message}`). A helper file that is there but cannot
  be run is `{:spawn_failed, reason}`. A caller holding any of the three knows
  nothing was dialed.

  The helper runs with no arguments and an empty environment, in its own
  process group, and on macOS through the `disclaim` exec shim, so it is its
  own TCC responsible process. Its stdin and stdout are the control channel;
  its stderr is not read.

  The leg is linked to the process that starts it, monitors its owner (the
  same process, for a call's worker) and traps exits. Whenever it ends, for any
  reason, its port closes, and the end of the helper's stdin is its hang-up:
  the helper withdraws or ends the call and exits. A leg killed outright closes
  its port all the same. That is what bounds a call to the life of the engine
  that placed it.

  ## Messages to the owner

  Each is `{:phone_leg, leg, event}`, `leg` this process's pid, so a message
  from a leg the owner has let go is told apart:

    * `{:dialed, os_pid}`: the dial is written to the helper, whose OS process
      is `os_pid` (`nil` when it was gone before its pid was read): from here
      the helper holds the request, so a leg that goes down before `trying`
      may have placed the call, and one that goes down before `dialed` has
      not.
    * `{:trying, call_id}`: the call request left; from here the call may exist.
    * `:ringing`, `:answered`, `:no_media`.
    * `{:audio, pcmu}`: one 20 ms frame of what the called party's side sent,
      base64, one every 20 ms from `:answered` to the end of the call.
    * `{:key_sent, id}`, `{:key_failed, id, reason}`: the answer to `press/3`.
    * `{:failed, %{sent:, status:, reason:, detail:}}`: the request made no call.
    * `{:ended, %{by:, acknowledged:, duration_ms:}}`: the call is over.
    * `{:down, reason}`: exactly once, last, when the helper is gone; the leg
      then stops normally. `reason` is `:finished` (the helper exited 0 after
      `failed` or `ended`), `:not_dialed` (it exited 0 before any dial was
      written to it, as the protocol has it when its stdin ends first: no call
      was asked for), `{:helper_error, code, message}` (it reported an `error`,
      its last event, and exited 1) or `{:crashed, detail}`, any other end,
      after which the helper has not confirmed how the call ended
      (`t:crash/0`).

  The helper's `hello` and `log` are the leg's own. A `log` goes to Logger at
  its level, prefixed `fermix-sip:`, its control characters stripped, as they
  are from the helper's words in `failed` and `error`. Nothing may follow an
  `error`, and a call never answered lasted no time (an `ended` before
  `answered` has a `duration_ms` of 0): either broken is a protocol error.

  ## Ops

  Each op is checked in the caller's process by `PhoneLeg.Protocol`, and a
  value it refuses is `{:error, {:invalid, field}}` there, before the leg
  hears of it. The leg keeps the protocol's order, so a caller's mistake is
  answered here instead of being sent and ending the call as `bad_request`:

    * `dial/2` is taken once. Before the helper's `hello` it is held, and
      written when `hello` comes.
    * `play/2` and `clear/1` are casts, since a call plays a frame every 20 ms.
      Before `:answered` a frame is dropped and the leg warns, once; once the
      call is over, or the helper is ending, both are dropped without a word.
    * `press/3` before `:answered` is `{:error, :not_answered}`, and once the
      call is over `{:error, :ended}`.
    * `hangup/1` with no dial is `{:error, :not_dialed}`; behind a held dial it
      is held too; once the call is over it sends nothing.

  A write the helper's port is too busy to take means the helper stopped
  reading. The leg never waits on it: it ends the helper as `:not_reading`.

  ## Stopping

  `stop/1` asks the helper to hang up and waits for it to exit, without
  blocking the leg: the wait ends on the port's exit status or its EXIT, or
  after 7 s (the helper's own 5 s for the carrier to answer its hang-up, and
  2 s to exit), when the leg closes the port and kills the helper's process
  group. A helper that has placed no call is ended at once, but not before it
  has said `hello` or the 10 s hello wait has run out: until it has written a
  line it may not lead its own process group yet, and a group kill could miss
  it. The caller waits those 7 s, or 10 s, at most; a process that serves
  calls of its own ends a call with `hangup/1` and waits for `{:down, _}`
  instead.

  The leg bounds the helper too: no `hello` within 10 s, or no exit within 2 s
  of its last event (`failed`, `ended` or `error`), ends it.

  ## What it keeps

  The dial's password is kept only while the dial is held, in a
  `PhoneLeg.Dial` whose `inspect/1` leaves it out, and is gone once its line is
  written. `format_status/1`, which crash reports and `:sys.get_status/1` use,
  prints neither it nor any audio, and nothing here logs a credential, a
  number, a key or audio.

  The leg emits no telemetry of its own: the call's worker owns the call's.
  """

  use GenServer, restart: :temporary

  require Logger

  alias FermixCore.PhoneCalls.Call.Printable
  alias FermixCore.PhoneCalls.PhoneLeg.Dial
  alias FermixCore.PhoneCalls.PhoneLeg.Protocol
  alias FermixCore.ProcessGroup

  @hello_timeout_ms 10_000
  # The helper exits as soon as it has said its last event, and within 2 s of
  # an `error`.
  @exit_grace_ms 2_000
  # The helper's own 5 s for the carrier to answer its hang-up, and 2 s to exit.
  @stop_grace_ms 7_000
  # stop/1's own bound: the leg answers within its grace, or its hello wait,
  # from a timer it arms, so a caller still waiting after this waits on a fault.
  @stop_call_ms max(@stop_grace_ms, @hello_timeout_ms) + 10_000
  @shim_missing_message "macOS disclaim shim is not built — rebuild fermix (mix compile) or reinstall"

  @typedoc "Where the helper is in the call, as far as the leg has heard."
  @type phase :: :starting | :ready | :dialed | :trying | :ringing | :answered | :over

  @typedoc """
  How a helper ended off the protocol's terms: an exit status the protocol
  does not allow there, its port closing with no exit status, no `hello` in
  time, another `protocol_version`, a line that breaks the protocol (an event
  out of order, or an `ended` before `answered` that lasted), a helper that
  stopped reading, no exit after its last event, a helper that ignored
  `stop/1`'s hang-up past the grace and was killed, or the leg ending a helper
  that had placed no call (`stop/1`), or ending itself (its starter or owner
  gone, or a shutdown).
  """
  @type crash ::
          {:exited, non_neg_integer()}
          | {:port_closed, term()}
          | :no_hello
          | {:protocol_version, pos_integer()}
          | {:protocol_error,
             Protocol.decode_error()
             | {:unexpected, atom(), phase()}
             | {:invalid_field, :ended, :duration_ms}}
          | :not_reading
          | :no_exit
          | :killed
          | :stopped

  @type down_reason ::
          :finished
          | :not_dialed
          | {:helper_error, Protocol.error_code(), String.t()}
          | {:crashed, crash()}

  @typedoc "What the leg tells its owner, in `{:phone_leg, leg, event}`."
  @type event ::
          {:dialed, pos_integer() | nil}
          | {:trying, String.t()}
          | :ringing
          | :answered
          | {:audio, String.t()}
          | {:key_sent, String.t()}
          | {:key_failed, String.t(), Protocol.key_failure()}
          | :no_media
          | {:failed, Protocol.failed()}
          | {:ended, Protocol.ended()}
          | {:down, down_reason()}

  @typedoc "Why `start_link/1` started no helper."
  @type start_error ::
          :helper_missing | {:disclaim_shim_missing, String.t()} | {:spawn_failed, term()}

  @doc "Where a release carries the helper."
  @spec default_binary_path() :: Path.t()
  def default_binary_path,
    do: Application.app_dir(:fermix_core, "priv/sip_helper/bin/fermix-sip")

  @doc """
  Whether a leg can start here: the helper is in this build and, on macOS,
  the `disclaim` shim is too. It is the plan `start_link/1` makes, so a
  readiness check never offers a call the leg would then refuse. `opts` are
  `start_link/1`'s `:binary_path`, `:os_type` and `:shim_path`.
  """
  @spec available?(keyword()) :: boolean()
  def available?(opts \\ []) when is_list(opts), do: match?({:ok, _spawn}, plan(opts))

  @doc """
  Starts the helper for one call and links the leg to the caller.

  `:owner` (required) is the pid every message goes to. `:binary_path`
  defaults to `default_binary_path/0`. The rest are seams for a test:
  `:os_type` and `:shim_path` (the spawn plan's), `:hello_timeout_ms`,
  `:exit_grace_ms` and `:stop_grace_ms`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    owner = Keyword.fetch!(opts, :owner)
    unless is_pid(owner), do: raise(ArgumentError, "a phone leg's :owner is a pid")

    timeouts = %{
      hello: timeout!(opts, :hello_timeout_ms, @hello_timeout_ms),
      exit: timeout!(opts, :exit_grace_ms, @exit_grace_ms),
      stop: timeout!(opts, :stop_grace_ms, @stop_grace_ms)
    }

    with {:ok, spawn} <- plan(opts),
         do: GenServer.start_link(__MODULE__, {owner, spawn, timeouts})
  end

  @doc """
  Places the call. `:ok` once the dial is written, or held until the helper's
  `hello`; `{:error, :already_dialed}` for a second one, `{:error, :ended}`
  once the helper is ending or gone.
  """
  @spec dial(pid(), Dial.t()) :: :ok | {:error, :already_dialed | :ended | Protocol.refusal()}
  def dial(leg, %Dial{} = dial) when is_pid(leg) do
    with {:ok, _line} <- Protocol.dial(dial), do: call(leg, {:dial, dial}, {:error, :ended})
  end

  @doc "Plays one 20 ms frame to the called party (base64 of 160 bytes of PCMU)."
  @spec play(pid(), String.t()) :: :ok | {:error, {:invalid, :pcmu}}
  def play(leg, pcmu) when is_pid(leg) do
    with {:ok, line} <- Protocol.audio(pcmu), do: GenServer.cast(leg, {:play, line})
  end

  @doc "Drops every frame the helper holds and has not played yet."
  @spec clear(pid()) :: :ok
  def clear(leg) when is_pid(leg), do: GenServer.cast(leg, :clear)

  @doc """
  Sends one keypad key, named `id` in the `{:key_sent, id}` or
  `{:key_failed, id, reason}` that answers it.
  """
  @spec press(pid(), String.t(), String.t()) ::
          :ok | {:error, :not_answered | :ended | {:invalid, :id | :key}}
  def press(leg, id, key) when is_pid(leg) do
    with {:ok, line} <- Protocol.key(id, key), do: call(leg, {:press, line}, {:error, :ended})
  end

  @doc "Asks the helper to end the call. `:ok` also once it is over or the leg is gone."
  @spec hangup(pid()) :: :ok | {:error, :not_dialed}
  def hangup(leg) when is_pid(leg), do: call(leg, :hangup, :ok)

  @doc """
  Ends the helper and returns once it is gone (the moduledoc's Stopping),
  at once when the leg already is.
  """
  @spec stop(pid()) :: :ok
  def stop(leg) when is_pid(leg) do
    GenServer.call(leg, :stop, @stop_call_ms)
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal] -> :ok
  end

  # A leg that has stopped told its owner `{:down, _}` first; a request that
  # finds it gone is answered as the leg would have answered it then.
  defp call(leg, request, gone) do
    GenServer.call(leg, request)
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal] -> gone
  end

  @doc """
  The spawn target and argv: on macOS through the `disclaim` exec shim, so the
  helper is its own TCC responsible process (engine AGENTS.md); a missing shim
  refuses, there is no undisclaimed spawn. A deliberate copy of
  `FermixChannels.Mobile.Iroh.Helper.spawn_plan/3`, pinned by its own test.
  """
  @spec spawn_plan(Path.t(), {atom(), atom()}, Path.t() | nil) ::
          {:ok, {Path.t(), [String.t()]}} | {:error, {:disclaim_shim_missing, String.t()}}
  def spawn_plan(_binary_path, {:unix, :darwin}, nil),
    do: {:error, {:disclaim_shim_missing, @shim_missing_message}}

  def spawn_plan(binary_path, {:unix, :darwin}, shim) when is_binary(shim),
    do: {:ok, {shim, [binary_path]}}

  def spawn_plan(binary_path, _os_type, _shim), do: {:ok, {binary_path, []}}

  # -- callbacks -----------------------------------------------------------------

  @impl true
  def init({owner, {executable, args}, timeouts}) do
    Process.flag(:trap_exit, true)
    monitor = Process.monitor(owner)

    case open_port(executable, args) do
      {:ok, port, os_pid} ->
        {:ok, arm(new_state(owner, monitor, port, os_pid, timeouts), :hello)}

      {:error, reason} ->
        Process.demonitor(monitor, [:flush])
        {:error, reason}
    end
  end

  @impl true
  def handle_call({:dial, %Dial{} = dial}, _from, state) do
    {answer, state} = dial_op(state, dial)
    reply(answer, state)
  end

  def handle_call({:press, line}, _from, state) do
    {answer, state} = press_op(state, line)
    reply(answer, state)
  end

  def handle_call(:hangup, _from, state) do
    {answer, state} = hangup_op(state)
    reply(answer, state)
  end

  # Answered once the helper is gone (`finish/2`).
  def handle_call(:stop, from, state),
    do: noreply(stop_leg(%{state | stoppers: [from | state.stoppers]}))

  @impl true
  def handle_cast({:play, line}, state), do: noreply(play_op(state, line))
  def handle_cast(:clear, state), do: noreply(clear_op(state))

  @impl true
  def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port} = state),
    do: noreply(buffer(state, chunk))

  def handle_info({port, {:data, {:eol, chunk}}}, %{port: port} = state),
    do: noreply(line(state, chunk))

  def handle_info({port, {:exit_status, status}}, %{port: port} = state),
    do: noreply(finish(state, state.cause || exit_reason(state, status)))

  # A port that closed with no exit status (a write to a helper that stopped
  # reading fails with EPIPE) does not prove the helper is gone: its group is
  # killed. A port that exited reported its status first and is gone already.
  def handle_info({:EXIT, port, reason}, %{port: port} = state) when is_port(port) do
    kill_group(state.os_pid)
    noreply(finish(state, state.cause || {:crashed, {:port_closed, reason}}))
  end

  def handle_info({:timeout, ref, kind}, state) when is_reference(ref),
    do: noreply(timer(state, kind, ref))

  # With no owner nobody drives the call: `terminate/2` closes the port.
  def handle_info({:DOWN, monitor, :process, _owner, _reason}, %{monitor: monitor} = state),
    do: {:stop, :normal, state}

  # A closed port's last messages and a cancelled timer's.
  def handle_info(_late, state), do: noreply(state)

  # The helper's stdin ends with the port, and that is its hang-up; it is left
  # to end the call and exit on its own, as it is when the leg is killed.
  @impl true
  def terminate(_reason, %{down: nil} = state) do
    close(state.port)
    _state = finish(state, state.cause || {:crashed, :stopped})
    :ok
  end

  def terminate(_reason, _state), do: :ok

  @doc """
  The leg's status as a crash report or `:sys.get_status/1` prints it: a held
  dial as `:held`, a partial line as its size, the message in hand as its kind
  (an op line or a helper line carries audio or a key) and a crash reason by
  its codes (`Call.Printable.reason/1`).
  """
  @impl true
  def format_status(status) when is_map(status) do
    status
    |> Map.replace_lazy(:state, &printable/1)
    |> Map.replace_lazy(:message, &kind/1)
    |> Map.replace_lazy(:reason, &Printable.reason/1)
  end

  # -- the owner's ops -----------------------------------------------------------

  defp dial_op(%{dial: :none} = state, dial) do
    cond do
      not open?(state) -> {{:error, :ended}, state}
      state.phase == :starting -> {:ok, %{state | dial: dial}}
      true -> write_dial(state, dial)
    end
  end

  defp dial_op(state, _dial), do: {{:error, :already_dialed}, state}

  # The password leaves the leg with this line: the dial is forgotten either way.
  defp write_dial(state, dial) do
    {:ok, line} = Protocol.dial(dial)

    case write_answer(%{state | dial: :done}, line) do
      {:ok, state} -> {:ok, tell(%{state | phase: :dialed}, {:dialed, state.os_pid})}
      refused -> refused
    end
  end

  defp press_op(%{phase: :answered} = state, line) do
    if open?(state), do: write_answer(state, line), else: {{:error, :ended}, state}
  end

  defp press_op(state, _line) do
    if open?(state), do: {{:error, :not_answered}, state}, else: {{:error, :ended}, state}
  end

  defp hangup_op(%{dial: :none} = state), do: {{:error, :not_dialed}, state}
  defp hangup_op(%{dial: %Dial{}} = state), do: {:ok, %{state | hangup_held?: true}}

  defp hangup_op(state) do
    if open?(state), do: {:ok, write_op(state, Protocol.hangup())}, else: {:ok, state}
  end

  defp play_op(%{phase: :answered} = state, line) do
    if open?(state), do: write_op(state, line), else: state
  end

  defp play_op(%{phase: :over} = state, _line), do: state

  defp play_op(state, _line) do
    if open?(state), do: warn_early_audio(state), else: state
  end

  defp clear_op(%{phase: :answered} = state) do
    if open?(state), do: write_op(state, Protocol.clear()), else: state
  end

  defp clear_op(state), do: state

  # Whether the helper takes the owner's ops: the call is not over, the helper
  # reported no error, and the leg is not ending it.
  defp open?(state) do
    state.phase != :over and is_nil(state.error) and is_nil(state.cause) and
      state.stoppers == [] and not Map.has_key?(state.timers, :stop)
  end

  defp warn_early_audio(%{warned?: true} = state), do: state

  defp warn_early_audio(state) do
    Logger.warning("phone leg dropped audio played before the call was answered")
    %{state | warned?: true}
  end

  # An op the owner hears the outcome of, and one it does not.
  defp write_answer(state, line) do
    case write(state.port, line) do
      :ok -> {:ok, state}
      :closed -> {{:error, :ended}, state}
      :busy -> {{:error, :ended}, kill(state, :not_reading)}
    end
  end

  defp write_op(state, line) do
    case write(state.port, line) do
      :busy -> kill(state, :not_reading)
      _written_or_closed -> state
    end
  end

  # One line to the helper. A port too busy to take it holds a helper that has
  # stopped reading, and waiting for it would block the leg, so the write is
  # not waited for. A closed port's exit is already on its way to the leg.
  defp write(port, line) do
    if Port.command(port, line, [:nosuspend]), do: :ok, else: :busy
  rescue
    ArgumentError -> :closed
  end

  # -- the helper's lines --------------------------------------------------------

  # The rest of a line already refused as too long is skipped to its end.
  defp buffer(%{acc: :skip} = state, _chunk), do: state

  defp buffer(state, chunk) do
    acc = state.acc <> chunk

    if byte_size(acc) > Protocol.max_line_bytes(),
      do: crash(%{state | acc: :skip}, {:protocol_error, :line_too_long}),
      else: %{state | acc: acc}
  end

  defp line(%{acc: :skip} = state, _chunk), do: %{state | acc: ""}

  defp line(state, chunk) do
    text = state.acc <> chunk
    state = %{state | acc: ""}

    case Protocol.decode_event(text) do
      {:ok, event} -> event(state, event)
      {:error, reason} -> crash(state, {:protocol_error, reason})
    end
  end

  defp event(state, event) do
    cond do
      not allowed?(state, event) ->
        crash(state, {:protocol_error, {:unexpected, name(event), state.phase}})

      lasted_unanswered?(state, event) ->
        crash(state, {:protocol_error, {:invalid_field, :ended, :duration_ms}})

      true ->
        apply_event(state, event)
    end
  end

  defp name(event) when is_atom(event), do: event
  defp name(event) when is_tuple(event), do: elem(event, 0)

  # The protocol's order: `hello` first, the call's events in their sequence,
  # each that is sent once only once, `log` and `error` any time between
  # `hello` and the last event, and nothing after `failed`, `ended` or `error`.
  defp allowed?(%{error: {_code, _message}}, _event), do: false
  defp allowed?(state, {:hello, _version, _helper}), do: state.phase == :starting
  defp allowed?(%{phase: phase}, _event) when phase in [:starting, :over], do: false
  defp allowed?(state, {:error, _code, _message}), do: is_nil(state.error)
  defp allowed?(_state, {:log, _level, _message}), do: true
  defp allowed?(state, {:trying, _call_id}), do: state.phase == :dialed
  defp allowed?(state, :ringing), do: state.phase == :trying
  defp allowed?(state, :answered), do: state.phase in [:trying, :ringing]
  defp allowed?(state, {:failed, _fields}), do: state.phase in [:dialed, :trying, :ringing]

  defp allowed?(state, {:ended, _fields}),
    do: state.phase in [:dialed, :trying, :ringing, :answered]

  defp allowed?(state, :no_media), do: state.phase == :answered and not state.no_media?
  defp allowed?(state, _during_the_call), do: state.phase == :answered

  # An answer that crossed the hang-up ends a call never answered, with a
  # `duration_ms` of 0: one that lasted is at odds with the leg's own order.
  defp lasted_unanswered?(%{phase: phase}, {:ended, %{duration_ms: duration}}),
    do: phase != :answered and duration > 0

  defp lasted_unanswered?(_state, _event), do: false

  defp apply_event(state, {:hello, version, _helper}) do
    state = cancel(state, :hello)

    cond do
      version != Protocol.protocol_version() -> crash(state, {:protocol_version, version})
      state.stoppers != [] -> wind_down(%{state | phase: :ready})
      true -> hello(state)
    end
  end

  defp apply_event(state, {:trying, _call_id} = event), do: tell(%{state | phase: :trying}, event)
  defp apply_event(state, :ringing), do: tell(%{state | phase: :ringing}, :ringing)
  defp apply_event(state, :answered), do: tell(%{state | phase: :answered}, :answered)
  defp apply_event(state, :no_media), do: tell(%{state | no_media?: true}, :no_media)

  defp apply_event(state, {:failed, fields}) do
    %{state | phase: :over}
    |> tell({:failed, %{fields | detail: clean(fields.detail)}})
    |> arm(:exit)
  end

  defp apply_event(state, {:ended, _fields} = event),
    do: %{state | phase: :over} |> tell(event) |> arm(:exit)

  defp apply_event(state, {:log, level, message}) do
    Logger.log(if(level == :warn, do: :warning, else: :info), "fermix-sip: #{clean(message)}")
    state
  end

  defp apply_event(state, {:error, code, message}),
    do: arm(%{state | error: {code, clean(message)}}, :exit)

  defp apply_event(state, event), do: tell(state, event)

  # A held dial goes out once the helper is ready, and a hang-up held behind
  # it right after.
  defp hello(%{dial: %Dial{} = dial} = state) do
    {_answer, state} = write_dial(%{state | phase: :ready}, dial)

    if state.hangup_held? and state.phase == :dialed,
      do: write_op(state, Protocol.hangup()),
      else: state
  end

  defp hello(state), do: %{state | phase: :ready}

  defp tell(state, event) do
    send(state.owner, {:phone_leg, self(), event})
    state
  end

  # Helper text is the helper's, never the daemon's: control characters go
  # before it reaches a log line or the owner.
  defp clean(text), do: String.replace(text, ~r/[\x00-\x1F\x7F-\x9F]/u, " ")

  # -- ending --------------------------------------------------------------------

  # A helper that has said nothing yet may not lead its process group yet: the
  # forked child makes itself the leader only just before it runs the helper,
  # so a group kill now could miss it. It is ended once it says `hello`, or
  # once the hello wait runs out. Any line from it shows it runs, so every
  # other end (`wind_down/1`) may kill at once.
  defp stop_leg(%{phase: :starting} = state), do: state
  defp stop_leg(state), do: wind_down(state)

  # The first cause stands: it is what the owner is told, however the helper
  # then ends.
  defp crash(%{cause: nil} = state, detail), do: wind_down(%{state | cause: {:crashed, detail}})
  defp crash(state, _detail), do: state

  # Ends the helper within the stop grace. One that has placed no call holds
  # nothing to hang up and is ended at once; one that has said its last event
  # or its error is ending on its own and given the time to exit; one in a
  # call is asked to hang up.
  defp wind_down(%{timers: %{stop: _ref}} = state), do: state

  defp wind_down(%{phase: phase} = state) when phase in [:starting, :ready],
    do: kill(state, :stopped)

  defp wind_down(%{phase: :over} = state), do: arm(state, :stop)
  defp wind_down(%{error: {_code, _message}} = state), do: arm(state, :stop)

  defp wind_down(state) do
    state = write_op(state, Protocol.hangup())
    if state.down, do: state, else: arm(state, :stop)
  end

  defp exit_reason(%{error: {code, message}}, 1), do: {:helper_error, code, message}
  defp exit_reason(%{error: nil, phase: :over}, 0), do: :finished
  # No dial was written (one is written only from `ready`): the helper's stdin
  # ended first, and it asked the carrier for nothing.
  defp exit_reason(%{error: nil, phase: phase}, 0) when phase in [:starting, :ready],
    do: :not_dialed

  defp exit_reason(_state, status), do: {:crashed, {:exited, status}}

  defp timer(state, kind, ref) do
    case state.timers do
      %{^kind => ^ref} -> expired(%{state | timers: Map.delete(state.timers, kind)}, kind)
      _stale -> state
    end
  end

  defp expired(state, :hello), do: crash(state, :no_hello)
  defp expired(state, :exit), do: kill(state, :no_exit)
  defp expired(state, :stop), do: kill(state, :killed)

  # The leg ends the helper itself: closing the port ends its stdin, and its
  # process group is killed in case it does not exit.
  defp kill(state, detail) do
    close(state.port)
    kill_group(state.os_pid)
    finish(state, state.cause || {:crashed, detail})
  end

  # The helper is gone: the owner hears it last, then a `stop/1` waiting is
  # answered (so an owner that stopped the leg holds `{:down, _}` when its
  # stop returns), and the leg keeps nothing of the call.
  defp finish(state, reason) do
    Enum.each(state.timers, fn {_kind, ref} -> :erlang.cancel_timer(ref) end)
    send(state.owner, {:phone_leg, self(), {:down, reason}})
    Enum.each(state.stoppers, &GenServer.reply(&1, :ok))

    %{
      state
      | port: nil,
        os_pid: nil,
        acc: "",
        dial: if(match?(%Dial{}, state.dial), do: :done, else: state.dial),
        timers: %{},
        stoppers: [],
        down: reason
    }
  end

  defp noreply(%{down: nil} = state), do: {:noreply, state}
  defp noreply(state), do: {:stop, :normal, state}

  defp reply(answer, %{down: nil} = state), do: {:reply, answer, state}
  defp reply(answer, state), do: {:stop, :normal, answer, state}

  # -- timers --------------------------------------------------------------------

  defp arm(%{timers: timers} = state, kind) when is_map_key(timers, kind), do: state

  defp arm(state, kind) do
    ref = :erlang.start_timer(Map.fetch!(state.timeouts, kind), self(), kind)
    %{state | timers: Map.put(state.timers, kind, ref)}
  end

  defp cancel(state, kind) do
    case Map.pop(state.timers, kind) do
      {nil, _timers} ->
        state

      {ref, timers} ->
        :erlang.cancel_timer(ref)
        %{state | timers: timers}
    end
  end

  # -- the process ---------------------------------------------------------------

  defp new_state(owner, monitor, port, os_pid, timeouts) do
    %{
      owner: owner,
      monitor: monitor,
      port: port,
      os_pid: os_pid,
      timeouts: timeouts,
      acc: "",
      phase: :starting,
      dial: :none,
      hangup_held?: false,
      no_media?: false,
      warned?: false,
      error: nil,
      cause: nil,
      timers: %{},
      stoppers: [],
      down: nil
    }
  end

  defp plan(opts) do
    binary_path = Keyword.get_lazy(opts, :binary_path, &default_binary_path/0)
    os_type = Keyword.get_lazy(opts, :os_type, &:os.type/0)
    shim_path = Keyword.get_lazy(opts, :shim_path, &disclaim_shim_path/0)

    if File.regular?(binary_path),
      do: spawn_plan(binary_path, os_type, shim_path),
      else: {:error, :helper_missing}
  end

  defp timeout!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      ms when is_integer(ms) and ms > 0 -> ms
      other -> raise ArgumentError, "#{key} must be a positive integer, not #{inspect(other)}"
    end
  end

  defp open_port(executable, args) do
    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        {:line, Protocol.max_line_bytes()},
        :use_stdio,
        :exit_status,
        :hide,
        {:args, args},
        {:env, unset_environment()}
      ])

    {:ok, port, os_pid(port)}
  rescue
    # A file that is there but cannot be run: Port.open raises the spawn's
    # errno (`eacces`, `enoexec`), or ArgumentError for a path it rejects.
    error in ErlangError -> {:error, {:spawn_failed, error.original}}
    ArgumentError -> {:error, {:spawn_failed, :badarg}}
  end

  # A helper that exited at once has closed its port before its pid is read,
  # and Port.info/2 answers nil. It did start: its exit status is still in the
  # mailbox and ends the leg there.
  defp os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} -> os_pid
      nil -> nil
    end
  end

  # The helper needs nothing from the daemon's environment, which may carry
  # secrets, so every inherited variable is unset for it.
  defp unset_environment do
    Enum.map(System.get_env(), fn {name, _value} -> {String.to_charlist(name), false} end)
  end

  # A port whose helper exited closes itself; closing it again raises.
  defp close(port) do
    Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp kill_group(nil), do: :ok
  defp kill_group(os_pid), do: ProcessGroup.signal(os_pid, :sigkill)

  defp disclaim_shim_path do
    path = Application.app_dir(:fermix_nif, "priv/disclaim")
    if File.regular?(path), do: path, else: nil
  end

  defp printable(state) do
    dial = if match?(%Dial{}, state.dial), do: :held, else: state.dial
    acc = if is_binary(state.acc), do: {:bytes, byte_size(state.acc)}, else: state.acc
    %{state | dial: dial, acc: acc}
  end

  defp kind({:"$gen_cast", request}), do: {:"$gen_cast", kind(request)}
  defp kind({port, {event, _payload}}) when is_port(port) and is_atom(event), do: {port, event}

  defp kind(message)
       when is_tuple(message) and tuple_size(message) > 0 and is_atom(elem(message, 0)),
       do: elem(message, 0)

  defp kind(message) when is_atom(message), do: message
  defp kind(_message), do: :message
end
