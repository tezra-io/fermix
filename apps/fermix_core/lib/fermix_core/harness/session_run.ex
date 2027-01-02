defmodule FermixCore.Harness.SessionRun do
  @moduledoc """
  One run that a chat or a job started with a harness that has no adapter: its work is a turn of
  a session in Code, and this process brings it there and its outcome back. To `Harness.Manager`
  it is what `Harness.Run` is: a `:temporary` child of `Harness.RunSupervisor` that it monitors,
  cancels with `Run.cancel/2`, and that reports once, `{:harness_report_terminal, run_id, status,
  fields}`, before it ends.

  The process itself waits for nothing but messages. All that takes time is done by one linked
  task (`work/1`), which a cancel ends, whatever it does just then, and another takes up with
  the run to be stopped. That may be at any point, and so may the end of this process, since
  each step can be done twice without harm and nothing is kept here that another would need:

    * **The record of the computer that works on the run decides** (`Harness.Ledger.record/2`).
      It is read first and after every step, and what is done next goes by it alone. The run's
      start, or its going on, is asked of Code (`Coding.Home.Runs`) only while the record has no
      turn, and under one request ID, so a start whose answer got lost is the same one again.
    * **Code's signal only says when to read.** The task listens before its first look, so the
      end of a turn is seen in the record or heard. Each look the signal does not bring comes by
      itself.
    * **Who ends a run without a turn** is this process too, on that record first
      (`Ledger.settle/4`): for a refusal of Code's, for a cancel, and for a run that an engine
      before this one left, for which there is no work to ask (`work: nil`). Where a turn is at
      work after all, the record refuses that, and the turn is followed to its end, or stopped.

  At the end the report of the turn is kept with the run's artifacts (`report.json`, and the
  reply in `result.txt`, where every reader looks for one) before the Manager hears of it. It is
  the Manager that says it was taken, once the home's own record of the end is kept.

  ## Notices

  A run asked with `progress: :milestones` has two things to say while it works, each by
  `notice_fn` and in Fermix's words: that its session is at work, and that it waits for an answer,
  which its owner gives in Code. Code's signal is all there is to go by: `:needs_input` says that a
  request waits, which none of a run that a job started does, and anything but `:running` after it
  that none does any more. No two notices come
  within `@notice_ms`. One that has to wait for that is sent at the next look after, if it is true
  still. A process that takes up a run where another was lost does not know what that one said, so
  it says nothing of the start, and waits as long as if a notice had just gone.

  ## Bounds

  Each wait has one, and at each something is done: a start that Code does not answer
  (`@start_ms`) is asked again, three times in all, and then the run failed with
  `outcome_unknown`; a signal that does not come (`@look_ms`) is a look; a store or a home that
  does not answer is asked again (`@waits_ms`, about 37 minutes in all, longer than the coding
  tree takes to start again, `Coding.Executor.RestartGuard`). Where those are used up, and where
  a turn outlasts its run's time by more than `@overtime_ms`, the run is reported as it is known
  here and the log says at which bound. The Manager's write then goes by the record again, and
  an open turn refuses that one too.
  """

  use GenServer

  require Logger

  alias FermixCore.Coding.Home.Runs
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.Artifacts
  alias FermixCore.Harness.Ledger
  alias FermixCore.Harness.SessionOutcome

  # Past every limit that the steps of a start have of their own.
  @start_ms 360_000
  @asks 3
  @look_ms 60_000
  # As seldom as the phases of an adapter's run (`Harness.Run`).
  @notice_ms 60_000
  # What a turn may take to stop once its time is over, and the longest time a run can have
  # (`coding_run`'s `timeout_minutes`), for one whose own is not known any more.
  @overtime_ms 600_000
  @longest_ms 240 * 60_000
  @waits_ms [1_000, 2_000, 4_000, 8_000, 16_000, 32_000] ++ List.duplicate(60_000, 36)

  @ended ~w(completed failed blocked cancelled interrupted)

  @typedoc """
  What a run's process gets: the run's row, the work to ask of Code for it (`task_id` of the
  session it goes on in, or the `agent` and the `folder` of a new one), nil for a run that an
  earlier engine started, whether it is to be stopped, and the home's own `repo`, `runs_root`
  and options of Code's. With `progress: :milestones` its notices go to `notice_fn`, by `clock` (in
  milliseconds, the VM's own unless named).
  """
  @type args :: %{
          required(:row) => map(),
          required(:work) => map() | nil,
          required(:stop?) => boolean(),
          required(:manager) => pid(),
          required(:repo) => GenServer.server(),
          required(:runs_root) => String.t() | nil,
          required(:code) => keyword(),
          optional(:waits_ms) => [non_neg_integer()] | nil,
          optional(:progress) => atom() | String.t(),
          optional(:notice_fn) => (String.t() -> term()),
          optional(:clock) => (-> integer())
        }

  @doc """
  The work that `request`, as the Manager admitted it, asks of Code, which may take `limit_ms`:
  for one that goes on, in the session the Manager found (`Ledger.session_of/3`).
  """
  @spec work_of(map(), pos_integer()) :: map()
  def work_of(%{prompt: text, params: params} = request, limit_ms) when is_integer(limit_ms) do
    Map.merge(place(request), %{
      text: text,
      limit_ms: limit_ms,
      model: params[:model],
      effort: params[:effort]
    })
  end

  defp place(%{task_id: task}), do: %{task_id: task}
  defp place(%{vendor: agent, cwd: folder}), do: %{agent: agent, folder: folder}

  @spec child_spec(args()) :: Supervisor.child_spec()
  def child_spec(%{row: %{id: id}} = args) do
    %{
      id: {__MODULE__, id},
      start: {__MODULE__, :start_link, [args]},
      restart: :temporary,
      type: :worker
    }
  end

  @spec start_link(args()) :: GenServer.on_start()
  def start_link(%{row: %{id: _}, work: _, stop?: _, manager: _, code: _} = args),
    do: GenServer.start_link(__MODULE__, args)

  # It outlives its task, and what the task is linked to, so that it can say how that ended.
  @impl true
  def init(args) do
    Process.flag(:trap_exit, true)
    {:ok, %{args: args, task: nil}, {:continue, :work}}
  end

  @impl true
  def handle_continue(:work, state), do: {:noreply, at_work(state)}

  @impl true
  def handle_cast({:harness_cancel, _reason}, %{args: %{stop?: true}} = state),
    do: {:noreply, state}

  def handle_cast({:harness_cancel, _reason}, state) do
    case Task.shutdown(state.task, :brutal_kill) do
      {:ok, ended} -> report(ended, state)
      _nothing_yet -> {:noreply, at_work(put_in(state.args.stop?, true))}
    end
  end

  @impl true
  def handle_info({ref, ended}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    report(ended, state)
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state),
    do: {:stop, {:work_lost, reason}, state}

  def handle_info(_other, state), do: {:noreply, state}

  defp at_work(%{args: args} = state), do: %{state | task: Task.async(fn -> work(args) end)}

  defp report({status, fields}, %{args: args} = state) do
    send(args.manager, {:harness_report_terminal, args.row.id, status, fields})
    {:stop, :normal, state}
  end

  # --- the work, in a task ------------------------------------------------------

  defp work(args) do
    waits = args[:waits_ms] || @waits_ms

    look(%{
      id: args.row.id,
      row: args.row,
      work: args.work,
      stop?: args.stop?,
      code: args.code,
      runs_root: args.runs_root,
      home: [server: args.repo],
      # How the run ends where no turn is at work, and nil while its start is to be asked.
      ending: ending(args),
      listens?: false,
      turn: nil,
      timed?: false,
      stopped?: false,
      asks: @asks,
      unanswered: "outcome_unknown",
      notices: notices(args),
      all_waits: waits,
      waits: waits
    })
  end

  # What is to be said (`next`), when something was last (`at`), and whether a request waits.
  defp notices(%{progress: progress, notice_fn: tell} = args)
       when progress in [:milestones, "milestones"] and is_function(tell, 1) do
    clock = args[:clock] || fn -> System.monotonic_time(:millisecond) end
    %{tell: tell, clock: clock, at: clock.(), next: nil, waits?: false}
  end

  defp notices(_quiet), do: nil

  defp ending(%{stop?: true}), do: {"cancelled", nil}
  defp ending(%{work: nil}), do: {"interrupted", nil}
  defp ending(_to_start), do: nil

  # Everything goes on from here: what the record says now is what is done next.
  defp look(%{listens?: false} = run) do
    case Runs.listen(run.row, run.code) do
      :ok -> look(%{run | listens?: true})
      {:error, reason} -> later(run, reason)
    end
  end

  defp look(run) do
    with :ok <- settled(run),
         {:ok, record} <- Ledger.record(run.id, run.home),
         :ok <- began(run, record) do
      stands(%{run | turn: record.turn_id}, record)
    else
      {:error, reason} -> later(run, reason)
    end
  end

  defp settled(%{ending: nil}), do: :ok

  defp settled(run) do
    case Ledger.settle(run.id, run.ending, run.row.vendor_config, run.home) do
      {:error, :turn_open} -> :ok
      answer -> answer
    end
  end

  defp began(%{turn: turn}, %{turn_id: turn}), do: :ok
  defp began(run, %{task_id: task, turn_id: turn}), do: Ledger.began(run.id, task, turn, run.home)

  defp stands(run, %{status: status} = record) when status in @ended, do: bring_home(run, record)
  defp stands(run, %{turn_id: nil}), do: ask(run)
  defp stands(run, %{task_id: task}), do: follow(run, task)

  # --- its start ------------------------------------------------------------------

  defp ask(%{asks: 0} = run), do: look(%{run | ending: {"failed", run.unanswered}})

  defp ask(run) do
    case started(run) do
      {:ok, _row} -> answered(begun(%{run | asks: run.asks - 1}), asked(run))
      {:error, reason} -> later(run, reason)
    end
  end

  # Its time counts from the first time it is asked, as an adapter's run counts from its launch.
  defp started(%{asks: @asks} = run),
    do: Ledger.record_progress(run.id, %{started_at: DateTime.utc_now()}, run.home)

  defp started(run), do: {:ok, run.row}

  defp answered(run, {:ok, _turn}), do: look(run)

  defp answered(run, {:error, reason}) do
    word = Protocol.refusal_word(reason)

    if Protocol.uncertain?(reason) or match?({:store_unavailable, _}, reason),
      do: later(%{run | unanswered: word}, reason),
      else: look(%{run | ending: {"failed", word}})
  end

  # Code may take minutes, so it is asked in a task of its own, which ends with this one.
  defp asked(run) do
    task = Task.async(fn -> begin(run) end)
    timer = Process.send_after(self(), :too_long, @start_ms)
    answer = answer(task)
    :ok = over(timer, :too_long)
    answer
  end

  defp begin(%{work: %{task_id: _} = work} = run), do: Runs.go_on(run.row, work, run.code)
  defp begin(run), do: Runs.start(run.row, run.work, run.code)

  defp answer(%Task{ref: ref} = task) do
    receive do
      {^ref, answer} ->
        Process.demonitor(ref, [:flush])
        answer

      :too_long ->
        unanswered(Task.shutdown(task, :brutal_kill))
    end
  end

  defp unanswered({:ok, answer}), do: answer
  defp unanswered(_nothing), do: {:error, :outcome_unknown}

  # The word of a bound may be there as its wait is over, and is not the next one's.
  defp over(timer, word) do
    _ = Process.cancel_timer(timer)

    receive do
      ^word -> :ok
    after
      0 -> :ok
    end
  end

  # --- its turn at work ------------------------------------------------------------

  defp follow(run, task) do
    case stop(run) do
      {:ok, run} -> run |> noticed() |> wait(task)
      {:error, reason} -> later(run, reason)
    end
  end

  defp stop(%{stop?: true, stopped?: false} = run) do
    case Runs.stop(run.row, run.code) do
      {:ok, _stopping} -> {:ok, timed(%{run | stopped?: true}, @overtime_ms)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp stop(run), do: {:ok, timed(run, limit_ms(run) + @overtime_ms)}

  defp limit_ms(%{work: %{limit_ms: ms}}), do: ms
  defp limit_ms(_unknown), do: @longest_ms

  # Once, as its turn is first seen at work.
  defp timed(%{timed?: true} = run, _ms), do: run

  defp timed(run, ms) do
    _timer = Process.send_after(self(), :over, ms)
    %{run | timed?: true}
  end

  defp wait(run, task) do
    timer = Process.send_after(self(), :look, @look_ms)
    heard = hear(task)
    :ok = over(timer, :look)

    if heard == :over,
      do: give_up(run, "timeout", "its turn is at work past its time"),
      else: look(%{changed(run, heard) | waits: run.all_waits})
  end

  # It hears of every session of the owner's. Every other is let go of.
  defp hear(task) do
    receive do
      {:coding_activity, _computer, ^task, status} -> {:now, status}
      word when word in [:look, :over] -> word
      _of_another -> hear(task)
    end
  end

  # --- its notices ------------------------------------------------------------------

  # This process asks for the turn itself, so nothing was said of that yet.
  defp begun(%{notices: nil} = run), do: run
  defp begun(run), do: %{run | notices: %{run.notices | next: :at_work, at: nil}}

  defp changed(%{notices: %{waits?: false} = notices} = run, {:now, :needs_input}),
    do: %{run | notices: %{notices | waits?: true, next: :waits}}

  defp changed(%{notices: %{waits?: true} = notices} = run, {:now, status})
       when status not in [:needs_input, :running] do
    %{run | notices: %{notices | waits?: false, next: nil}}
  end

  defp changed(run, _heard), do: run

  defp noticed(%{notices: %{next: next} = notices, stop?: false} = run) when next != nil do
    now = notices.clock.()

    if is_nil(notices.at) or now - notices.at >= @notice_ms do
      :ok = tell(notices.tell, "[run #{run.id}] #{SessionOutcome.stands(run.row, next)}")
      %{run | notices: %{notices | at: now, next: nil}}
    else
      run
    end
  end

  defp noticed(run), do: run

  # In a process that nothing waits for and that takes nothing along, as any notice of a run is sent.
  defp tell(tell, text) do
    _pid = spawn(fn -> tell.(text) end)
    :ok
  end

  # --- its end ------------------------------------------------------------------

  # The end is on the record already. It is settled there once more for a turn that got lost,
  # whose changes of the startup files nobody has compared yet.
  defp bring_home(run, record) do
    with :ok <-
           Ledger.settle(run.id, {record.status, record.outcome}, run.row.vendor_config, run.home),
         {:ok, changes} <- Ledger.left_changes(run.id, run.row.vendor_config, run.home) do
      fields = %{vendor_config_changes: changes, report_kept: kept?(run, record.report)}
      {record.status, Map.merge(fields, told(record))}
    else
      {:error, reason} -> later(run, reason)
    end
  end

  defp told(%{report: report} = record) do
    report = report || %{}

    %{
      reason: record.outcome,
      result_text: report["reply"],
      vendor_session_id: record.native_id,
      usage: report["usage"],
      diagnostics_tail: report["words"] || SessionOutcome.never_began(record)
    }
  end

  # A report that could not be kept stays where it is, and the outcome does not wait for it: the
  # next start of the engine brings it home (`Ledger.untaken/1`).
  defp kept?(_run, nil), do: false

  defp kept?(run, report) do
    with {:ok, %{dir: dir}} <- Artifacts.prepare(run.id, artifacts(run)),
         {:ok, _path} <- Artifacts.write_report(dir, report),
         {:ok, _path} <- reply_kept(dir, report["reply"]) do
      true
    else
      {:error, reason} ->
        Logger.error("harness run #{run.id}: its report could not be kept: #{inspect(reason)}")
        false
    end
  end

  defp reply_kept(dir, nil), do: {:ok, dir}
  defp reply_kept(dir, reply), do: Artifacts.write_result(dir, reply)

  defp artifacts(%{runs_root: nil}), do: []
  defp artifacts(%{runs_root: root}), do: [runs_root: root]

  # --- a store or a home that does not answer ------------------------------------

  defp later(%{waits: []} = run, reason) do
    give_up(run, Protocol.refusal_word(reason), "no answer after every wait (#{inspect(reason)})")
  end

  defp later(%{waits: [ms | waits]} = run, reason) do
    if run.waits == run.all_waits,
      do: Logger.warning("harness run #{run.id}: #{inspect(reason)}; trying again")

    Process.sleep(ms)
    look(%{run | waits: waits})
  end

  defp give_up(run, word, why) do
    Logger.error("harness run #{run.id}: gave up waiting, #{why}")
    {if(run.stop?, do: "cancelled", else: "failed"), %{reason: word}}
  end
end
