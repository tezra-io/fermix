defmodule FermixCore.Coding.Executor.ClaudeTerminalSwitch do
  @moduledoc """
  Whether a Claude Code session that the owner runs in a terminal on this
  computer asks Fermix for an approval too. This process alone turns that on and
  off, and stores it for this computer (`Harness.Config`).

  On, the terminal door listens (`TerminalDoor`) and Claude Code has this home's
  plugin, enabled, loaded and as it is written now (`ClaudeTerminalPlugin`). Off,
  there is no door, and off is stored. The plugin is taken out of Claude Code on
  the way there. Where that fails it stays, its script silent without a door, and
  Claude Code's words are logged, or answered by `turn_off/0`.

  It is on by default: where neither on nor off is stored, a look turns it on once
  the engine's first start has written the home's settings and Claude Code is on
  this computer, and stores that (`ClaudeTerminalSteps.look/1`). Until then it waits, and looks again once a
  minute for as long as the engine runs. One that could not ask Claude Code, and one
  after a turn that was undone, comes again as often as `@tries` says. What did not
  work once it was installed is taken out again, and is given up until the owner
  turns it on or the engine starts again. So it comes in a release alone
  (`by_default?/2`), whose homes are people's: a development or an evaluation home
  would put its own plugin into the account's Claude Code. Nor on a computer whose
  home is on its server: no app of the home is shown what is asked there.

  What is stored is `machine.toml`'s to say and is read there each time. No other
  writer of the settings changes it (`Setup.ConfigStore.save_snapshot/2`).

  It holds how that stands, and answers from it. The work is one of three
  functions of `ClaudeTerminalSteps`, in one task with one deadline: `turn_on/0`,
  `turn_off/0`, and the look that an engine's start, `refresh/0` and a row that is
  drawn (`glance/0`) take. A turn waits for a look that runs. While a turn runs or
  waits another is refused as `:busy`, and a `refresh/0` waits for what runs. Work
  that a deadline, or a defect, cut off undoes nothing: it is said not to work, and
  the next look brings it in line.

  Where on or off is stored nothing else looks by itself. A door that ends is told of here, and opened again by
  the next look or turn; one that lives and cannot listen tries again by itself.
  An engine that ends while it turns it on undoes nothing: the plugin may stay,
  and its script finds no door and leaves the terminal to ask.

  Each turn is counted by what came of it, as is a look that turned it off by
  itself (`Coding.Telemetry.terminal_switch/3`).
  """
  use GenServer
  require Logger

  alias FermixCore.Coding.Executor.ClaudeTerminalPlugin
  alias FermixCore.Coding.Executor.ClaudeTerminalSteps
  alias FermixCore.Coding.Telemetry
  alias FermixCore.Home.Role
  alias FermixCore.Setup.ConfigStore

  @compiled_env Mix.env()

  # What a turn or a look may take. The longest is a turn that fails at its end
  # and is undone: six commands of Claude Code's, 42 s each with what the worker
  # takes to end one that hangs, and 80 s for the settings, `curl` and the door.
  @deadline_ms 360_000
  # What an answer may take to arrive after that.
  @answer_ms 5_000
  # A turn may wait for a look first.
  @turn_ms 2 * @deadline_ms + @answer_ms
  # How long after one look the next may run that `glance/0` lets run: a row is
  # drawn as often as an app likes, and a look starts Claude Code.
  @between_looks_ms 10_000
  # How long after a look that found it waiting, or that failed, the next one runs.
  # One that waits reads a file and looks for a program, and starts none.
  @waits_ms 60_000
  # How many looks in a row come by themselves where nothing is stored and none of
  # them found it waiting, turned it on or gave it up. The owner's next turn starts
  # the count again.
  @tries 5

  @typedoc """
  Why it does not work: the door cannot listen or has ended, the plugin is not as
  it was installed, `machine.toml` was not written or cannot be read, the time was
  up, the work broke, or a reason of the plugin's own, with Claude Code's words.
  """
  @type reason ::
          {:door, term()}
          | {:plugin, ClaudeTerminalPlugin.status()}
          | {:not_saved, term()}
          | {:not_read, term()}
          | :timed_out
          | {:stopped, term()}
          | ClaudeTerminalPlugin.reason()

  @typedoc """
  What there is to say of it being off, until the next turn or the engine's next
  start. Either it went off by itself: Claude Code had the plugin turned off, no
  longer had it, or had another Fermix home's. Or Claude Code did not take the
  plugin out, and may still have it: why, with its words. Or it did not come on by
  itself: another Fermix home has the plugin (`:taken`), or it did not work, and
  why (`:given_up`).
  """
  @type note ::
          {:gone, :disabled | :absent | :elsewhere}
          | {:left, reason()}
          | {:taken, :elsewhere}
          | {:given_up, reason()}

  @typedoc """
  `:waiting` is on, as nobody turned it off, and not there yet: the home is new
  (`Setup.ConfigStore.new_home?/1`), or Claude Code is not on this computer.
  """
  @type standing ::
          :off
          | {:off, note()}
          | :on
          | {:waiting, :new_home | :cli_unavailable}
          | {:not_working, reason()}
  @type state :: standing() | {:busy, :turning_on | :turning_off | :checking}

  @typedoc """
  What a row says of it. `on?` is where it stands: where a turn that runs or waits
  is going, else what is stored, and on where nothing is and it comes by itself.
  `state` is that turn, or how it stood when it was
  last looked at: of the looks only the first that this process takes is said, as
  nothing is held before it. `failed` is why the last turn failed, for one whose
  asker did not wait for it, until the next turn or until a look finds it to stand
  otherwise.
  """
  @type shown :: %{
          on?: boolean(),
          state: state(),
          failed: {:turn_on | :turn_off, reason()} | nil
        }

  @typedoc """
  No answer: no engine runs here, none came in time, or it ended meanwhile.
  """
  @type unanswered :: {:error, :not_running | :timed_out | {:stopped, term()}}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "How it stands, answered at once."
  @spec state() :: state() | unanswered()
  def state, do: ask(:state, @answer_ms)

  @doc """
  Turns it on, and answers once it works, or with why it does not. What was
  changed is undone by then, but for a plugin that Claude Code does not take out,
  and but for work that was cut off (`:timed_out`, `{:stopped, _}`). What was on
  already stays on, and does not work.
  """
  @spec turn_on() :: :ok | {:error, reason() | :busy} | unanswered()
  def turn_on, do: ask(:turn_on, @turn_ms)

  @doc """
  Turns it off. `{:left, why}` is off too, with the plugin still in Claude Code:
  another home's (`:elsewhere`), or this one's that could not be taken out.
  """
  @spec turn_off() ::
          {:ok, ClaudeTerminalSteps.taken()} | {:error, reason() | :busy} | unanswered()
  def turn_off, do: ask(:turn_off, @turn_ms)

  @doc """
  `turn_on/0` or `turn_off/0` for an asker who waits `ms` at most, and is told how
  it stands then: the turn goes on without them (`{:busy, _}`), and `shown/0` says
  what comes of it. `:no_answer` is where that is not told in time either, which
  says nothing of the turn.
  """
  @spec turn_within(:turn_on | :turn_off, pos_integer()) ::
          shown() | {:error, reason() | :busy | :no_answer} | unanswered()
  def turn_within(turn, ms) when turn in [:turn_on, :turn_off] and is_integer(ms) and ms > 0 do
    case ask(turn, ms) do
      {:error, reason} when reason != :timed_out -> {:error, reason}
      _done_or_going_on -> with {:error, _reason} <- shown(), do: {:error, :no_answer}
    end
  end

  @doc "The longest that a turn may take to be answered, a look before it included."
  @spec turn_ms() :: pos_integer()
  def turn_ms, do: @turn_ms

  @doc "Brings it in line with what is stored and with Claude Code, and says how it stands."
  @spec refresh() :: standing() | unanswered()
  def refresh, do: ask(:look, @deadline_ms + @answer_ms)

  @doc "What a row says of it, answered at once from what is held."
  @spec shown() :: shown() | unanswered()
  def shown, do: ask(:shown, @answer_ms)

  @doc """
  `shown/0` for a row that is drawn: it lets a look run too, unless one ran a
  moment ago. Nobody waits for that look, and the next draw says what it found.
  """
  @spec glance() :: shown() | unanswered()
  def glance, do: ask(:glance, @answer_ms)

  defp ask(message, ms) do
    GenServer.call(__MODULE__, message, ms)
  catch
    :exit, {:noproc, _call} -> {:error, :not_running}
    :exit, {:timeout, _call} -> {:error, :timed_out}
    :exit, {reason, _call} -> {:error, {:stopped, reason}}
  end

  @impl true
  def init(opts) do
    opts =
      opts
      |> Keyword.put_new_lazy(:fermix_home, &ConfigStore.fermix_home/0)
      |> Keyword.put_new_lazy(:by_default?, fn -> by_default?(@compiled_env, Role.booted()) end)

    state = %{
      opts: opts,
      schedule: Keyword.get(opts, :schedule, &Process.send_after(self(), &1, &2)),
      now: Keyword.get(opts, :now, fn -> System.monotonic_time(:millisecond) end),
      standing: :off,
      # How it is off where nothing is left to bring in line, else nil.
      settled: :off,
      # What the last turn was, and why it failed.
      failed: nil,
      # When the last turn or look was over, nil until the first is.
      looked: nil,
      # The door, and the watch on it while no work runs.
      door: nil,
      # What the next look that comes by itself is asked for with, else nil, and how
      # many of those came in a row (`@tries`).
      again: nil,
      tries: 0,
      job: nil
    }

    {:ok, state, {:continue, :start}}
  end

  @doc """
  Whether it comes by itself in an engine built in the Mix environment `env` whose
  computer runs in the role `booted` (`Home.Role.booted/0`).
  """
  @spec by_default?(atom(), Role.record() | nil) :: boolean()
  def by_default?(env, booted) when is_atom(env),
    do: env == :prod and not match?(%{role: :device}, booted)

  @impl true
  def handle_continue(:start, state), do: {:noreply, look(state)}

  @impl true
  def handle_call(:state, _from, %{job: nil} = state), do: {:reply, state.standing, state}
  def handle_call(:state, _from, state), do: {:reply, {:busy, doing(state.job)}, state}

  def handle_call(:shown, _from, state), do: {:reply, seen(state), state}

  def handle_call(:glance, _from, state) do
    state = if due?(state), do: look(state), else: state
    {:reply, seen(state), state}
  end

  def handle_call(:look, from, %{job: %{waiting: waiting}} = state),
    do: {:noreply, put_in(state.job.waiting, [from | waiting])}

  def handle_call(:look, from, state), do: {:noreply, look(state, from)}

  def handle_call(turn, from, %{job: nil} = state) when turn in [:turn_on, :turn_off],
    do: {:noreply, begin(state, turn, from)}

  # A look may be one that only the draw of a row let run.
  def handle_call(turn, from, %{job: %{asked: :look, next: nil}} = state),
    do: {:noreply, put_in(state.job.next, {turn, from})}

  def handle_call(turn, _from, state) do
    :ok = count(turn, {:refused, :busy})
    {:reply, {:error, :busy}, state}
  end

  @impl true
  def handle_info({ref, ended}, %{job: %{task: %{ref: ref}}} = state) do
    Process.demonitor(ref, [:flush])
    :ok = count(state.job.asked, ended)
    {:noreply, finish(ended, state)}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{job: %{task: %{ref: ref}}} = state),
    do: {:noreply, cut_off({:stopped, reason}, state)}

  def handle_info({:overdue, token}, %{job: %{token: token, task: task}} = state) do
    Process.demonitor(task.ref, [:flush])
    Process.exit(task.pid, :kill)
    {:noreply, cut_off(:timed_out, state)}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{door: {_door, ref}} = state),
    do: {:noreply, stand(%{state | door: nil}, {:not_working, {:door, {:ended, reason}}})}

  # Another look or turn that ran meanwhile has said when the next is due, if any.
  def handle_info({:again, token}, %{again: token, job: nil} = state),
    do: {:noreply, look(state)}

  def handle_info(_other, state), do: {:noreply, state}

  # How it stands where a look has no work, else nil: it was off, and is stored so
  # or in a file that cannot be read now, and is off again once that can be. So
  # Claude Code is asked nothing on a computer whose owner turned it off, nor where
  # it does not come by itself and was never turned on, nor where it was given up.
  # One that the owner turned off and that could not be stored does not come by
  # itself either, until the engine starts again.
  defp at_rest(%{failed: {:turn_off, _why}} = state) do
    if ClaudeTerminalSteps.stored(state.opts) == {:ok, :unset},
      do: state.standing,
      else: at_rest(%{state | failed: nil})
  end

  defp at_rest(%{settled: nil}), do: nil

  defp at_rest(%{settled: off, opts: opts}) do
    case {ClaudeTerminalSteps.stored(opts), off} do
      {{:ok, false}, _off} -> off
      {{:ok, :unset}, {:off, {:given_up, _reason}}} -> off
      {{:ok, _on_or_unset}, _off} -> nil
      {{:error, reason}, _off} -> {:not_working, reason}
    end
  end

  defp off?(standing), do: standing == :off or match?({:off, _note}, standing)

  defp doing(%{next: {turn, _from}}), do: turning(turn)
  defp doing(%{asked: :look}), do: :checking
  defp doing(%{asked: turn}), do: turning(turn)

  defp turning(:turn_on), do: :turning_on
  defp turning(:turn_off), do: :turning_off

  defp seen(%{job: nil} = state), do: held(state)

  defp seen(%{job: job} = state) do
    case doing(job) do
      :checking -> held(state)
      turning -> %{on?: turning == :turning_on, state: {:busy, turning}, failed: nil}
    end
  end

  # Before the first look has ended nothing is held but that off is not stored, which
  # is why it runs: a home whose switch is off has no look to wait for.
  defp held(%{looked: nil} = state),
    do: %{on?: stored_on?(state), state: {:busy, :checking}, failed: nil}

  defp held(state), do: %{on?: on?(state), state: state.standing, failed: state.failed}

  # One that does not work may be on or off.
  defp on?(%{standing: {:not_working, _reason}} = state), do: stored_on?(state)
  defp on?(%{standing: {:waiting, _for}}), do: true
  defp on?(state), do: state.standing == :on

  # The file says which, and where it says nothing it is as it was when the file
  # last did.
  defp stored_on?(state) do
    case ClaudeTerminalSteps.stored(state.opts) do
      {:ok, stored} -> stored != false
      {:error, _reason} -> state.settled == nil
    end
  end

  defp due?(%{job: nil} = state), do: state.now.() - state.looked >= @between_looks_ms
  defp due?(_working), do: false

  # A look, or how it stands already where there is nothing to look for.
  defp look(state, from \\ nil) do
    case at_rest(state) do
      nil ->
        begin(%{state | settled: nil}, :look, from)

      standing ->
        if from, do: GenServer.reply(from, standing)
        stand(%{state | looked: state.now.()}, standing)
    end
  end

  # The task is watched before it runs, and ends with this process, whose
  # supervisor ends it. The door is the task's to see to until it answers.
  defp begin(state, asked, from) do
    with {_door, watch} <- state.door, do: Process.demonitor(watch, [:flush])

    task =
      Task.Supervisor.async_nolink(__MODULE__.Tasks, ClaudeTerminalSteps, asked, [state.opts])

    token = make_ref()
    _timer = state.schedule.({:overdue, token}, @deadline_ms)
    job = %{asked: asked, task: task, token: token, from: from, waiting: [], next: nil}
    # A turn is the owner's word, and the looks that come by themselves count anew.
    {failed, tries} = if asked == :look, do: {state.failed, state.tries}, else: {nil, 0}
    %{state | job: job, again: nil, failed: failed, tries: tries}
  end

  # What was refused changed nothing, and its door is watched again.
  defp finish({:refused, reason}, state) do
    door = with {door, _watch} <- state.door, do: door
    answer({state.standing, {:error, reason}, door}, state)
  end

  defp finish({standing, _answer, _door} = ended, state),
    do: answer(ended, %{state | settled: if(off?(standing), do: standing)})

  defp answer({standing, answer, door}, %{job: job} = state) do
    watched = if door, do: {door, Process.monitor(door)}
    failed = failed(job.asked, answer, standing, state)
    over = %{state | job: nil, door: watched, failed: failed, looked: state.now.()}
    state = over |> stand(standing) |> wait()
    if job.from, do: GenServer.reply(job.from, if(job.asked == :look, do: standing, else: answer))
    Enum.each(job.waiting, &GenServer.reply(&1, standing))

    case job.next do
      nil -> state
      {turn, from} -> begin(state, turn, from)
    end
  end

  defp failed(:look, _answer, standing, state),
    do: if(standing == state.standing, do: state.failed)

  defp failed(turn, {:error, reason}, standing, _state) do
    # Where it does not work now, `stand/2` says so.
    unless match?({:not_working, _reason}, standing) do
      Logger.warning(
        "The requests of a Claude Code session in a terminal could not be turned " <>
          "#{if turn == :turn_on, do: "on", else: "off"}: #{inspect(reason)}"
      )
    end

    {turn, reason}
  end

  defp failed(_turn, _done, _standing, _state), do: nil

  # What the work left is not known: the next look finds it.
  defp cut_off(why, state) do
    :ok = count(state.job.asked, {:cut_off, why})
    standing = {:not_working, why}
    answer = if state.job.asked == :look, do: standing, else: {:error, why}
    finish({standing, answer, nil}, state)
  end

  # The next look that comes by itself, where it is still to come.
  defp wait(%{failed: {:turn_off, _why}} = state), do: state
  defp wait(%{standing: {:waiting, _for}} = state), do: again(%{state | tries: 0})
  defp wait(%{standing: {:off, {how, _}}} = state) when how in [:taken, :given_up], do: state

  defp wait(%{standing: standing, tries: tries} = state)
       when standing != :on and tries < @tries do
    if ClaudeTerminalSteps.stored(state.opts) == {:ok, :unset},
      do: again(%{state | tries: tries + 1}),
      else: state
  end

  defp wait(state), do: state

  defp again(state) do
    token = make_ref()
    _timer = state.schedule.({:again, token}, @waits_ms)
    %{state | again: token}
  end

  defp stand(%{standing: standing} = state, standing), do: state

  defp stand(state, standing) do
    unless quiet?(state.standing) and quiet?(standing), do: say(standing)
    %{state | standing: standing}
  end

  # Nothing is asked of Fermix, and nothing was meant to be yet.
  defp quiet?({:waiting, _for}), do: true
  defp quiet?(standing), do: off?(standing)

  defp say(:on),
    do: Logger.info("A Claude Code session in a terminal can ask Fermix for an approval")

  defp say({:not_working, reason}) do
    Logger.warning(
      "A Claude Code session in a terminal can't ask Fermix for an approval: #{inspect(reason)}"
    )
  end

  defp say(_off),
    do: Logger.info("A Claude Code session in a terminal no longer asks Fermix for an approval")

  # Of a look, only that it turned it on or off by itself, or gave it up: nothing
  # else moves the switch.
  defp count(:look, {:on, :by_default, _door}),
    do: Telemetry.terminal_switch(:look, :on, :by_default)

  defp count(:look, {{:off, {:gone, how}}, _answer, _door}),
    do: Telemetry.terminal_switch(:look, :off, how)

  defp count(:look, {{:off, {:given_up, reason}}, _answer, _door}),
    do: Telemetry.terminal_switch(:look, :not_working, reason)

  defp count(:look, _ended), do: :ok

  defp count(turn, {outcome, why}) when outcome in [:refused, :cut_off],
    do: Telemetry.terminal_switch(turn, outcome, why)

  defp count(turn, {standing, answer, _door}),
    do: Telemetry.terminal_switch(turn, outcome(standing), why(answer, standing))

  defp why({:error, reason}, _standing), do: reason
  defp why(_done, {:off, note}), do: note
  defp why(_done, _standing), do: nil

  defp outcome(:on), do: :on
  defp outcome({:not_working, _reason}), do: :not_working
  defp outcome(_off), do: :off
end
