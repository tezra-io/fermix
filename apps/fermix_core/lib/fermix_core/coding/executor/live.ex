defmodule FermixCore.Coding.Executor.Live do
  @moduledoc """
  One temporary execution owner per task on this computer. A subscriber may
  close, move between clients or lose its connection. None owns this process.
  No silence timer is armed for a running turn or a live question.

  What its program is told, and what the program's end means, is what the launch
  says of itself (`t:FermixCore.Coding.Harness.launch/0`), never whose launch it is.

  A session whose turn completed with nothing left running stays loaded,
  idle, for the next Send. It holds its slot until a
  follow-up takes it, its idle time runs out, another session displaces it,
  access is revoked, coding is turned off or its profile signs out.
  """
  use GenServer, restart: :temporary
  require Logger
  import FermixCore.Coding.Protocol, only: [is_run: 1, is_service: 1]
  alias FermixCoding.Items
  alias FermixCoding.Wire
  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.AgentFacts
  alias FermixCore.Coding.Executor.Attachments
  alias FermixCore.Coding.Executor.Changes
  alias FermixCore.Coding.Executor.Commands
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.Decision
  alias FermixCore.Coding.Executor.Execution
  alias FermixCore.Coding.Executor.ExtraFolders
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Goal
  alias FermixCore.Coding.Executor.LimitsReached
  alias FermixCore.Coding.Executor.OneShot
  alias FermixCore.Coding.Executor.Permissions
  alias FermixCore.Coding.Executor.ProgramOffers
  alias FermixCore.Coding.Executor.Replies
  alias FermixCore.Coding.Executor.SessionDoor
  alias FermixCore.Coding.Executor.SessionTools
  alias FermixCore.Coding.Executor.Spec
  alias FermixCore.Coding.Executor.Title
  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Inventory
  alias FermixCore.Coding.Store.Segments
  alias FermixCore.Coding.Telemetry
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Management.Text

  # The longest line one worker event has, which holds any item whole.
  @limit 1_048_576
  # How long a CLI may take from launch to its native session identity. It
  # covers a cold worker boot, the launch and the CLI's own startup.
  @handshake_ms 90_000
  # The longest a CLI has to end its turn as the engine stops. The bound of that
  # stop is one for every session and call (`FermixCore.EngineStop`), and the end
  # of a CLI's processes has to fit in it too.
  @engine_stop_ms 2_000
  # How long a session stays loaded after its turn, with nothing running.
  @retain_ms 600_000
  # A view shows a goal's numbers as they move, this often at most.
  @goal_moves_ms 1_000
  # Linux starts no program with an argument longer than this.
  @argument_bytes 131_071
  @outcomes Protocol.outcome_statuses()
  # Failures that prove wrong what the CLI was last known to offer: it no
  # longer has the model, or runs with other permissions than were asked.
  @refuted ~w(model_unavailable incompatible)
  # What the access check (`authorized/1`) finds changed: the folder moved,
  # went or became one Code never opens, or its grant was forgotten.
  @access_changes [:folder_changed, :folder_unavailable, :protected_root, :unknown_folder]

  @spec revoke(atom() | nil, :all | {String.t(), String.t()}) :: :ok
  def revoke(registry, match) when is_atom(registry) do
    if registry && Process.whereis(registry) do
      Registry.dispatch(registry, :managed_turns, &stop_owners(&1, match))
    end

    :ok
  end

  defp stop_owners(owners, match) do
    for {pid, key} <- owners, match == :all or uses?(key, match), do: send(pid, :revoked)
  end

  # A turn has a list of folders, its session's own first.
  defp uses?({home, folders}, {home, folder}) when is_list(folders), do: folder in folders
  defp uses?(_key, _match), do: false

  @doc """
  Asks every turn, loaded session and sign-in of `registry` to end because
  the engine is stopping (`FermixCore.EngineStop`), and returns their
  processes. A turn ends as the owner's Stop ends it, and says so in its own
  word. Only a goal is not paused then. `stopping?/1` tells a later caller it
  was done.
  """
  @spec engine_stopping(atom()) :: [pid()]
  def engine_stopping(registry) when is_atom(registry) do
    :ok = Registry.put_meta(registry, :engine_stopping, true)
    owners = for {pid, _key} <- Registry.lookup(registry, :managed_turns), do: pid
    Enum.each(owners, &send(&1, :engine_stopping))
    owners
  end

  @doc "Whether the sessions of `registry` were asked to end with the engine (`engine_stopping/1`)."
  @spec stopping?(atom()) :: boolean()
  def stopping?(registry) when is_atom(registry),
    do: Registry.meta(registry, :engine_stopping) == {:ok, true}

  @spec question(map(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def question(s, task, id) when is_map(s) and is_binary(task) and is_binary(id),
    do: call(s, task, {:question, id})

  @doc """
  What waits for an answer in `turn` of session `task`, the oldest first, for the run whose turn
  that is (`OneShot`). It is `:inactive` where that turn runs no more, or is being stopped.
  """
  @spec requests(map(), String.t(), String.t()) :: {:ok, [Decision.request()]} | {:error, term()}
  def requests(s, task, turn) when is_map(s) and is_binary(task) and is_binary(turn),
    do: call(s, task, {:requests, turn})

  @spec start_link(tuple()) :: GenServer.on_start()
  def start_link({scope, task, caller})
      when is_map(scope) and is_binary(task) and is_pid(caller) do
    name = {:via, Registry, {registry(scope), key(scope, task)}}
    GenServer.start_link(__MODULE__, caller, name: name)
  end

  @spec view(map(), String.t(), non_neg_integer()) :: {:ok, map()} | {:error, term()}
  def view(s, id, cursor) when is_binary(id) and is_integer(cursor) do
    case call(s, id, {:view, s.client, s.stream, cursor}) do
      {:error, :inactive} -> {:ok, %{pending: [], items: [], seq: 0, resync: cursor > 0}}
      result -> result
    end
  end

  @doc "Whether Fermix runs a turn on this task now. A session kept loaded runs none."
  @spec active?(map(), String.t()) :: boolean()
  def active?(s, id) when is_binary(id),
    do: match?([{_, nil}], Registry.lookup(registry(s), key(s, id)))

  @doc """
  What claim `c`'s CLI is opened with for the name of a session it opens
  new, on `prompt`, as fields of the worker's `open`. A session that starts in
  a harness that titles its own (`c:FermixCore.Coding.Harness.title_from/0`) is
  titled by it, as one of its terminal's is, from the opening of the prompt
  (`title_from`). Any other takes Code's title as its name (`title`): the one a
  build's specification or a fork's source gave it, or its first prompt. No
  field for a session the CLI already holds, a prompt with nothing to show,
  or a title that only stands in for a name (`Execution.untitled/0`,
  `Inventory.untitled/1`).
  """
  @spec cli_name(map(), String.t()) :: %{optional(:title | :title_from) => String.t()}
  def cli_name(%{native_id: nil, action: "start", agent: agent} = c, prompt)
      when is_binary(prompt) do
    if Harnesses.can?(agent, :title_from),
      do: opening(prompt, Harnesses.fetch!(agent).title_from()),
      else: titled(c)
  end

  def cli_name(%{native_id: nil, action: action} = c, _prompt) when action in ~w(build fork),
    do: titled(c)

  def cli_name(c, _prompt) when is_map(c), do: %{}

  defp opening(prompt, most) do
    if Title.from_prompt(prompt), do: %{title_from: String.slice(prompt, 0, most)}, else: %{}
  end

  defp titled(%{title: title, agent: agent}) when is_binary(title) do
    if title in [Execution.untitled(), Inventory.untitled(agent)], do: %{}, else: %{title: title}
  end

  defp titled(_c), do: %{}

  @doc "What a session kept loaded for task `t` was loaded with, if it is this thread's."
  @spec loaded(map(), map()) :: map() | nil
  def loaded(s, %{task_id: id} = t) when is_binary(id) do
    case Registry.lookup(registry(s), key(s, id)) do
      [{pid, {:idle, %{thread_id: thread, agent: agent} = loaded}}]
      when thread == t.thread_id and agent == t.agent ->
        Map.put(loaded, :pid, pid)

      _ ->
        nil
    end
  end

  def loaded(_s, _t), do: nil

  @doc """
  Unload every kept session of `harness` another app has open too, of those its
  processes have as `{session, pid}` (`t:FermixCore.Coding.Harness.holds/0`): it is that
  app's now, and what Fermix holds in memory falls behind the history as that app goes on.
  """
  @spec yield(atom(), String.t(), [{String.t(), integer()}]) :: :ok
  def yield(registry, harness, held)
      when is_atom(registry) and is_binary(harness) and is_list(held) do
    if Process.whereis(registry),
      do: Registry.dispatch(registry, :retained, &yield_kept(&1, harness, held))

    :ok
  end

  defp yield_kept(entries, harness, held) do
    for {pid, {{_home, _owner, ^harness}, own}} <- entries,
        Enum.any?(held, &elsewhere?(&1, own)),
        do: send(pid, :release)
  end

  defp elsewhere?({id, pid}, {id, own}), do: pid != own
  defp elsewhere?(_other, _own), do: false

  @doc "Unload every session kept loaded for a signed-out `{home, owner, agent}`."
  @spec release(atom() | nil, {String.t(), String.t(), String.t()}) :: :ok
  def release(registry, {home, owner, agent} = profile)
      when is_atom(registry) and is_binary(home) and is_binary(owner) and is_binary(agent) do
    if registry && Process.whereis(registry),
      do: Registry.dispatch(registry, :retained, &release_kept(&1, profile))

    :ok
  end

  defp release_kept(entries, profile),
    do: for({pid, {^profile, _own}} <- entries, do: send(pid, :release))

  @spec control(map(), map()) :: {:ok, map()} | {:error, term()}
  def control(s, %{"task_id" => task, "turn_id" => turn} = req)
      when is_binary(task) and is_binary(turn) do
    call(s, task, {:control, s.actor, turn, req})
  end

  @doc """
  Hand the turn that runs on session `task_id` a message another session sent
  it, as a steer of its own. `:ok` says it is on its way: the agent takes it
  after the step it is on, which can be long, and only then does the store have
  it read (`Store.Messages`). One it never takes waits again.
  """
  @spec deliver(map(), %{message_id: String.t(), task_id: String.t(), text: String.t()}) ::
          :ok | {:error, term()}
  def deliver(s, %{message_id: id, task_id: task, text: text})
      when is_map(s) and is_binary(id) and is_binary(task) and is_binary(text),
      do: call(s, task, {:message, %{id: id, text: text}})

  @doc """
  The goal of session `task_id` as its program last said it to the turn that runs on it, nil for
  none. Before it did that is `:goal_unavailable`, and `:inactive` where no turn runs.
  """
  @spec goal(map(), String.t()) :: {:ok, Harness.goal() | nil} | {:error, term()}
  def goal(s, task) when is_map(s) and is_binary(task), do: call(s, task, :goal)

  @doc """
  Have the program of the turn that runs on session `task_id` pause its goal or clear it, and
  what the goal is then. `rev` is the session's revision as its owner saw it. It is `:inactive`
  where no turn runs, and `:turn_over` where the turn took it and ended before the program did it.
  """
  @spec change_goal(map(), String.t(), String.t(), pos_integer()) ::
          {:ok, map()} | {:error, term()}
  def change_goal(s, task, action, rev)
      when is_map(s) and is_binary(task) and is_binary(action) and is_integer(rev),
      do: call(s, task, {:goal, action, rev})

  @doc """
  The turn a tool call of session owner `pid` belongs to (`SessionTools`), for a
  CLI that calls the engine's own listener (`SessionDoor`). A session kept
  loaded runs none, so its last turn's is over.
  """
  @spec tool_turn(pid()) :: {:ok, SessionTools.caller()} | {:error, term()}
  def tool_turn(pid) when is_pid(pid), do: ask(pid, :tool_turn)

  defp call(s, id, op) do
    case Registry.lookup(registry(s), key(s, id)) do
      [{pid, _}] -> ask(pid, op)
      [] -> {:error, :inactive}
    end
  end

  defp ask(pid, op) do
    GenServer.call(pid, op, 15_000)
  catch
    :exit, {:timeout, _} -> {:error, :outcome_unknown}
    :exit, {why, {GenServer, :call, _}} -> {:error, gone(op, why)}
  end

  # An owner that ended by itself answered every control it took first. One that
  # died may have handed it to the CLI. What was asked of a goal can as well be asked twice.
  defp gone({:control, _, _, _}, why) when why not in [:noproc, :normal], do: :outcome_unknown
  defp gone(_op, _why), do: :inactive

  defp registry(s), do: Keyword.get(s.opts, :active, FermixCore.Coding.Active)
  defp key(s, id), do: {s.home, s.executor_id, s.owner, id}

  @impl true
  def init(caller) do
    Process.flag(:sensitive, true)
    {:ok, {:waiting, caller, Process.monitor(caller)}}
  end

  # The child has returned to DynamicSupervisor before touching the
  # checkout or waiting for the ledger. An abandoned start cannot linger.
  @spec admit(pid(), map(), map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def admit(pid, scope, claim, request, program)
      when is_pid(pid) and is_map(scope) and is_map(claim) and is_map(request) and is_map(program),
      do: GenServer.call(pid, {:admit, scope, claim, request, program}, :infinity)

  defp begin(scope, c, req, program) do
    registry = Keyword.get(scope.opts, :registry, FermixCore.Coding.Registry)
    {:ok, _} = Registry.register(registry, :managed_turns, {scope.home, folders(scope, c)})

    case begin_turn(scope, c, registry) do
      {{:ok, {:new, r}}, c} -> initialized(scope, r, c, req, program)
      {{:ok, {:duplicate, r}}, c} -> refuse(c, {:ok, r})
      {{:error, reason}, c} -> refuse(c, {:error, reason})
    end
  end

  # The folders whose approval the turn needs, and ends with (`revoke/2`): none of a run's.
  defp folders(scope, _c) when is_run(scope), do: []
  defp folders(_scope, c), do: [c.folder_id | c[:extra_folders] || []]

  defp begin_turn(scope, c, registry) do
    c = Map.put(c, :trace, Telemetry.metadata(c, scope[:run]))

    observation =
      Map.take(scope, [:executor_id, :home, :owner])
      |> Map.put(:opts, registry: registry)
      |> Map.put(:trace, c.trace)
      |> Map.put(:attached, c[:attached])

    claim = Map.put(c, :observe, observation)

    {MachineStore.operation({:turn, {:begin, claim}}, server: scope.store), c}
  end

  defp refuse(c, reply) do
    :ok = Attachments.release(c[:attached])
    {:stop, :normal, reply, nil}
  end

  defp initialized(scope, r, c, req, program) do
    :ok = Telemetry.start(c.trace)
    state = turn_state(scope, r, c, req, program)
    {:reply, {:ok, r}, state, {:continue, {:launch, program}}}
  end

  defp turn_state(scope, r, c, req, program) do
    %{
      scope: scope,
      r: r,
      c: c,
      prompt: req["text"],
      # What the launch said of itself, which holds for the process it started.
      launched_as: program.launch,
      resume_cli:
        if(program[:resume_claim] == true and is_binary(c.native_id), do: program.program),
      asked: nil,
      claim: nil,
      launch: nil,
      handshake: nil,
      stream: nil,
      watch: nil,
      positions: %{},
      usage: nil,
      observed_at: nil,
      activity_tick: nil,
      cards: %{},
      buffer: "",
      bound: false,
      started: false,
      turn_ref: nil,
      steer: program[:steer] == true,
      # What was sent into the turn and its agent has yet to read, oldest first:
      # the owner's words, and one message of another session's at most.
      steers: [],
      # The steps that left something running which can be stopped by itself, and
      # the callers whose stop of one the CLI has yet to answer, by its `ref`.
      stoppable: [],
      stops: %{},
      # What the session works toward by itself (`Goal`): nil for nothing, and `:unknown` until
      # its program said so of a session it had before. The callers whose change of it the
      # program has yet to answer, by their `ref`.
      goal: goal_before(c),
      goals: %{},
      # Since a view last moved for the goal: nil once its time is over, else whether the goal
      # moved meanwhile.
      goal_moved: nil,
      stopping: false,
      # When the processes of a CLI that was asked to end its turn are ended.
      stop_timer: nil,
      interrupt:
        program.launch.runs == :on and
          (program[:interrupt] == true or is_binary(program[:driver])),
      # When the time of a run's turn is over (`OneShot.clock/1`), nil for any other.
      clock: OneShot.clock(scope),
      outcome: nil,
      reason: nil,
      said: nil,
      # What the agent said last, which a run's turn reports, and the steps it was refused.
      reply: nil,
      refused: OneShot.none_refused(),
      # What goes to the driver beside the message (`Commands.chosen/4`).
      beside: Map.get(program, :beside, %{}),
      # Whether the CLI is given the tools to reach the owner's other sessions.
      tools: program[:session_tools] == true,
      # The tool calls being answered, by their task.
      calls: %{},
      # What the agent said since it read each message of another session.
      replies: Replies.new(),
      # The owner's steers the agent never read.
      unread: [],
      # The agent gave the turn's result, its outcome known whatever its
      # process's end turns out to be.
      reported: false,
      # What the plan says of a turn whose last words used no model (`plan_asked/1`): nil where it
      # is not asked, `{:asking, task}`, and then `{:used_up, limits}`, `:not_used_up` or
      # `:no_answer`, which the turn is recorded with.
      plan_check: nil,
      # Its program ended first, and the turn is recorded once the plan's answer is there.
      worker_gone: false,
      binding: nil,
      seen: nil,
      rest: nil,
      loaded: nil
    }
  end

  defp goal_before(%{agent: agent, native_id: nil} = c) do
    if Harnesses.can?(agent, :goal) and is_nil(c[:fork_of]), do: nil, else: :unknown
  end

  defp goal_before(_c), do: :unknown

  @impl true
  # A native interrupt gives the provider a chance to commit its own
  # interrupted turn, and to end what it started. The time it has for that
  # only starts on explicit Stop and as the engine stops; `reason` says which
  # of the two it is.
  def handle_continue(:stop, %{interrupt: true, bound: true} = s) do
    case input(s, interrupt(s)) do
      :ok ->
        {:noreply, %{s | stop_timer: Process.send_after(self(), :stop_group, stop_ms(s))}}

      {:error, _reason} ->
        halt(s, "interrupted", s.reason)
    end
  end

  # A Stop while the worker starts is applied once the launch answers.
  def handle_continue(:stop, %{launch: %{}} = s), do: {:noreply, s}
  def handle_continue(:stop, s), do: halt(s, "interrupted", s.reason)

  # The launch is answered as a message, so Stop, views and answers are
  # served while the worker boots and prepares the process group.
  def handle_continue({:launch, program}, s) do
    worker = Keyword.get(s.scope.opts, :worker, WorkerManager)

    with {:ok, s} <- authorized(s),
         {:ok, s, program} <- worded(s, program) do
      launch = WorkerManager.request(spec(s, program), worker)
      token = make_ref()
      Process.send_after(self(), {:handshake, token}, @handshake_ms)
      {:noreply, %{s | launch: launch, handshake: token}}
    else
      {:error, reason} -> settle(s, "failed", refused(s, reason))
    end
  end

  # A follow-up on a kept session: its process group is recorded for the
  # new turn from the same worker generation, access is checked again, and
  # the session's own binding is replayed as a cold launch would see it.
  def handle_continue(:resume, s) do
    dispatch = {:dispatch, s.r.thread_id, s.r.generation, s.stream.generation, s.stream.pgid}

    with {:ok, s} <- authorized(s),
         {:ok, :dispatching} <- MachineStore.operation(dispatch, server: s.scope.store) do
      token = make_ref()
      Process.send_after(self(), {:handshake, token}, @handshake_ms)

      case event(%{s | handshake: token}, s.loaded.binding) do
        {:ok, next} -> {:noreply, next}
        {:end_turn, next, result, reason} -> halt(next, result, reason)
        {:error, _reason} -> halt(s, "failed", "invalid_event")
      end
    else
      {:error, reason} -> halt(s, "failed", refused(s, reason))
    end
  end

  # A message that is part of the launch goes last on the command, as it was
  # written: the program is started with it and no shell reads it. A build's
  # carries its specification, so it can be more than a program starts with.
  defp worded(%{launched_as: %{message: :argument}} = s, program) do
    with {:ok, text} <- Spec.instruction(s.scope, s.c, s.prompt),
         :ok <- fits(byte_size(text)),
         do: {:ok, %{s | prompt: text}, Map.update!(program, :argv, &(&1 ++ [text]))}
  end

  defp worded(s, program), do: {:ok, s, program}

  defp fits(size) when size <= @argument_bytes, do: :ok
  defp fits(size), do: {:error, {:message_too_long, size}}

  # A turn refused before its prompt: changed access, a folder the computer
  # may not read, a specification that is not as it was, a store that could
  # not answer, or a launch that failed for any other reason, which the log
  # names. A store fault is named as its error replies name it
  # (`Protocol.error/2`).
  defp refused(_s, :vendor_config_changed), do: "access_changed"

  defp refused(_s, reason) when reason in [:access_changed, :folder_unreadable, :stale_spec],
    do: Atom.to_string(reason)

  defp refused(_s, {:store_unavailable, _}), do: "store_unavailable"
  defp refused(_s, {:store_failed, _}), do: "operation_failed"
  defp refused(s, reason), do: folded(s, reason, "launch_failed")

  # A reason the turn has no word for ends it with the step's word; the log
  # keeps what it was.
  defp folded(s, reason, word) do
    Logger.warning("Coding turn #{s.r.turn_id} failed #{word}: #{inspect(reason)}")
    word
  end

  defp launched(s, {:ok, stream}) do
    next = begun(%{s | stream: stream, watch: Process.monitor(stream.host)})

    cond do
      s.outcome -> halt(next, s.outcome, s.reason)
      s.stopping -> halt(next, "interrupted", s.reason)
      true -> open(next)
    end
  end

  defp launched(s, {:error, reason}) do
    cond do
      s.outcome -> settle(s, s.outcome, s.reason)
      s.stopping -> settle(s, "interrupted", s.reason)
      true -> settle(s, "failed", folded(s, reason, "launch_failed"))
    end
  end

  # The agent has a message that was part of its launch from here on, so one of
  # another session's is never sent again, whatever becomes of the turn.
  defp begun(%{launched_as: %{message: :argument}} = s), do: read(s, s.c[:message_id])
  defp begun(s), do: s

  # Of what reaches a turn still starting, only a revocation, the engine's
  # stop, the handshake's bound or the end of a run's time concerns it. A stop
  # is applied once the launch answers, as the owner's is.
  defp launching(%{outcome: nil} = s, :revoked),
    do: {:noreply, %{s | outcome: "interrupted", reason: "access_revoked"}}

  defp launching(%{outcome: nil, stopping: false} = s, :engine_stopping),
    do: {:noreply, stopping(s, "engine_stopped")}

  defp launching(%{outcome: nil, stopping: false, clock: clock} = s, {:timeout, clock, _over}),
    do: time_over(s)

  defp launching(%{outcome: nil, stopping: false, handshake: token} = s, {:handshake, token}),
    do: {:noreply, %{s | outcome: without_result(s), reason: "handshake_timeout"}}

  defp launching(s, _message), do: {:noreply, s}

  # A session the CLI opens new also gets its name there (`cli_name/2`). A program
  # that runs once knew all it is told as it started.
  defp open(%{launched_as: %{runs: :once}} = s), do: {:noreply, s}

  defp open(s) do
    open = %{
      type: "open",
      native_id: s.c.native_id,
      fork_of: s.c[:fork_of],
      model: s.c.model,
      mode: s.c.mode
    }

    open = Map.merge(open, back_to(s, "fork"))
    open = if Goal.waits?(s.c), do: Map.put(open, :goal, "held"), else: open

    case input(s, open |> Map.merge(cli_name(s.c, s.prompt)) |> Map.merge(tools(s))) do
      :ok -> {:noreply, s}
      {:error, _} -> halt(s, "failed", "open_failed")
    end
  end

  # Where the conversation goes on from, for a driver that is told it: with the message, or
  # as the copy is opened that the message goes into.
  defp back_to(%{c: %{action: action, rewind: %{by: :driver, to: place}}}, action),
    do: %{rewind_to: place}

  defp back_to(_s, _action), do: %{}

  # How the session's CLI reaches the tools Fermix gives it (`SessionTools`), as its
  # harness says: through its driver, or at the engine's own listener, with a key
  # that is good while this process owns the session.
  defp tools(%{tools: false}), do: %{}
  defp tools(s), do: tools(s, Harnesses.tools(s.c.agent))

  defp tools(_s, nil), do: %{}

  defp tools(_s, :driver),
    do: %{tools: %{server: SessionTools.server(), tools: SessionTools.specs()}}

  defp tools(s, :address) do
    case SessionDoor.admit(s.scope.opts) do
      {:ok, door} ->
        %{door: door}

      :error ->
        _ = without_tools(s, "Fermix's listener stopped")
        %{}
    end
  end

  # The worker is told the driver's own module, so it keeps no list of harnesses and
  # knows none by its name.
  defp spec(s, program) do
    lease = %{holder: s.r.thread_id, generation: s.r.generation, store: s.scope.store}

    program
    |> Map.replace_lazy(:driver, &Atom.to_string(Harnesses.fetch!(&1).driver()))
    |> Map.merge(%{
      id: s.r.turn_id,
      vendor: s.c.agent,
      mode: "interactive",
      source: "code",
      task_id: s.r.task_id,
      turn_id: s.r.turn_id,
      lease: lease
    })
  end

  # A crash report names the turn and nothing said in it or handed to its CLI.
  @impl true
  def format_status(status) when is_map(status),
    do: status |> Map.replace_lazy(:state, &printable/1) |> Map.replace(:message, :private)

  defp printable(%{r: r, c: c}),
    do: r |> Map.take([:task_id, :turn_id]) |> Map.put(:agent, c.agent)

  defp printable(_not_admitted), do: :waiting

  @impl true
  def handle_call({:admit, scope, c, request, program}, {caller, _}, {:waiting, caller, ref}) do
    Process.demonitor(ref, [:flush])
    begin(scope, c, request, program)
  end

  def handle_call(_, _, {:waiting, _, _} = state), do: {:reply, {:error, :inactive}, state}

  def handle_call(:tool_turn, _, s), do: {:reply, {:ok, caller(s)}, s}

  def handle_call({:admit, scope, c, request, program}, _, %{rest: {:idle, _}} = s),
    do: follow(scope, c, request, program, s)

  def handle_call({:admit, _, _, _, _}, _, %{rest: :unloading} = s),
    do: {:reply, {:error, :unloading}, s}

  def handle_call({:admit, _, _, _, _}, _, s), do: {:reply, {:error, :busy}, s}

  # A kept session runs no turn: there is nothing to view, answer or stop.
  def handle_call(_, _, %{rest: rest} = s) when not is_nil(rest),
    do: {:reply, {:error, :inactive}, s}

  def handle_call({:question, id}, _, s) do
    case s.cards[id] do
      %{answered: true} -> {:reply, {:error, :already_resolved}, s}
      %{view: card} -> {:reply, {:ok, card}, s}
      nil -> {:reply, {:error, :expired_decision}, s}
    end
  end

  def handle_call({:requests, turn}, _, %{r: %{turn_id: turn}, stopping: false, outcome: nil} = s) do
    waiting = for {_id, card} <- s.cards, not is_map_key(card, :answered), do: card
    {:reply, {:ok, waiting |> Enum.sort_by(& &1.asked) |> Enum.map(&Decision.request/1)}, s}
  end

  def handle_call({:requests, _turn}, _, s), do: {:reply, {:error, :inactive}, s}

  def handle_call(:goal, _, %{goal: :unknown} = s),
    do: {:reply, {:error, :goal_unavailable}, s}

  def handle_call(:goal, _, s), do: {:reply, {:ok, s.goal}, s}

  def handle_call({:goal, _, _}, _, %{stopping: true} = s), do: {:reply, {:error, :stopping}, s}

  def handle_call({:goal, _, _}, _, %{outcome: result} = s) when not is_nil(result),
    do: {:reply, {:error, :already_terminal}, s}

  # Its caller is answered once the program did it. The turn goes on to its own end.
  def handle_call({:goal, action, rev}, from, s) do
    ref = Protocol.id()

    with true <- Goal.takes?(s.goal, action),
         {:ok, :current} <- transition(s, {:goal, rev}),
         :ok <- input(s, %{type: "goal", ref: ref, action: action}) do
      {:noreply, %{s | goals: Map.put(s.goals, ref, from)}}
    else
      false -> {:reply, {:error, :goal_unavailable}, s}
      {:error, reason} -> {:reply, {:error, reason}, s}
    end
  end

  def handle_call({:view, client, reader, cursor}, _, s) do
    {view, s} = Activity.serve(s, client, reader, cursor)
    {:reply, {:ok, Map.put(view, :observed_at, s.observed_at)}, s}
  end

  def handle_call({:control, _, turn, _}, _, s) when turn != s.r.turn_id,
    do: {:reply, {:error, :wrong_turn}, s}

  def handle_call({:control, _, _, _}, _, %{stopping: true} = s),
    do: {:reply, {:error, :stopping}, s}

  def handle_call({:control, _, _, _}, _, %{outcome: result} = s) when not is_nil(result),
    do: {:reply, {:error, :already_terminal}, s}

  def handle_call({:control, actor, _, %{"type" => "coding_rule_preview"} = req}, _, s) do
    with {:ok, card} <- open_card(s, req["decision_id"]),
         {:ok, s} <- authorized(s) do
      {:reply, preview(s, card, req, actor), s}
    else
      {:error, why} -> {:reply, {:error, why}, s}
    end
  end

  def handle_call({:control, actor, _, %{"type" => "coding_answer"} = req}, _, s) do
    {reply, next} = answer(s, actor, req)
    {:reply, reply, next}
  end

  def handle_call({:control, _, _, %{"type" => "coding_cancel"} = req}, _, s) do
    with {:ok, :stopping} <- transition(s, {:stopping, req["expected_rev"]}) do
      :ok = Activity.publish(s.scope, s.r, :stopping)

      {:reply, {:ok, %{status: "stopping"}}, stopping(s, "owner_stop"), {:continue, :stop}}
    else
      {:error, reason} -> {:reply, {:error, reason}, s}
    end
  end

  # A message from another session is a steer whose sender waits for nothing
  # here: the store holds it as handed to this turn until the agent has it.
  def handle_call({:message, _}, _, %{stopping: stopping, outcome: result} = s)
      when stopping or not is_nil(result),
      do: {:reply, {:error, :stopping}, s}

  def handle_call({:message, message}, _, s) do
    with true <- steerable?(s) and Enum.all?(s.steers, &is_nil(&1.message)),
         {:ok, s} <- authorized(s),
         {:ok, :handed} <- messages(s, {:hand, message.id, s.r.turn_id}) do
      handed(s, message)
    else
      false -> {:reply, {:error, :steering_unavailable}, s}
      {:error, reason} -> {:reply, {:error, reason}, s}
    end
  end

  # A steer takes a running native turn, never one still starting. Its caller
  # is answered once the CLI holds it for the agent, the agent has it, or
  # neither will be, as when the turn holds as many as it can
  # (`FermixCoding.Driver.steers/0`).
  def handle_call({:control, _, _, %{"type" => "coding_steer"} = req}, from, s) do
    with true <- steerable?(s),
         {:ok, s} <- authorized(s) do
      steer(s, from, req)
    else
      false -> {:reply, {:error, :steering_unavailable}, s}
      {:error, reason} -> {:reply, {:error, reason}, s}
    end
  end

  # One step's task is stopped by itself, a card that waits or not. Its caller is
  # answered once the CLI says what came of it, or the turn is over.
  def handle_call({:control, _, _, %{"type" => "coding_stop_step"} = req}, from, s) do
    ref = Protocol.id()
    stop = %{type: "stop_step", ref: ref, item_id: req["item_id"]}

    with true <- req["item_id"] in s.stoppable,
         {:ok, :current} <- transition(s, {:stop_step, req["expected_rev"]}),
         :ok <- input(s, stop) do
      {:noreply, %{s | stops: Map.put(s.stops, ref, from)}}
    else
      false -> {:reply, {:error, :step_not_stopped}, s}
      {:error, reason} -> {:reply, {:error, reason}, s}
    end
  end

  defp steer(s, from, req) do
    with {:ok, :current} <- transition(s, {:steer, req["expected_rev"]}),
         {:ok, s} <- steered(s, %{text: req["text"], from: from, message: nil}) do
      {:noreply, s}
    else
      {:error, reason} -> {:reply, {:error, reason}, s}
    end
  end

  # The worker names each steer by its `ref` in all it says of it.
  defp steered(s, steer) do
    ref = Protocol.id()

    with :ok <- input(s, %{type: "steer", ref: ref, text: steer.text}),
         do: {:ok, %{s | steers: s.steers ++ [Map.put(steer, :ref, ref)]}}
  end

  defp steerable?(s), do: s.steer and s.started and s.cards == %{}

  defp handed(s, %{id: id, text: text}) do
    case steered(s, %{text: text, from: nil, message: id}) do
      {:ok, s} ->
        {:reply, :ok, s}

      {:error, reason} ->
        :ok = back(s, id)
        {:reply, {:error, reason}, s}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _}, {:waiting, pid, ref} = state),
    do: {:stop, :normal, state}

  def handle_info(message, %{rest: rest} = s) when not is_nil(rest), do: kept(s, message)

  def handle_info(message, %{launch: %{} = launch} = s) do
    case WorkerManager.launched(message, launch) do
      :no_reply -> launching(s, message)
      result -> launched(%{s | launch: nil}, result)
    end
  end

  def handle_info({ref, result}, %{claim: {%Task{ref: ref}, ev}} = s) do
    Process.demonitor(ref, [:flush])
    verified(%{s | claim: nil}, ev, result)
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{claim: {%Task{ref: ref}, ev}} = s),
    do: verified(%{s | claim: nil}, ev, {:error, :resume_unconfirmed})

  def handle_info({ref, answer}, %{calls: calls} = s) when is_map_key(calls, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, tool_answered(s, ref, answer)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{calls: calls} = s) when is_map_key(calls, ref),
    do: {:noreply, tool_answered(s, ref, :outcome_unknown)}

  def handle_info({ref, answer}, %{plan_check: {:asking, %Task{ref: ref}}} = s) do
    Process.demonitor(ref, [:flush])
    s |> plan_told(answer) |> over()
  end

  # A crash's own report names what it was; its terms may hold what the harness said.
  def handle_info({:DOWN, ref, :process, _, _}, %{plan_check: {:asking, %Task{ref: ref}}} = s),
    do: s |> plan_told({:error, :crashed}) |> over()

  def handle_info({:command_host_data, ref, data}, %{stream: %{ref: ref}, outcome: nil} = s) do
    :ok = WorkerManager.ack(s.stream)
    decode(s, data)
  end

  # The turn's end is decided and its CLI asked to go. Only one thing it still
  # says counts: that the agent had read a steer, which is then neither sent
  # again nor shown as unread.
  def handle_info({:command_host_data, ref, data}, %{stream: %{ref: ref}, steers: [_ | _]} = s) do
    :ok = WorkerManager.ack(s.stream)

    with {:ok, event} <- Jason.decode(data),
         {:ok, "steer", _ref} <- Wire.accepted(event),
         {:ok, next} <- event(s, event) do
      {:noreply, next}
    else
      _other -> {:noreply, s}
    end
  end

  def handle_info({:command_host_exit, ref, result}, %{stream: %{ref: ref}} = s) do
    Process.demonitor(s.watch, [:flush])

    cond do
      WorkerManager.unconfirmed?(result) -> unconfirmed(s, Wire.reason(result))
      match?({:asking, _}, s.plan_check) -> {:noreply, %{s | worker_gone: true}}
      s.outcome -> settle(s, s.outcome, s.reason)
      s.stopping -> settle(s, "interrupted", s.reason)
      true -> closed(s, result)
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{watch: ref} = s),
    do: unconfirmed(s, "worker_lost")

  def handle_info(:activity, s) do
    Activity.progress(s.scope, s.r, s.positions)
    {:noreply, %{s | activity_tick: nil, positions: %{}}}
  end

  def handle_info(:goal_moves, %{goal_moved: true, outcome: nil} = s) do
    {:ok, s} = goal_shown(s)
    {:noreply, s}
  end

  def handle_info(:goal_moves, s), do: {:noreply, %{s | goal_moved: nil}}

  def handle_info(:stop_group, %{stopping: true, outcome: nil} = s) do
    Logger.warning(
      "Coding turn #{s.r.turn_id}: its CLI did not end the turn in the time it had, so its processes were ended; a command it started may still run"
    )

    halt(s, "interrupted", s.reason)
  end

  def handle_info(:revoked, %{outcome: nil} = s), do: halt(s, "interrupted", "access_revoked")

  def handle_info(:engine_stopping, %{outcome: nil, stopping: false} = s),
    do: {:noreply, stopping(s, "engine_stopped"), {:continue, :stop}}

  # A Stop under way has what is left of its own time, or of the engine's.
  def handle_info(:engine_stopping, %{outcome: nil, stop_timer: timer} = s)
      when is_reference(timer) do
    left = Process.cancel_timer(timer) || 0
    soon = Process.send_after(self(), :stop_group, min(left, @engine_stop_ms))
    {:noreply, %{s | stop_timer: soon}}
  end

  # The turn is over, and is recorded in the time that the stop has with what is known.
  def handle_info(:engine_stopping, %{plan_check: {:asking, _}} = s),
    do: s |> plan_dropped() |> over()

  # A turn that is over by then, or being stopped, is what it was.
  def handle_info({:timeout, clock, _over}, %{clock: clock, outcome: nil, stopping: false} = s),
    do: time_over(s)

  def handle_info({:handshake, token}, %{handshake: token, bound: false} = s)
      when is_nil(s.outcome) and not s.stopping,
      do: halt(s, without_result(s), "handshake_timeout")

  # Nobody is there to answer what a run's turn asked, and no no could be given (`turned_down/2`).
  def handle_info(:unanswerable, %{outcome: nil, stopping: false} = s),
    do: stopped_short(s, :unanswerable, "pending_decision")

  def handle_info(:answer_failed, %{outcome: nil} = s),
    do: halt(s, "failed", "answer_unconfirmed")

  def handle_info(_other, s), do: {:noreply, s}

  defp decode(s, data) do
    {tail, lines} = (s.buffer <> data) |> :binary.split("\n", [:global]) |> List.pop_at(-1)

    if byte_size(tail) > @limit do
      halt(s, "failed", "invalid_event")
    else
      lines |> Enum.reduce_while({:noreply, %{s | buffer: tail}}, &line/2) |> rested()
    end
  end

  # Only a session that went quiet after its completed result stays loaded, and none that is
  # a run's.
  defp rested({:rest, %{scope: scope} = s}) when is_run(scope), do: halt(s, "completed", nil)
  defp rested({:rest, %{buffer: ""} = s}), do: retain(s)
  defp rested({:rest, s}), do: halt(s, "completed", nil)
  defp rested(result), do: result

  defp line(_line, {:rest, s}), do: {:halt, halt(s, "completed", nil)}

  defp line(line, {:noreply, s}) do
    with true <- byte_size(line) <= @limit,
         {:ok, event} <- Jason.decode(line),
         {:ok, next} <- event(s, event) do
      {:cont, {:noreply, next}}
    else
      {:rest, next} -> {:cont, {:rest, next}}
      {:end_turn, next, result, reason} -> {:halt, halt(next, result, reason)}
      _ -> {:halt, halt(s, "failed", "invalid_event")}
    end
  end

  # The CLI holds a steer its agent reads only after the step it is on. The
  # owner hears so now, since that step can take many minutes.
  defp event(s, %{"type" => "queued"} = ev) do
    with {:ok, "steer", ref} <- Wire.queued_control(ev),
         {:ok, _steer, _others} <- steer_of(s, ref) do
      steers = Enum.map(s.steers, &if(&1.ref == ref, do: held(&1), else: &1))
      item(%{s | steers: steers}, %{}, fn s, _none -> Activity.moved(s) end)
    else
      :error -> {:error, :unexpected_event}
    end
  end

  # The CLI stops the step's task, and says itself when that has ended.
  defp event(s, %{"type" => "accepted", "control" => "stop_step"} = ev) do
    case Wire.accepted(ev) do
      {:ok, _control, ref} -> control_answered(s, :stops, ref, {:ok, %{accepted: true}})
      :error -> {:error, :unexpected_event}
    end
  end

  # The program did what the owner asked for with the goal, and said before what it is now.
  defp event(s, %{"type" => "accepted", "control" => "goal"} = ev) do
    case Wire.accepted(ev) do
      {:ok, _control, ref} ->
        control_answered(s, :goals, ref, {:ok, %{accepted: true, goal: s.goal}})

      :error ->
        {:error, :unexpected_event}
    end
  end

  # What the session works toward by itself, or that it has no such thing, in a turn that is
  # being stopped too.
  defp event(s, %{"type" => "goal", "goal" => goal}) when is_map(goal) or is_nil(goal) do
    s = %{s | goal: goal}
    if is_nil(s.goal_moved), do: goal_shown(s), else: {:ok, %{s | goal_moved: true}}
  end

  # The agent has a steer: only now are they the owner's words, or a session's,
  # in the view.
  defp event(s, %{"type" => "accepted"} = ev) do
    with {:ok, "steer", ref} <- Wire.accepted(ev),
         {:ok, steer, others} <- steer_of(s, ref),
         {:ok, next} <- item(%{s | steers: others}, said(steer.text, nil)) do
      {:ok, taken(next, steer)}
    else
      :error -> {:error, :unexpected_event}
    end
  end

  # The provider no longer takes a control this turn sent: an answer that
  # raced its request's withdrawal, a steer or a Stop's interrupt that
  # reached a native turn just ending, or a new session's name. The turn
  # runs on. A refused steer is refused to its caller; the others' outcome
  # is already visible, but for the name, which only the log shows.
  defp event(s, %{"type" => "rejected"} = ev) do
    case Wire.rejected(ev) do
      {:ok, "rename", reason, _ref} ->
        Logger.warning(
          "Coding turn #{s.r.turn_id}: #{s.c.agent} did not take the new session's name " <>
            "at rename (#{reason}), so it lists the session under a name of its own"
        )

        {:ok, s}

      {:ok, "title", reason, _ref} ->
        {:ok, title_refused(s, reason)}

      {:ok, "stop_step", reason, ref} ->
        words = Wire.rejection_words(ev) || reason
        Logger.warning("Coding turn #{s.r.turn_id}: #{s.c.agent} did not stop a step (#{words})")
        control_answered(s, :stops, ref, {:error, :step_not_stopped})

      {:ok, "goal", reason, ref} ->
        Logger.warning(
          "Coding turn #{s.r.turn_id}: #{s.c.agent} did not change its goal (#{reason})"
        )

        control_answered(s, :goals, ref, {:error, :request_failed})

      {:ok, control, reason, ref} ->
        Logger.info("Coding turn #{s.r.turn_id}: the agent did not take a #{control} (#{reason})")
        if control == "steer", do: refused_steer(s, ref), else: {:ok, s}

      :error ->
        {:error, :unexpected_event}
    end
  end

  # What the harness says unasked of the owner's plan, in a turn that is being stopped too. It
  # says nothing of the turn.
  defp event(s, %{"type" => "usage_note", "note" => note}) when is_map(note),
    do: {:ok, usage_noted(s, note)}

  # It says so of the folder, and in a turn that is being stopped too.
  defp event(s, %{"type" => "commands_changed"} = ev) do
    case Wire.listed(ev) do
      {:ok, listed} -> {:ok, relisted(s, listed)}
      :error -> {:error, :unexpected_event}
    end
  end

  # The turn ended before its CLI answered the name a new session sent
  # (`cli_name/2`), so the session is not kept loaded: said once, in
  # Fermix's words.
  defp event(s, %{"type" => "result", "name" => "unanswered"} = ev) do
    Logger.warning(
      "Coding turn #{s.r.turn_id}: #{s.c.agent} had not answered the new session's name " <>
        "when the turn ended, so the session is not kept loaded"
    )

    event(s, Map.delete(ev, "name"))
  end

  defp event(%{stopping: true} = s, %{"type" => "result", "outcome" => status})
       when status in ~w(completed interrupted failed),
       do: {:end_turn, %{s | reported: true}, status, if(status == "interrupted", do: s.reason)}

  # A run's program that was done as it was asked to stop may give its answer first.
  defp event(%{stopping: true, scope: scope} = s, %{"type" => "item"} = ev) when is_run(scope),
    do: {:ok, answered(s, ev)}

  defp event(%{stopping: true} = s, _), do: {:ok, s}

  # Which steps left something running that can be stopped by itself.
  defp event(s, %{"type" => "stoppable", "item_ids" => steps}) when is_list(steps) do
    if Enum.all?(steps, &is_binary/1),
      do: item(%{s | stoppable: steps}, %{}, fn s, _none -> Activity.moved(s) end),
      else: {:error, :unexpected_event}
  end

  # The agent calls one of the tools Fermix gave it (`SessionTools`), also in a
  # turn of its own before the owner's message. It is answered from a task, so
  # this owner goes on serving the turn meanwhile. An answer to a turn that has
  # ended by then has no one to go to.
  defp event(s, %{"type" => "tool_call", "ref" => ref, "name" => name, "arguments" => arguments})
       when is_binary(ref) and is_binary(name) do
    caller = caller(s)

    job =
      Task.Supervisor.async_nolink(tasks(s), fn ->
        Process.flag(:sensitive, true)
        SessionTools.call(caller, name, arguments)
      end)

    {:ok, put_in(s.calls[job.ref], {ref, name})}
  end

  # Either CLI says so as it opens the session, before it is bound too.
  defp event(s, %{"type" => "tools_unavailable", "reason" => reason}) when is_binary(reason),
    do: {:ok, without_tools(s, reason)}

  defp event(
         %{bound: false, claim: nil, resume_cli: exe} = s,
         %{"type" => "bound", "native_id" => id} = ev
       )
       when is_binary(exe) and id == s.c.native_id do
    opts = Keyword.get(s.scope.opts, :vendor_opts, []) |> Keyword.put(:worker, s.stream.host)
    pid = s.stream.pgid
    harness = Harnesses.fetch!(s.c.agent)
    job = Task.Supervisor.async_nolink(tasks(s), fn -> harness.claim(exe, id, pid, opts) end)
    {:ok, %{s | claim: {job, ev}}}
  end

  defp event(%{bound: false, resume_cli: nil} = s, %{"type" => "bound", "native_id" => id} = ev) do
    with {:ok, s} <- authorized(s),
         :ok <- named(s, ev["model_names"]),
         :ok <- ProgramOffers.keep(s.scope, s.c.agent, s.c[:login], ev),
         :ok <- opened_in(s),
         {:ok, :running} <-
           transition(s, {:bound, id, ev["model"], ev["model_provider"], ev["effective"]}),
         {:ok, text} <- told(s) do
      Activity.publish(s.scope, s.r, :running)
      s = if had?(s), do: s, else: read(s, s.c[:message_id])
      asked = if text, do: text |> said(s.c[:attached]) |> goal_words(s.beside)
      {:ok, %{s | bound: true, prompt: nil, asked: asked, binding: ev}}
    else
      {:error, reason} -> {:end_turn, s, "failed", bind_failure(s, reason)}
    end
  end

  # The owner's answer to a card changed what the turn runs with. The session keeps
  # that: its next message starts from it, and only such a one is sent to this process
  # once it rests (`loaded_with/1`).
  defp event(%{bound: true} = s, %{"type" => "permitted", "effective" => now})
       when is_map(now) do
    with {:ok, :permitted} <- transition(s, {:permitted, now}) do
      c = Map.put(s.c, :permissions, Permissions.chosen(s.c.agent, now))
      {:ok, %{s | c: c, binding: Map.put(s.binding, "effective", now)}}
    end
  end

  # What the owner said on a card went to the agent as their next message, and counts as
  # any message of theirs does.
  defp event(%{bound: true} = s, %{"type" => "said", "text" => text}) when is_binary(text) do
    {:ok, next} = item(s, said(text, nil))
    {:ok, taken(next, %{message: nil, from: nil})}
  end

  # Each item the turn shows names its turn as history names it, so an app
  # groups a live item where the same item from history goes. The message
  # that started the turn waits for that name.
  defp event(%{bound: true} = s, %{"type" => "started", "native_turn" => id} = ev)
       when is_binary(id),
       do: begins(s, id, ev["model"])

  # Claude Code's history has no turn of its own for a session that was shortened or got
  # its files back, so neither has the live view: what it shows stands beside the turns.
  defp event(%{bound: true, c: %{action: action}} = s, %{"type" => "started"} = ev)
       when is_service(action) and not is_map_key(ev, "native_turn"),
       do: begins(s, nil, ev["model"])

  # An item can come before the session is bound: Claude Code may start a
  # turn of its own as a session reopens, before the owner's message reaches
  # it, and that turn shows as this one's (`FermixCoding.Claude`).
  defp event(s, %{"type" => "item", "kind" => "usage", "scope" => scope} = ev)
       when scope in ["thread", "turn"] do
    counts =
      for key <- ~w(input output cached reasoning total),
          value = ev[key],
          is_integer(value) and value >= 0,
          into: %{"scope" => scope},
          do: {key, value}

    usage = Map.merge(counts, %{"kind" => "usage", "type" => "item"})
    item(%{s | usage: counts}, usage)
  end

  # A message that reached the agent by Claude Code's own messaging, which
  # names no session of Fermix's. Nothing else tells the view of it.
  defp event(s, %{"type" => "item", "kind" => "user", "from" => %{} = from} = ev)
       when not is_map_key(from, "task_id"),
       do: item(s, ev)

  # The owner's own words, and a message Fermix delivered, enter the live view
  # as the message that started the turn (`opened/1`) and through an accepted
  # steer, never as the CLI echoes them.
  defp event(s, %{"type" => "item", "kind" => "user"}), do: {:ok, s}

  defp event(s, %{"type" => "item"} = ev), do: item(s, ev)

  defp event(%{bound: true, cards: cards} = s, %{"type" => "decision"})
       when map_size(cards) >= 8,
       do: {:end_turn, s, "failed", "too_many_decisions"}

  defp event(%{bound: true} = s, %{"type" => "decision"} = ev) when map_size(s.cards) < 8 do
    with {:ok, card} <- Decision.issue(ev, s.r, s.stream.generation),
         false <- Enum.any?(s.cards, fn {_, c} -> c.ref == card.ref end),
         {:ok, next} <- requested(s, card, OneShot.attended?(s.scope)) do
      {:ok, next}
    else
      _ -> {:end_turn, s, "failed", "unsupported_decision"}
    end
  end

  defp event(s, %{"type" => "resolved", "ref" => ref}) do
    with {id, %{untold: false}} <- Enum.find(s.cards, fn {_, c} -> c.ref == ref end),
         {:ok, _} <- transition(s, {:resolve, id}) do
      left = Map.delete(s.cards, id)
      Activity.publish(s.scope, s.r, if(left == %{}, do: :resolved, else: :needs_input))
      {:ok, %{s | cards: left}}
    else
      {id, %{untold: true}} -> {:ok, %{s | cards: Map.delete(s.cards, id)}}
      _ -> {:error, :invalid_resolution}
    end
  end

  # The program ended the turn as done and said the last of it itself (`FermixCoding.Driver`).
  # Its session does not stay loaded.
  defp event(
         %{bound: true, cards: cards} = s,
         %{"type" => "result", "outcome" => "completed", "unmetered" => true}
       )
       when cards == %{},
       do: {:end_turn, plan_asked(%{s | reported: true}), "completed", nil}

  defp event(
         %{bound: true, cards: cards} = s,
         %{"type" => "result", "outcome" => "completed", "idle" => true}
       )
       when cards == %{},
       do: {:rest, %{s | reported: true}}

  defp event(%{bound: true} = s, %{"type" => "result", "outcome" => status})
       when is_map_key(@outcomes, status) do
    reported = %{s | reported: true}

    if status == "completed" and s.cards != %{},
      do: {:end_turn, reported, "failed", "pending_decision"},
      else: {:end_turn, reported, status, nil}
  end

  # The failure word is Fermix's; the words beside it are the provider's own, or
  # the line its program wrote that is no message. Which check a driver failed
  # goes to this computer's log alone.
  defp event(s, %{"type" => "error"} = ev) do
    case Wire.failure_code(ev) do
      {:ok, code} ->
        :ok = logged(s, code, Wire.failure_detail(ev))
        said = Wire.failure_words(ev) || shown(Wire.failure_line(ev))
        {:end_turn, %{s | said: said, reported: true}, "failed", unopened(s, code)}

      :error ->
        {:error, :unexpected_event}
    end
  end

  defp event(_, _), do: {:error, :unexpected_event}

  # A program that was told where to go back to as it started, and ended before it opened the
  # session, found no such place. It had no message yet.
  defp unopened(%{bound: false, c: %{rewind: %{by: :launch}}}, "native_error"), do: "not_rewound"
  defp unopened(_s, code), do: code

  defp begins(s, id, model) do
    with {:ok, :observed} <- transition(s, {:observed, id, model}) do
      if model, do: Activity.publish(s.scope, s.r, :running)
      # The turn takes a steer from here on, so a message that waits may go.
      :ok = Activity.look(s.scope.opts)
      opened(%{s | started: true, seen: model, turn_ref: Segments.reference(s.r.task_id, id)})
    end
  end

  defp logged(_s, _code, nil), do: :ok

  defp logged(s, code, detail),
    do: Logger.warning("Coding turn #{s.r.turn_id} failed #{code}: #{detail}")

  # The CLI refused to title its new session (`cli_name/2`): said once, in
  # Fermix's words.
  defp title_refused(s, reason) do
    Logger.warning(
      "Coding turn #{s.r.turn_id}: #{s.c.agent} did not make the new session a title " <>
        "(#{reason}), so Code keeps the one from its first prompt"
    )

    s
  end

  defp without_tools(s, reason) do
    Logger.warning(
      "Coding turn #{s.r.turn_id}: #{s.c.agent} runs without the tools to message other " <>
        "sessions (#{Text.truncate(reason, 300)})"
    )

    s
  end

  # The steer the worker names, and the others the agent has yet to read.
  defp steer_of(s, ref) do
    case Enum.split_with(s.steers, &(&1.ref == ref)) do
      {[steer], others} -> {:ok, steer, others}
      {[], _all} -> :error
    end
  end

  defp held(%{from: {_, _} = from} = steer) do
    GenServer.reply(from, {:ok, %{accepted: true, queued: true}})
    %{steer | from: nil}
  end

  defp held(steer), do: steer

  defp refused_steer(s, ref) do
    case steer_of(s, ref) do
      {:ok, %{message: nil} = steer, others} ->
        unread(%{s | steers: others}, steer)

      {:ok, %{message: id}, others} ->
        :ok = back(s, id)
        {:ok, %{s | steers: others}}

      :error ->
        {:error, :unexpected_event}
    end
  end

  # The caller who waits for what came of this control, among those of its kind.
  defp control_answered(s, waiting, ref, answer) do
    case Map.pop(Map.fetch!(s, waiting), ref) do
      {nil, _others} ->
        {:error, :unexpected_event}

      {from, others} ->
        GenServer.reply(from, answer)
        {:ok, Map.put(s, waiting, others)}
    end
  end

  # A view moves for the goal at once, and then again once its time is over.
  defp goal_shown(s) do
    Process.send_after(
      self(),
      :goal_moves,
      Keyword.get(s.scope.opts, :goal_moves_ms, @goal_moves_ms)
    )

    item(%{s | goal_moved: false}, %{}, fn s, _none -> Activity.moved(s) end)
  end

  # The agent never reads this steer of the owner's. An owner told that the CLI
  # held it finds that said in the view, with the words.
  defp unread(s, %{from: nil, text: text}) do
    unread = s.unread ++ [text]
    notice = named(Protocol.unread_steer(s.r.turn_id, length(unread), text))
    item(%{s | unread: unread}, notice)
  end

  defp unread(s, %{from: from}) do
    GenServer.reply(from, {:error, :steering_unavailable})
    {:ok, s}
  end

  # A message the agent did not take waits again. Should the store not say so
  # now, the end of this turn does (`Store.Messages.settled/3`).
  defp back(s, id) do
    case messages(s, {:back, id, "steering_unavailable"}) do
      {:ok, point} ->
        :ok = Telemetry.message(point)

      {:error, reason} ->
        Logger.warning("Coding message #{id} waits for its turn's end: #{inspect(reason)}")
    end
  end

  # What the owner says sets how deep an exchange of messages is back to
  # nothing (`Store.Messages`). Left as it was, a message is refused too early.
  defp taken(s, %{message: nil, from: from}) do
    with {:error, reason} <- messages(s, {:owner_word, s.r.turn_id}) do
      Logger.warning("Coding turn #{s.r.turn_id} keeps its depth: #{inspect(reason)}")
    end

    if from, do: GenServer.reply(from, {:ok, %{accepted: true}})
    s
  end

  defp taken(s, %{message: id}) do
    s = read(s, id)
    :ok = Activity.look(s.scope.opts)
    s
  end

  # Its agent has the message, so it is never sent again: what the store does
  # not record now it does as the turn ends.
  defp read(s, nil), do: s

  defp read(s, id) do
    case messages(s, {:read, id, s.r.turn_id}) do
      {:ok, point} ->
        :ok = Telemetry.message(point)

      {:error, reason} ->
        Logger.warning("Coding message #{id} is recorded as read later: #{inspect(reason)}")
    end

    %{s | replies: Replies.read(s.replies, id)}
  end

  # Who calls a tool from this turn, and whether it is still the turn's to call.
  defp caller(s) do
    over = s.stopping or not is_nil(s.outcome) or not is_nil(s.rest)
    who = %{scope: s.scope, task_id: s.r.task_id, turn_id: s.r.turn_id, agent: s.c.agent}
    Map.put(who, :over, over)
  end

  defp tool_answered(s, job, answer) do
    {{ref, name}, calls} = Map.pop(s.calls, job)
    {text, error} = if is_atom(answer), do: SessionTools.failed(name, answer), else: answer
    reply = %{type: "tool_answer", ref: ref, text: text, error: error}

    with false <- caller(s).over,
         {:error, reason} <- input(s, reply) do
      Logger.warning("Coding turn #{s.r.turn_id}: a tool's answer was lost: #{inspect(reason)}")
    end

    %{s | calls: calls}
  end

  defp tasks(s), do: Keyword.get(s.scope.opts, :task_supervisor, FermixCore.TaskSupervisor)

  # A program that has no list of models to ask for says its own name for each as a
  # session opens. They are recorded as a list's are (`Store.ModelLabels`), before the
  # session's row names its model, and the apps read again the rows that they changed.
  defp named(s, names) when is_map(names) and map_size(names) > 0 do
    save = {:catalog, {:model_labels, s.c.agent, names}}

    with {:ok, rows} <- MachineStore.operation(save, server: s.scope.store) do
      if rows > 0, do: Activity.announce(s.scope, {:coding_index, s.scope.executor_id})
      :ok
    end
  end

  defp named(_s, _none), do: :ok

  # The program opened the session with the folders of this turn, which it may keep for good
  # (`ExtraFolders.take/3`).
  defp opened_in(%{c: %{listed: had, extra_folders: now}} = s) when had != now,
    do: with({:ok, :opened_in} <- transition(s, {:opened_in, now}), do: :ok)

  defp opened_in(_s), do: :ok

  defp bind_failure(_s, :vendor_config_changed), do: "access_changed"

  defp bind_failure(_s, reason)
       when reason in [:access_changed, :folder_unreadable, :stale_spec, :binding_mismatch],
       do: Atom.to_string(reason)

  defp bind_failure(_s, reason) when reason in [:invalid_transition, :invalid_offer],
    do: "invalid_event"

  defp bind_failure(_s, {:store_unavailable, _}), do: "store_unavailable"
  defp bind_failure(_s, {:store_failed, _}), do: "operation_failed"
  defp bind_failure(s, reason), do: folded(s, reason, "input_failed")

  defp verified(%{stopping: true} = s, _, _), do: {:noreply, s}
  defp verified(%{outcome: outcome} = s, _, _) when not is_nil(outcome), do: {:noreply, s}

  defp verified(s, ev, :ok) do
    case event(%{s | resume_cli: nil}, ev) do
      {:ok, next} -> {:noreply, next}
      {:end_turn, next, result, reason} -> halt(next, result, reason)
      {:error, reason} -> halt(s, "failed", folded(s, reason, "resume_unconfirmed"))
    end
  end

  defp verified(s, _, {:error, held}) when held in [:external_writer, :held_elsewhere],
    do: halt(s, "failed", Atom.to_string(held))

  defp verified(s, _, {:error, reason}),
    do: halt(s, "failed", folded(s, reason, "resume_unconfirmed"))

  @impl true
  def terminate(_, %{claim: {%Task{} = job, _}}) do
    Task.shutdown(job, :brutal_kill)
    :ok
  end

  def terminate(_, %{plan_check: {:asking, job}}) do
    Task.shutdown(job, :brutal_kill)
    :ok
  end

  def terminate(_, _), do: :ok

  defp answered(s, %{"kind" => "reply", "phase" => "final", "text" => text}),
    do: %{s | replies: Replies.said(s.replies, s.turn_ref, text), reply: text}

  defp answered(s, _), do: s

  # What the agent was sent, as history will show it.
  defp said(text, attached) do
    item = text |> Items.message(Attachments.shown(attached)) |> named()
    if item["from"], do: Map.update!(item, "from", &named/1), else: item
  end

  # But for a goal's words, which history has as no message of the owner's.
  defp goal_words(item, %{goal: _}), do: Map.put(item, "goal", true)
  defp goal_words(item, _beside), do: item

  defp named(fields), do: Map.new(fields, fn {key, value} -> {to_string(key), value} end)

  defp opened(%{asked: nil} = s), do: {:ok, s}
  defp opened(%{asked: message} = s), do: item(%{s | asked: nil}, message, &Activity.opening/2)

  defp item(s, ev, add \\ &Activity.append/2) do
    s = answered(s, ev)
    tick = s.activity_tick || Process.send_after(self(), :activity, 350)
    ev = if s.turn_ref, do: Map.put(ev, "turn_ref", s.turn_ref), else: ev
    updated = add.(%{s | observed_at: System.system_time(:second)}, ev)

    changed =
      for role <- [:phone, :desktop],
          Activity.position(s, role) != Activity.position(updated, role),
          into: s.positions,
          do: {role, Activity.position(updated, role)}

    {:ok, %{updated | activity_tick: tick, positions: changed}}
  end

  defp open_card(s, id) do
    case s.cards[id] do
      %{answered: true} -> {:error, :already_resolved}
      %{} = card -> {:ok, card}
      nil -> {:error, :already_resolved}
    end
  end

  # A request waits for its owner, as every app is told. Of one that nobody is there to answer
  # none is (`untold`).
  defp requested(s, card, true = _attended?) do
    with {:ok, _} <- transition(s, {:question, card.id, card.digest, card.worker}) do
      Activity.publish(s.scope, s.r, :needs_input)
      {:ok, put_in(s.cards[card.id], Map.put(card, :untold, false))}
    end
  end

  defp requested(s, card, false), do: {:ok, turned_down(s, Map.put(card, :untold, true))}

  # It gets its no as it comes, by the way an owner's goes. Where it has none, or can be given
  # none, the turn is stopped, and no app is shown a card of it until then.
  defp turned_down(s, card) do
    with {:ok, no} <- Decision.no(card),
         {:ok, response} <- Decision.answer(card, no),
         {:ok, next} <- authorized(s),
         refusal = {:refused, card.id, card.digest, card.worker, s.scope.actor},
         {:ok, :refused} <- transition(next, refusal) do
      {_reply, next} = respond(next, card, card.choices[no["choice_id"]], response, :nobody)
      next
    else
      why ->
        Logger.warning(
          "Coding turn #{s.r.turn_id} is stopped: nobody is there to answer what it asked, " <>
            "and it could not be refused (#{inspect(why)})"
        )

        send(self(), :unanswerable)
        put_in(s.cards[card.id], Map.put(card, :answered, true))
    end
  end

  defp preview(s, card, req, actor) do
    with {:ok, :current} <- transition(s, {:rule_preview, req["expected_rev"]}),
         do: Decision.preview(card, req, actor)
  end

  # The reply and the state the turn goes on with: access checked again may
  # have found settings the owner took meanwhile.
  defp answer(s, actor, req) do
    with {:ok, card} <- open_card(s, req["decision_id"]),
         {:ok, response} <- Decision.answer(card, req, actor),
         {:ok, s} <- authorized(s) do
      claim(s, card, actor, req, response)
    else
      {:error, reason} -> {{:error, reason}, s}
    end
  end

  defp claim(s, card, actor, req, response) do
    case transition(s, {:claim, card.id, card.digest, card.worker, actor, req}) do
      {:ok, :claimed} -> respond(s, card, card.choices[req["choice_id"]], response, :owner)
      {:error, reason} -> {{:error, reason}, s}
    end
  end

  defp respond(s, card, choice, response, by) do
    :ok = confirm(s, choice)

    case input(s, said_by(response, by)) do
      :ok ->
        cards = Map.put(s.cards, card.id, Map.put(card, :answered, true))
        {{:ok, %{accepted: true}}, %{s | cards: cards, refused: refusals(s, card, choice, by)}}

      {:error, _reason} ->
        send(self(), :answer_failed)
        {{:error, :outcome_unknown}, s}
    end
  end

  # Its driver tells the agent who said no, where the program takes words with one.
  defp said_by(response, :owner), do: response
  defp said_by(response, :nobody), do: Map.put(response, :by, "nobody")

  defp refusals(s, card, %{"kind" => no}, by) when no in ~w(deny cancel),
    do: OneShot.refused(s.refused, card, by)

  defp refusals(s, _card, _choice, _by), do: s.refused

  # A confirmed rule is kept with the folder's checks before the answer goes out,
  # which goes out whatever comes of that.
  defp confirm(s, %{"kind" => "save_rule", "update" => update, "rule" => %{"match" => match}}) do
    _kept = ConfigReview.keep_rule(s.scope.store, s.c, update, match)
    :ok
  end

  defp confirm(_s, _choice), do: :ok

  # Access is checked again before a launch, a resume, the prompt, a steer,
  # a rule preview and an answer. A folder or grant that changed
  # (`@access_changes`), or a grant withdrawn or moved on is changed access;
  # project settings nobody reviewed (`config/2`) are the owner's to review,
  # and end a turn that has yet to begin. Any other reason passes
  # as it came, for each caller to name: a store fault, a folder the
  # computer may not read, or settings it cannot verify, none of which is a
  # change of access. The turn goes on with the state the check returns.
  defp authorized(s) do
    with :ok <- Folders.recheck(s.c, s.scope, s.scope.opts),
         {:ok, own} <- VendorConfig.project(s.c.root, s.c.cwd),
         {:ok, extra} <- ExtraFolders.recheck(s.scope, s.c),
         {:ok, s} <- config(s, own, extra),
         :ok <- granted(s) do
      {:ok, s}
    else
      {:error, reason} when reason in @access_changes -> {:error, :access_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  # A run's turn began in the folder the run was admitted on, which needs no approval of Code's
  # (`Execution`), so none that is given or taken back meanwhile is a change to it.
  defp granted(%{scope: scope}) when is_run(scope), do: :ok

  defp granted(%{scope: scope, c: %{folder_id: id, folder_revision: seen}}) do
    case MachineStore.operation({:catalog, {:folder, scope, id}}, server: scope.store) do
      {:ok, %{approved: true, revision: ^seen}} -> :ok
      {:ok, _moved} -> {:error, :access_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  # The project's settings as `files` finds them: as the turn last saw them, or
  # as the folder's check holds them by now, since the owner accepted them or
  # confirmed the rule that was saved there, in this session or another. Any
  # other difference waits for the owner's review.
  defp config(s, own, extra) do
    files = Map.merge(own, extra)
    fingerprint = Protocol.digest(files)

    if fingerprint == s.c.fingerprint do
      {:ok, s}
    else
      case ConfigReview.holds(s.scope.store, s.r.turn_id, files) do
        {:ok, true} -> {:ok, %{s | c: Map.merge(s.c, seen(own, files, fingerprint))}}
        {:ok, false} -> {:error, :vendor_config_changed}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp seen(own, files, fingerprint),
    do: %{vendor_config: files, fingerprint: fingerprint, entered: Protocol.digest(own)}

  # Hands the agent its message, which it has already where it was part of the launch.
  # A session that is to be shortened is sent none: its driver says so to the program
  # in the program's own way, with the owner's words on what to keep. They are no
  # message of theirs in the view.
  defp told(%{c: %{action: "compact"}} = s) do
    words = if is_binary(s.prompt), do: %{text: s.prompt}, else: %{}
    with :ok <- input(s, Map.put(words, :type, "compact")), do: {:ok, nil}
  end

  # Neither is one that only has its files back. Its driver is told from which message.
  defp told(%{c: %{action: "restore_files", rewind: %{message: id}}} = s) do
    with :ok <- input(s, %{type: "restore_files", message: id}), do: {:ok, nil}
  end

  # Or one that goes on with the goal it has.
  defp told(%{c: %{action: "resume_goal"}} = s),
    do: with(:ok <- input(s, %{type: "resume_goal"}), do: {:ok, nil})

  defp told(s) do
    if had?(s), do: {:ok, s.prompt}, else: sent(s)
  end

  defp sent(s) do
    with {:ok, text} <- Spec.instruction(s.scope, s.c, s.prompt),
         message = text |> Attachments.send(s.c[:attached]) |> Map.merge(s.beside),
         :ok <- input(s, Map.merge(message, back_to(s, "continue"))),
         do: {:ok, text}
  end

  defp had?(s), do: match?(%{launched_as: %{message: :argument}}, s)

  defp input(s, record) do
    with {:ok, json} <- Jason.encode(record), do: WorkerManager.input(s.stream, json <> "\n")
  end

  # The first to stop a turn is what ends it: a Stop already under way when
  # the engine stops stays the owner's.
  defp stopping(s, reason), do: %{s | stopping: true, reason: reason, cards: %{}}

  defp time_over(s) do
    :ok = OneShot.expired(s.scope, s.c.trace)
    stopped_short(s, :time_over, "timeout")
  end

  # A run's turn is stopped as its owner would stop it. Nobody is there to try again, so a
  # store that can't keep that it is being stopped does not hold it up.
  defp stopped_short(s, why, reason) do
    with {:error, reason} <- transition(s, why) do
      Logger.warning("Coding turn #{s.r.turn_id} is not shown as stopping: #{inspect(reason)}")
    end

    :ok = Activity.publish(s.scope, s.r, :stopping)
    {:noreply, stopping(s, reason), {:continue, :stop}}
  end

  # The owner gave up no goal as the engine stops, so its program keeps it as it is.
  defp interrupt(%{reason: "engine_stopped"}), do: %{type: "interrupt", goal: "kept"}
  defp interrupt(_s), do: %{type: "interrupt"}

  defp stop_ms(%{reason: "engine_stopped", launched_as: %{stop_ms: ms}}),
    do: min(ms, @engine_stop_ms)

  defp stop_ms(%{launched_as: %{stop_ms: ms}}), do: ms

  defp transition(s, event), do: operation(s, {:transition, s.r, event})
  defp operation(s, event), do: MachineStore.operation({:turn, event}, server: s.scope.store)
  defp messages(s, op), do: MachineStore.operation({:message, op}, server: s.scope.store)

  defp halt(s, result, reason) do
    case WorkerManager.cancel(s.stream) do
      :ok -> {:noreply, %{s | outcome: result, reason: reason}}
      {:error, :stale_operation} -> {:noreply, %{s | outcome: result, reason: reason}}
      {:error, _reason} -> unconfirmed(%{s | outcome: result, reason: reason}, "stop_unconfirmed")
    end
  end

  # Whether the plan stopped a turn that its program ended as done is asked before the turn is
  # recorded: an app is told once how it ended. The question has the bounds of its own parts
  # (`LimitsReached.used_up/2`). Where there is nothing to ask the turn is done.
  defp plan_asked(s) do
    scope = s.scope
    turn = at_limit(s)

    if LimitsReached.asks?(turn) do
      job = Task.Supervisor.async_nolink(tasks(s), fn -> LimitsReached.used_up(scope, turn) end)
      %{s | plan_check: {:asking, job}}
    else
      s
    end
  end

  defp plan_told(s, {:ok, []}), do: %{s | plan_check: :not_used_up}

  defp plan_told(s, {:ok, limits}),
    do: %{s | plan_check: {:used_up, limits}, outcome: "failed", reason: "quota"}

  defp plan_told(s, {:error, reason}) do
    Logger.warning(
      "Coding turn #{s.r.turn_id}: its last words used no model, and the plan could not be asked whether it is used up (#{inspect(reason)}), so the turn counts as completed"
    )

    %{s | plan_check: :no_answer}
  end

  # Nobody waits for the answer any more, but one that is here already counts.
  defp plan_dropped(%{plan_check: {:asking, job}} = s) do
    case Task.shutdown(job, :brutal_kill) do
      {:ok, answer} -> plan_told(s, answer)
      _none -> plan_told(s, {:error, :not_waited_for})
    end
  end

  defp plan_dropped(s), do: s

  # The plan's part is over. The turn is recorded now where its program went first.
  defp over(%{worker_gone: true} = s), do: settle(s, s.outcome, s.reason)
  defp over(s), do: {:noreply, s}

  # An end of the CLI the worker could not confirm fences the session's
  # row: it counts, and its folder stays reserved, until the fence check
  # proves the process group gone. A turn whose agent gave its result keeps
  # that outcome and its words; any other is unknown, for the worker's reason.
  defp unconfirmed(%{reported: true} = s, why) do
    s = plan_dropped(s)

    Logger.warning(
      "Coding turn #{s.r.turn_id}: its CLI's end was not confirmed (#{why}); it keeps its outcome #{s.outcome} and its folder stays reserved until its process group is proven gone"
    )

    settle(s, s.outcome, s.reason, :fence)
  end

  defp unconfirmed(s, why), do: settle(s, "unknown", why, :fence)

  # An incomplete comparison leaves the review pending, including after a
  # crash. A rule the owner confirmed is taken into the folder's checks first
  # (`config/2`); any other change is the review's.
  defp final_config(s) do
    case VendorConfig.project(s.c.root, s.c.cwd) do
      {:ok, own} ->
        extra = ExtraFolders.left(s.c)
        {settled(s, own, extra), Map.merge(own, extra)}

      {:error, reason} ->
        {s, {:unverified, reason}}
    end
  end

  defp settled(s, own, extra) do
    case config(s, own, extra) do
      {:ok, next} ->
        next

      {:error, :vendor_config_changed} ->
        s

      {:error, reason} ->
        Logger.warning(
          "Coding turn #{s.r.turn_id}: the folder's settings check could not be read (#{inspect(reason)}); a rule saved there waits for a review"
        )

        s
    end
  end

  # Nothing ended the turn before its CLI did.
  defp closed(s, result) do
    s = ended(s, result)
    settle(s, without_result(s), s.reason)
  end

  # The exit code is not a word the apps know: it goes to the log. The CLI's last
  # words go there and to the app, which else would show no reason that a person
  # can act on, such as a CLI that must be updated before it runs.
  defp ended(s, {:ok, %{exit: code} = exit} = result) when is_integer(code) do
    Logger.warning(
      "Coding turn #{s.r.turn_id}: the CLI exited #{code} without a result#{last_words(exit)}"
    )

    %{s | reason: Wire.reason(result), said: shown(exit[:stderr])}
  end

  defp ended(s, result), do: %{s | reason: Wire.reason(result)}

  # What it means that the CLI ended, or never named its session, and gave no
  # result, by its launch's own word. Before the agent had the message nothing
  # ran, whatever the launch says.
  defp without_result(%{launched_as: %{no_result: :unknown}} = s),
    do: if(had?(s) or s.bound, do: "unknown", else: "failed")

  defp without_result(_s), do: "failed"

  # What a program wrote itself, for the app beside the failure (`Wire.last_words/2`),
  # scrubbed of secrets as the log's is.
  defp shown(text), do: Wire.last_words(text, &Text.scrub/1)

  defp last_words(%{stderr: text}),
    do: ". Its last words on stderr: " <> Text.truncate(Text.scrub(text), 2_000)

  defp last_words(%{stderr_error: posix}), do: ". Its stderr could not be read (#{posix})"
  defp last_words(_exit), do: ""

  defp settle(s, outcome, reason, release \\ :release) do
    s = record(s, outcome, reason, release)
    :ok = resting(s, :unloading)
    {:stop, :normal, Map.drop(s, [:cards, :prompt, :phone, :desktop])}
  end

  # The session runs no turn from here on, which its entry says. What a caller still waits for
  # its goal to have is done with the session at rest (`Goal.change/3`). An owner that ends with
  # nobody waiting takes its entry along.
  defp resting(%{goals: none}, :unloading) when none == %{}, do: :ok

  defp resting(s, as) do
    {_, _} = Registry.update_value(registry(s.scope), key(s.scope, s.r.task_id), fn _ -> as end)
    for {_ref, from} <- s.goals, do: GenServer.reply(from, {:error, :turn_over})
    :ok
  end

  defp record(s, outcome, reason, release) do
    s = s |> left_unread() |> left_unanswered()
    {s, current} = if release != :fence, do: final_config(s), else: {s, nil}

    record =
      Map.merge(s.r, %{
        usage: s.usage,
        failure: Protocol.failure(reason),
        # The provider's words travel only with the failure they explain.
        vendor_message: if(reason == s.reason, do: s.said),
        answers: Replies.answers(s.replies),
        unread: s.unread,
        after_config: current
      })

    record = Map.merge(record, run_end(s, outcome, reason, record.vendor_message))

    case operation(s, {:settle, record, outcome, release}) do
      {:ok, change} ->
        :ok = Activity.exchanged(s.scope, change[:messages] || [])
        :ok = forget_account(s, record.failure)
        :ok = forget_facts(s, record.failure)
        :ok = Telemetry.finish(s.c.trace, outcome, reason)
        Activity.publish(s.scope, s.r, Map.fetch!(@outcomes, outcome))
        :ok = ConfigReview.moved(s.scope, change[:config_found] || [])
        _asked = read_git(s)
        :ok = find_limits(s, outcome, record.failure)

      {:error, error} ->
        exit({:outcome_not_recorded, error})
    end

    s
  end

  # The home's own run ends with its turn, and with what that knows.
  defp run_end(%{scope: scope} = s, outcome, reason, words) when is_run(scope) do
    known = %{
      reason: reason,
      reply: s.reply,
      words: words,
      native_id: s.binding["native_id"],
      model: s.seen || s.binding["model"],
      usage: s.usage,
      refused: s.refused,
      plan: s.plan_check
    }

    %{run_end: OneShot.ended(scope, s.c, outcome, known)}
  end

  defp run_end(_s, _outcome, _reason, _words), do: %{}

  # What the agent had not read as its turn ended it never reads. The owner
  # hears so of each steer, in the order they were sent; a message is the
  # store's, which settles it with the turn (`Store.Messages.settled/3`).
  defp left_unread(s) do
    for %{message: nil} = steer <- s.steers, reduce: %{s | steers: []} do
      s ->
        {:ok, s} = unread(s, steer)
        s
    end
  end

  # What a step left running ends with the turn, so none of these stops was made.
  defp left_unanswered(s) do
    for {_ref, from} <- s.stops, do: GenServer.reply(from, {:error, :step_not_stopped})
    %{s | stops: %{}, stoppable: []}
  end

  # A turn that found its CLI signed out ends the answer kept for its
  # account, whatever the sign-in file shows: the next Send asks the CLI.
  defp forget_account(%{scope: scope, c: c}, failure) do
    if failure in Protocol.account_failures(),
      do: AccountCheck.forget({scope.home, scope.owner, c.agent}, scope.opts),
      else: :ok
  end

  defp forget_facts(%{scope: scope, c: c} = s, failure) when failure in @refuted do
    with {:error, reason} <- ProgramOffers.drop(scope, c.agent) do
      Logger.warning("Coding turn #{s.r.turn_id} keeps what was offered: #{inspect(reason)}")
    end

    AgentFacts.forget({scope.home, scope.owner, c.agent}, scope.opts)
  end

  defp forget_facts(_s, _failure), do: :ok

  # Once the store has ended the turn, the session's reader reads its
  # folder's Git state as the turn left it, while this process answers; a
  # changed one is a row change.
  defp read_git(s) do
    task = s.c |> Map.take([:folder_id, :root, :cwd, :agent]) |> Map.put(:task_id, s.r.task_id)
    Changes.refresh(s.scope, task)
  end

  # A harness that refused the turn at a limit is asked which, once the turn is recorded and
  # told. This process does not wait for it, and the turn gets what was found as a row change.
  # One whose plan was asked before it was recorded is asked nothing more.
  defp find_limits(%{plan_check: {:used_up, limits}} = s, _outcome, _failure),
    do: LimitsReached.keep(s.scope, at_limit(s), limits)

  defp find_limits(s, "failed", failure) do
    if failure in Protocol.limit_failures(),
      do: LimitsReached.find(s.scope, at_limit(s)),
      else: :ok
  end

  defp find_limits(_s, _outcome, _failure), do: :ok

  # The model as the turn's record has it: what it was seen to run on, else what it was bound
  # to, else what was asked for.
  defp at_limit(%{r: r, c: c} = s) do
    model = s.seen || s.binding["model"] || c.model
    %{task_id: r.task_id, turn_id: r.turn_id, agent: c.agent, account: c[:login], model: model}
  end

  # The outcome is recorded and nothing in the session runs: it stays loaded
  # and idle, holding its slot, for the next Send.
  defp retain(s) do
    s = record(s, "completed", nil, :idle)
    :ok = flush(s)
    loaded = loaded_with(s)
    profile = {s.scope.home, s.scope.owner, s.c.agent}
    own = {s.binding["native_id"], s.stream.pgid}
    # `release/2` reads this entry by profile, `yield/3` by the session's own
    # process. A displacement needs no lookup: the store watches this owner
    # and asks it to unload (`Harness.MachineStore`).
    {:ok, _} = Registry.register(streams(s.scope), :retained, {profile, own})

    :ok = resting(s, {:idle, loaded})
    token = make_ref()
    Process.send_after(self(), {:expire, token}, @retain_ms)

    kept = %{
      rest: {:idle, token},
      loaded: loaded,
      cards: %{},
      activity_tick: nil,
      positions: %{}
    }

    {:noreply, Map.merge(Map.drop(s, [:phone, :desktop, :prompt]), kept)}
  end

  defp flush(%{activity_tick: nil}), do: :ok

  defp flush(s) do
    Process.cancel_timer(s.activity_tick)
    Activity.progress(s.scope, s.r, s.positions)
    :ok
  end

  # What the next Send must match to run in this process: the same thread,
  # CLI account, permissions, effort, positions of Ultracode and fast mode,
  # model, folders and project configuration, of which the session's own
  # folder's (`entered`) is what its choices are read by (`Options`). The turn
  # is the last that has a name in the session's history, which a shortened
  # session's own may not.
  defp loaded_with(s) do
    %{
      thread_id: s.r.thread_id,
      agent: s.c.agent,
      login: s.c[:login],
      generation: s.r.generation,
      turn_ref: s.turn_ref || s.loaded[:turn_ref] || s.c[:turn_before],
      host: s.c[:host],
      permissions: s.c[:permissions],
      effort: s.c[:effort],
      ultracode: s.c[:ultracode],
      fast: s.c[:fast],
      extra_folders: s.c[:extra_folders],
      models: Enum.uniq(Enum.reject([s.c.model, s.binding["model"], s.seen], &is_nil/1)),
      fingerprint: s.c.fingerprint,
      entered: s.c.entered,
      binding: s.binding
    }
  end

  # A follow-up on a kept session: a new turn on the same lease, in the same
  # loaded process. A refused one leaves the session kept as it was. A begin
  # the store did not answer in time may have committed after all: the
  # session unloads and this owner ends, as a cold start's does, so the store
  # ends the turn it reserved.
  defp follow(scope, c, req, program, s) do
    case begin_turn(scope, c, streams(scope)) do
      {{:ok, {:new, r}}, c} ->
        resumed(scope, r, c, req, program, s)

      {{:ok, {:duplicate, r}}, c} ->
        :ok = Attachments.release(c[:attached])
        {:reply, {:ok, r}, s}

      {{:error, {:store_unavailable, _} = reason}, c} ->
        :ok = Attachments.release(c[:attached])
        unanswered(unload(s), reason)

      {{:error, reason}, c} ->
        :ok = Attachments.release(c[:attached])
        {:reply, {:error, reason}, s}
    end
  end

  defp unanswered({:noreply, s}, reason), do: {:reply, {:error, reason}, s}
  defp unanswered({:stop, :normal, s}, reason), do: {:stop, :normal, {:error, reason}, s}

  defp resumed(scope, r, c, req, program, s) do
    :ok = Telemetry.start(c.trace)
    :ok = Registry.unregister(streams(scope), :retained)
    {_, _} = Registry.update_value(registry(scope), key(scope, r.task_id), fn _ -> nil end)
    state = turn_state(scope, r, c, req, program)
    # Its process is there already, so the message is sent to it, however it was launched.
    state = put_in(state.launched_as.message, :sent)

    # So is the part that is there of what it was saying.
    {:reply, {:ok, r}, Map.merge(state, Map.take(s, [:stream, :watch, :loaded, :goal, :buffer])),
     {:continue, :resume}}
  end

  defp kept(%{rest: {:idle, token}} = s, {:expire, token}), do: unload(s)

  defp kept(%{rest: {:idle, _}} = s, message)
       when message in [:revoked, :release, :engine_stopping],
       do: unload(s)

  defp kept(%{rest: {:idle, _}, r: %{generation: g}} = s, {:unload, g}), do: unload(s)

  # Output from a kept session means it no longer rests, but for a refusal
  # of the title its CLI was still making as its turn ended, the word that it
  # lost Fermix's tools, what it says of the owner's plan, and that its commands
  # changed. A list of them can come in parts.
  defp kept(%{rest: {:idle, _}, stream: %{ref: ref}} = s, {:command_host_data, ref, data}) do
    :ok = WorkerManager.ack(s.stream)
    data = s.buffer <> data
    s = %{s | buffer: ""}

    case aside(data) do
      {:title, reason} -> {:noreply, title_refused(s, reason)}
      {:tools, reason} -> {:noreply, without_tools(s, reason)}
      {:usage_note, note} -> {:noreply, usage_noted(s, note)}
      {:commands_changed, listed} -> {:noreply, relisted(s, listed)}
      :part -> {:noreply, %{s | buffer: data}}
      :error -> unload(s)
    end
  end

  defp kept(%{stream: %{ref: ref}} = s, {:command_host_exit, ref, result}) do
    Process.demonitor(s.watch, [:flush])

    if WorkerManager.unconfirmed?(result),
      do:
        Logger.warning(
          "Coding session #{s.r.thread_id}: its unload was not confirmed (#{Wire.reason(result)}); its slot stays counted until its process group is proven gone"
        )

    {:stop, :normal, s}
  end

  defp kept(%{watch: ref} = s, {:DOWN, ref, :process, _, _}), do: {:stop, :normal, s}
  defp kept(s, _message), do: {:noreply, s}

  # The worker sends one event a chunk, and a longer one in several
  # (`FermixCoding.Session`).
  defp aside(data) do
    case Jason.decode(data) do
      {:ok, %{"type" => "tools_unavailable", "reason" => reason}} when is_binary(reason) ->
        {:tools, reason}

      {:ok, %{"type" => "usage_note", "note" => note}} when is_map(note) ->
        {:usage_note, note}

      {:ok, %{"type" => "commands_changed"} = event} ->
        with {:ok, listed} <- Wire.listed(event), do: {:commands_changed, listed}

      {:ok, event} ->
        with {:ok, "title", reason, _ref} <- Wire.rejected(event),
             do: {:title, reason},
             else: (_ -> :error)

      {:error, _} ->
        if String.ends_with?(data, "\n") or byte_size(data) > @limit, do: :error, else: :part
    end
  end

  # It is of the account the turn was prepared for, and is taken in before
  # anything this process asks of the plan after it.
  defp usage_noted(%{scope: scope, c: c} = s, note) do
    :ok = UsageCheck.noted({scope.home, scope.owner, c.agent}, c[:login], note, scope.opts)
    s
  end

  # A list that came with the word is the folder's now, each entry as the harness says it is run.
  # Without one, or where the harness reads the list, that read is the one that is out of date.
  defp relisted(%{scope: scope, c: c} = s, listed) do
    :ok =
      if listed && Harnesses.can?(c.agent, :commands_said) do
        said = Harnesses.fetch!(c.agent).commands_said(listed)
        AgentFacts.relisted(scope, c.agent, c.folder_id, Commands.kept(c.agent, said))
      else
        AgentFacts.relisted(scope, c.agent, c.folder_id)
      end

    s
  end

  # The slot frees only once the worker confirms the exit of the session's
  # own process group; until then the session counts as unloading. If the
  # worker cannot be asked, this owner ends and the store marks the session
  # releasing, still counted, for the fence check to prove.
  defp unload(s) do
    :ok = Registry.unregister(streams(s.scope), :retained)

    {_, _} =
      Registry.update_value(registry(s.scope), key(s.scope, s.r.task_id), fn _ -> :unloading end)

    :ok = closing(s)

    case WorkerManager.cancel(s.stream) do
      :ok ->
        {:noreply, %{s | rest: :unloading}}

      {:error, :stale_operation} ->
        {:noreply, %{s | rest: :unloading}}

      {:error, reason} ->
        Logger.warning("Coding session #{s.r.thread_id}: could not unload (#{inspect(reason)})")
        {:stop, :normal, s}
    end
  end

  # The CLI writes to its session as it closes. Without this mark, those
  # records read as another app's until the store learns the process is gone.
  defp closing(%{r: r, scope: scope}) do
    case MachineStore.operation({:closing, r.thread_id, r.generation}, server: scope.store) do
      {:ok, :closing} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Coding session #{r.thread_id}: its close was not recorded (#{inspect(reason)}); what its CLI writes as it ends may read as another app's"
        )
    end
  end

  defp streams(scope), do: Keyword.get(scope.opts, :registry, FermixCore.Coding.Registry)
end
