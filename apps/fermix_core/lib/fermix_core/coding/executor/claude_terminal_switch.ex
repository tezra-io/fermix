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

  It holds how that stands, and answers from it. The work is one of three
  functions of `ClaudeTerminalSteps`, in one task with one deadline: `turn_on/0`,
  `turn_off/0`, and the look that an engine's start and `refresh/0` take. While
  it runs a turn is refused as `:busy`, and a `refresh/0` waits for it. Work that
  a deadline, or a defect, cut off undoes nothing: it is said not to work, and the
  next look brings it in line.

  Nothing looks by itself. A door that ends is told of here, and opened again by
  the next look or turn; one that lives and cannot listen tries again by itself.
  An engine that ends while it turns it on undoes nothing: the plugin may stay,
  and its script finds no door and leaves the terminal to ask.
  """
  use GenServer
  require Logger

  alias FermixCore.Coding.Executor.ClaudeTerminalPlugin
  alias FermixCore.Coding.Executor.ClaudeTerminalSteps
  alias FermixCore.Harness.Config
  alias FermixCore.Setup.ConfigStore

  # What a turn or a look may take. The longest is a turn that fails at its end
  # and is undone: six commands of Claude Code's, 42 s each with what the worker
  # takes to end one that hangs, and 80 s for the settings, `curl` and the door.
  @deadline_ms 360_000
  # What an answer may take to arrive after that.
  @answer_ms 5_000

  @typedoc """
  Why it does not work: the door cannot listen or has ended, the plugin is not as
  it was installed, `machine.toml` was not written, the time was up, the work
  broke, or a reason of the plugin's own, with Claude Code's words.
  """
  @type reason ::
          {:door, term()}
          | {:plugin, ClaudeTerminalPlugin.status()}
          | {:not_saved, term()}
          | :timed_out
          | {:stopped, term()}
          | ClaudeTerminalPlugin.reason()

  @type standing :: :off | :on | {:not_working, reason()}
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
      # The door, and the watch on it while no work runs.
      door: nil,
      job: nil
    }

    {:ok, state, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, state),
    do: {:noreply, if(Config.claude_terminal_requests?(), do: begin(state, :look), else: state)}

  @impl true
  def handle_call(:state, _from, %{job: nil} = state), do: {:reply, state.standing, state}
  def handle_call(:state, _from, state), do: {:reply, {:busy, doing(state.job.asked)}, state}

  def handle_call(:look, from, %{job: %{waiting: waiting}} = state),
    do: {:noreply, put_in(state.job.waiting, [from | waiting])}

  def handle_call(_turn, _from, %{job: %{}} = state), do: {:reply, {:error, :busy}, state}

  def handle_call(:look, from, state) do
    if state.standing == :off and not Config.claude_terminal_requests?(),
      do: {:reply, :off, state},
      else: {:noreply, begin(state, :look, from)}
  end

  def handle_call(turn, from, state) when turn in [:turn_on, :turn_off],
    do: {:noreply, begin(state, turn, from)}

  @impl true
  def handle_info({ref, ended}, %{job: %{task: %{ref: ref}}} = state) do
    Process.demonitor(ref, [:flush])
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
    finish({state.standing, {:error, reason}, door}, state)
  end

  defp finish({standing, answer, door}, %{job: job} = state) do
    watched = if door, do: {door, Process.monitor(door)}
    state = stand(%{state | job: nil, door: watched}, standing)
    if job.from, do: GenServer.reply(job.from, answer)
    Enum.each(job.waiting, &GenServer.reply(&1, standing))
    state
  end

  # What the work left is not known: the next look finds it.
  defp cut_off(why, state) do
    standing = {:not_working, why}
    answer = if state.job.asked == :look, do: standing, else: {:error, why}
    finish({standing, answer, nil}, state)
  end

  defp stand(%{standing: standing} = state, standing), do: state

  defp stand(state, standing) do
    say(standing)
    %{state | standing: standing}
  end

  defp say(:on),
    do: Logger.info("A Claude Code session in a terminal can ask Fermix for an approval")

  defp say(:off),
    do: Logger.info("A Claude Code session in a terminal no longer asks Fermix for an approval")

  defp say({:not_working, reason}) do
    Logger.warning(
      "A Claude Code session in a terminal can't ask Fermix for an approval: #{inspect(reason)}"
    )
  end
end
