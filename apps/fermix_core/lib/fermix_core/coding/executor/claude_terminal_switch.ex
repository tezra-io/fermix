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

  What is stored is `machine.toml`'s to say and is read there each time. No other
  writer of the settings changes it (`Setup.ConfigStore.save_snapshot/2`).

  It holds how that stands, and answers from it. The work is one of three
  functions of `ClaudeTerminalSteps`, in one task with one deadline: `turn_on/0`,
  `turn_off/0`, and the look that an engine's start and `refresh/0` take. While
  it runs a turn is refused as `:busy`, and a `refresh/0` waits for it, or for as
  long as its asker does (`refresh_within/1`). Work that a deadline, or a defect,
  cut off undoes nothing: it is said not to work, and the next look brings it in
  line.

  Nothing looks by itself. A door that ends is told of here, and opened again by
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
  alias FermixCore.Setup.ConfigStore

  # What a turn or a look may take. The longest is a turn that fails at its end
  # and is undone: six commands of Claude Code's, 42 s each with what the worker
  # takes to end one that hangs, and 80 s for the settings, `curl` and the door.
  @deadline_ms 360_000
  # What an answer may take to arrive after that.
  @answer_ms 5_000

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
  plugin out, and may still have it: why, with its words.
  """
  @type note :: {:gone, :disabled | :absent | :elsewhere} | {:left, reason()}

  @type standing :: :off | {:off, note()} | :on | {:not_working, reason()}
  @type state :: standing() | {:busy, :turning_on | :turning_off | :checking}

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
  def turn_on, do: ask(:turn_on, @deadline_ms + @answer_ms)

  @doc """
  Turns it off. `{:left, why}` is off too, with the plugin still in Claude Code:
  another home's (`:elsewhere`), or this one's that could not be taken out.
  """
  @spec turn_off() ::
          {:ok, ClaudeTerminalSteps.taken()} | {:error, reason() | :busy} | unanswered()
  def turn_off, do: ask(:turn_off, @deadline_ms + @answer_ms)

  @doc "Brings it in line with what is stored and with Claude Code, and says how it stands."
  @spec refresh() :: standing() | unanswered()
  def refresh, do: ask(:look, @deadline_ms + @answer_ms)

  @doc """
  `refresh/0` for an asker who waits `ms` at most: past that it is told what
  `state/0` says, `:busy` for one, and the look goes on.
  """
  @spec refresh_within(pos_integer()) :: state() | unanswered()
  def refresh_within(ms) when is_integer(ms) and ms > 0 do
    with {:error, :timed_out} <- ask(:look, ms), do: state()
  end

  defp ask(message, ms) do
    GenServer.call(__MODULE__, message, ms)
  catch
    :exit, {:noproc, _call} -> {:error, :not_running}
    :exit, {:timeout, _call} -> {:error, :timed_out}
    :exit, {reason, _call} -> {:error, {:stopped, reason}}
  end

  @impl true
  def init(opts) do
    state = %{
      opts: Keyword.put_new_lazy(opts, :fermix_home, &ConfigStore.fermix_home/0),
      schedule: Keyword.get(opts, :schedule, &Process.send_after(self(), &1, &2)),
      standing: :off,
      # How it is off where nothing is left to bring in line, else nil.
      settled: :off,
      # The door, and the watch on it while no work runs.
      door: nil,
      job: nil
    }

    {:ok, state, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, state) do
    case at_rest(state) do
      nil -> {:noreply, begin(state, :look)}
      standing -> {:noreply, stand(state, standing)}
    end
  end

  @impl true
  def handle_call(:state, _from, %{job: nil} = state), do: {:reply, state.standing, state}
  def handle_call(:state, _from, state), do: {:reply, {:busy, doing(state.job.asked)}, state}

  def handle_call(:look, from, %{job: %{waiting: waiting}} = state),
    do: {:noreply, put_in(state.job.waiting, [from | waiting])}

  def handle_call(turn, _from, %{job: %{}} = state) do
    :ok = count(turn, {:refused, :busy})
    {:reply, {:error, :busy}, state}
  end

  def handle_call(:look, from, state) do
    case at_rest(state) do
      nil -> {:noreply, begin(state, :look, from)}
      standing -> {:reply, standing, stand(state, standing)}
    end
  end

  def handle_call(turn, from, state) when turn in [:turn_on, :turn_off],
    do: {:noreply, begin(state, turn, from)}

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

  def handle_info(_other, state), do: {:noreply, state}

  # How it stands where a look has no work, else nil: it was off, and is stored so
  # or in a file that cannot be read now, and is off again once that can be. So
  # Claude Code is asked nothing on a computer whose owner never turned it on.
  defp at_rest(%{settled: nil}), do: nil

  defp at_rest(%{settled: off, opts: opts}) do
    case ClaudeTerminalSteps.stored(opts) do
      {:ok, true} -> nil
      {:ok, false} -> off
      {:error, reason} -> {:not_working, reason}
    end
  end

  defp off?(standing), do: standing == :off or match?({:off, _note}, standing)

  defp doing(:turn_on), do: :turning_on
  defp doing(:turn_off), do: :turning_off
  defp doing(:look), do: :checking

  # The task is watched before it runs, and ends with this process, whose
  # supervisor ends it. The door is the task's to see to until it answers.
  defp begin(state, asked, from \\ nil) do
    with {_door, watch} <- state.door, do: Process.demonitor(watch, [:flush])

    task =
      Task.Supervisor.async_nolink(__MODULE__.Tasks, ClaudeTerminalSteps, asked, [state.opts])

    token = make_ref()
    _timer = state.schedule.({:overdue, token}, @deadline_ms)
    %{state | job: %{asked: asked, task: task, token: token, from: from, waiting: []}}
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
    state = stand(%{state | job: nil, door: watched}, standing)
    if job.from, do: GenServer.reply(job.from, answer)
    Enum.each(job.waiting, &GenServer.reply(&1, standing))
    state
  end

  # What the work left is not known: the next look finds it.
  defp cut_off(why, state) do
    :ok = count(state.job.asked, {:cut_off, why})
    standing = {:not_working, why}
    answer = if state.job.asked == :look, do: standing, else: {:error, why}
    finish({standing, answer, nil}, state)
  end

  defp stand(%{standing: standing} = state, standing), do: state

  defp stand(state, standing) do
    unless off?(state.standing) and off?(standing), do: say(standing)
    %{state | standing: standing}
  end

  defp say(:on),
    do: Logger.info("A Claude Code session in a terminal can ask Fermix for an approval")

  defp say({:not_working, reason}) do
    Logger.warning(
      "A Claude Code session in a terminal can't ask Fermix for an approval: #{inspect(reason)}"
    )
  end

  defp say(_off),
    do: Logger.info("A Claude Code session in a terminal no longer asks Fermix for an approval")

  # Of a look, only that it turned it off by itself: nothing else moves the switch.
  defp count(:look, {{:off, {:gone, how}}, _answer, _door}),
    do: Telemetry.terminal_switch(:look, :off, how)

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
