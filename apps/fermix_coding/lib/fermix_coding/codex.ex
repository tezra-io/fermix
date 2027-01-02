defmodule FermixCoding.Codex do
  @moduledoc "One app-server connection. No user input until the engine commits the returned native thread id."
  @behaviour FermixCoding.Driver
  alias FermixCoding.Codex.Approvals
  alias FermixCoding.Codex.Door
  alias FermixCoding.Codex.Goal
  alias FermixCoding.Codex.Items
  alias FermixCoding.Codex.Plan
  alias FermixCoding.Driver
  alias FermixCoding.Wire

  @access %{"readOnly" => "read-only", "workspaceWrite" => "workspace-write"}
  @steers Driver.steers()
  @status %{"completed" => "completed", "interrupted" => "interrupted", "failed" => "failed"}
  # The speed of a thread's turns, by Codex's ID for it. Left out, the owner's own settings say.
  @tiers %{true => "priority", false => "default", nil => nil}
  @client %{"name" => "fermix", "title" => "Fermix", "version" => "1"}

  @steps %{
    "inProgress" => "running",
    "completed" => "completed",
    "failed" => "failed",
    "declined" => "declined",
    "canceled" => "stopped",
    "interrupted" => "stopped"
  }

  @tools ~w(mcpToolCall dynamicToolCall collabAgentToolCall webSearch imageView imageGeneration)
  @calls ["commandExecution", "fileChange" | @tools]

  @doc "A Codex step's status in Code's words, nil for one Code does not know."
  @spec step_status(term()) :: String.t() | nil
  def step_status(status), do: Map.get(@steps, status)

  @doc """
  How Codex says a command ended. It calls one with no exit code of its own
  failed, with -1: one it ended itself, as a stop makes it, was interrupted,
  and one that never started, which has no process, failed.
  """
  @spec ended(map()) :: term()
  def ended(%{"status" => "failed", "exitCode" => -1, "processId" => process})
      when is_binary(process),
      do: "interrupted"

  def ended(item) when is_map(item), do: item["status"]

  @doc "A helper's item ID: a digest of its thread, so no thread ID reaches an app."
  @spec helper_id(String.t()) :: String.t()
  def helper_id(thread) when is_binary(thread),
    do: Base.url_encode64(binary_part(:crypto.hash(:sha256, thread), 0, 16), padding: false)

  @doc """
  What a helper's activity item says of it, keyed by the helper's thread:
  its start, or its end in Code's words. Nil for any other item, including
  a message the agent sent a helper already running.
  """
  @spec activity(map()) :: {:started | :ended, String.t(), map()} | nil
  def activity(%{"type" => "subAgentActivity", "kind" => kind, "agentThreadId" => thread} = item)
      when kind in ~w(started completed interrupted) and is_binary(thread) and
             byte_size(thread) in 1..128 do
    at = item["startedAtMs"]
    time = if is_integer(at) and at > 0, do: div(at, 1000)

    fields =
      Map.merge(
        %{"item_id" => helper_id(thread), "role" => role(item["agentPath"])},
        moment(kind, time)
      )

    {if(kind == "started", do: :started, else: :ended), thread,
     Map.reject(fields, &is_nil(elem(&1, 1)))}
  end

  def activity(_), do: nil

  defp moment("started", at), do: %{"started_at" => at}
  defp moment("completed", at), do: %{"status" => "completed", "ended_at" => at}
  defp moment("interrupted", at), do: %{"status" => "stopped", "ended_at" => at}

  # The helper's name is the last part of its path, as `/root/count`.
  defp role(path) when is_binary(path) do
    case Path.basename(path) do
      "" -> nil
      name -> String.slice(name, 0, 64)
    end
  end

  defp role(_), do: nil

  @doc """
  What Codex takes as a picture: a still PNG, JPEG, GIF or WebP of any size,
  which the app-server scales down itself. It cannot read an animation.
  """
  @spec image_limits() :: map()
  def image_limits, do: %{animation: false}

  @shells ~w(/bin/zsh /bin/bash /bin/sh /usr/bin/zsh /usr/bin/bash /usr/bin/sh
             /usr/local/bin/zsh /usr/local/bin/bash /opt/homebrew/bin/zsh /opt/homebrew/bin/bash)

  @doc """
  A command as Codex's own interface shows it. Codex runs a script as
  `<shell> -lc '<script>'`; when the script holds no single quote, that
  quoting is exact and the script alone is the command. Any other text is
  returned as it came, never re-parsed.
  """
  @spec shown_command(String.t()) :: String.t()
  def shown_command(command) when is_binary(command) do
    case Regex.run(~r/\A(\S+) -lc '([^']+)'\z/, command, capture: :all_but_first) do
      [shell, script] when shell in @shells -> script
      _ -> command
    end
  end

  @impl true
  def items(item, audience, place \\ %{}), do: Items.items(item, audience, place)

  @impl true
  def step(item, dir), do: Items.step(item, dir)

  # Codex reads a local picture from its path.
  @impl true
  def inline_picture_bytes, do: nil

  @impl true
  def oversized(s), do: {:ok, s, [Driver.gap()]}

  # A turn of Codex's that ended with a plan is complete. Only the question what to do with
  # the plan goes with the program.
  @impl true
  def exited(%{stage: :planned} = s) do
    {next, closed} = Plan.withdrawn(s)
    result = %{"type" => "result", "outcome" => "completed"}
    {:ok, %{next | stage: :done}, closed ++ [{:event, result}]}
  end

  def exited(s), do: {:ok, s, []}

  @impl true
  def new(%{"cwd" => dir} = spec) when is_binary(dir) do
    %{
      cwd: dir,
      home: home(spec),
      # What Codex itself holds a thread to. The mode goes with each turn.
      policy: Map.delete(spec["permissions"] || %{}, "mode"),
      mode: Plan.mode(spec),
      effective: nil,
      own: %{},
      plan: nil,
      goal: Goal.new(),
      carries_out: false,
      reason: nil,
      model: spec["model"],
      ran: nil,
      effort: spec["effort"],
      tier: Map.fetch!(@tiers, spec["fast"]),
      folders: Map.fetch!(spec, "extra_folders"),
      provider: spec["model_provider"],
      requested: nil,
      fork_of: nil,
      back_to: nil,
      reverting: nil,
      name: nil,
      thread: nil,
      turn: nil,
      stage: :cold,
      pending: %{},
      patches: %{},
      helpers: %{},
      commands: %{},
      starting: 3,
      counter: 4,
      compact: nil,
      stopping: false,
      controls: %{},
      steers: [],
      door: nil,
      note: spec["note"]
    }
  end

  # What Fermix tells the agent beside the owner's message. Codex keeps the
  # set it was last given and records a text once, however often it is sent,
  # so each turn sends the whole set, and an empty one clears it.
  defp context(nil), do: %{}
  defp context(note), do: %{"fermix" => %{"kind" => "application", "value" => note}}

  # The folders a thread may write in: its own, which has to be named or is lost, and those its
  # owner added. Named as it opens, they stand in place of the list Codex kept with it, and hold
  # for every turn.
  defp roots(%{folders: paths, cwd: own}) when is_list(paths), do: [own | paths]

  # The owner's home, from the CLI's environment, which a card writes as `~`.
  defp home(%{"env" => %{"HOME" => "/" <> _ = home}}), do: home
  defp home(_spec), do: nil

  # A thread at rest takes a message, and so does one that goes on with its goal before the
  # first is there.
  defguardp takes_message(s)
            when :erlang.map_get(:stage, s) in [:bound, :idle] or
                   (:erlang.map_get(:stage, s) == :running and
                      :erlang.map_get(:ahead, :erlang.map_get(:goal, s)))

  @impl true
  # A fork names the thread it copies and opens no thread of its own. A new
  # thread's name, if the engine gives one, goes with its first turn.
  def control(
        %{stage: :cold} = s,
        %{"type" => "open", "native_id" => nil, "fork_of" => source} = open
      )
      when is_binary(source),
      do: initialize(s, open, source)

  def control(%{stage: :cold} = s, %{"type" => "open", "native_id" => id} = open)
      when (is_nil(id) or is_binary(id)) and
             (not is_map_key(open, "fork_of") or :erlang.map_get("fork_of", open) == nil),
      do: initialize(s, open, nil)

  # A goal is no message to Codex. Its sentence stands alone, and Codex starts the turns.
  def control(s, %{"type" => "send", "text" => text, "goal" => goal} = cmd)
      when takes_message(s) and is_binary(text) do
    alone? = Map.get(cmd, "images", []) == [] and is_nil(cmd["skill"])

    case goal do
      %{"token_limit" => limit}
      when alone? and not is_map_key(cmd, "rewind_to") and
             (is_nil(limit) or (is_integer(limit) and limit > 0)) ->
        aim(s, {:new, text, limit})

      _odd ->
        {:error, :invalid_control}
    end
  end

  def control(s, %{"type" => "resume_goal"} = cmd)
      when takes_message(s) and not is_map_key(cmd, "text"),
      do: aim(s, :resume)

  def control(s, %{"type" => "send", "text" => text} = cmd)
      when takes_message(s) and is_binary(text) do
    with {:ok, images} <- images(Map.get(cmd, "images", [])),
         {:ok, skill} <- skill(cmd["skill"]),
         {:ok, turn} <- back_to(cmd) do
      input = images ++ input(text) ++ skill
      if turn, do: revert(s, turn, input), else: start(%{s | carries_out: false}, input)
    end
  end

  # Codex shortens a thread at a request of its own, which takes no words. It answers
  # at once, and what it then does is a turn like any other, whose ID comes with its
  # start. The turn is `:asked` until it has what it was asked for (`compressed/2`).
  def control(s, %{"type" => "compact"} = cmd)
      when takes_message(s) and not is_map_key(cmd, "text") do
    next = %{next_turn(s) | compact: :asked}
    goal_asked(next, [rpc(next.starting, "thread/compact/start", %{"threadId" => s.thread})])
  end

  # Codex answers a steer at once, so one goes at a time, and the agent reads
  # them in the order they came. Between two turns of a goal's they wait for the next.
  def control(%{stage: stage} = s, %{"type" => "steer", "ref" => ref, "text" => text})
      when stage in [:running, :waiting] and is_binary(ref) and is_binary(text) and
             length(s.steers) < @steers do
    next = %{s | steers: s.steers ++ [{ref, text}]}
    if s.steers == [], do: steered(next), else: {:ok, next, []}
  end

  # The end of its turn already answered a steer that raced it, and a session
  # at rest that says anything is unloaded.
  def control(%{stage: stage} = s, %{"type" => "steer"}) when stage in [:idle, :done],
    do: {:ok, s, []}

  def control(s, %{"type" => "steer", "ref" => ref}) when is_binary(ref),
    do: Driver.rejected(s, "steer", ref)

  # A turn asked to stop reads nothing more: a steer Codex was not asked to
  # take yet is refused.
  def control(%{stage: stage} = s, %{"type" => "interrupt"} = cmd)
      when stage in [:running, :waiting] and map_size(s.controls) < 16 do
    {asked, unasked} = Enum.split(s.steers, if(steering?(s), do: 1, else: 0))
    refused = for {ref, _text} <- unasked, do: {:event, Wire.rejection("steer", ref)}
    {:ok, next, paused} = goal_stopped(%{s | steers: asked, stopping: true}, cmd)
    {:ok, next, stop} = if stage == :running, do: interrupt(next), else: waited(next)
    {:ok, next, paused ++ stop ++ refused}
  end

  # No turn runs yet of a goal that is being set. Until Codex is asked for the goal itself there
  # is nothing to take back. What it was asked for it pauses once it has it (`paused/1`), one
  # that only the clear of another was asked for is not set (`aimed/3`), and the engine's own
  # stop waits for nothing.
  def control(%{stage: :sent, goal: %{asks: asked}} = s, %{"type" => "interrupt"} = cmd)
      when not is_nil(asked) do
    if Goal.changing?(s) and cmd["goal"] != "kept",
      do: {:ok, %{s | stopping: true, goal: %{s.goal | due: true}}, []},
      else: over(s, "interrupted")
  end

  # The owner's answer to the plan that a turn of Codex's ended with. A yes starts the next
  # one, in the same turn of Fermix's.
  def control(%{stage: :planned} = s, %{"type" => "answer"} = cmd) do
    case Plan.answer(s, cmd) do
      {:go_on, next, text, said} ->
        {:ok, sent, writes} = start(next, input(text))
        {:ok, sent, said ++ writes}

      {:over, next, said} ->
        {:ok, ended, result} = over(next, "completed")
        {:ok, ended, said ++ result}

      :other ->
        Approvals.answer(s, cmd)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # What a helper asked can still wait as the turn that carries a plan out is sent, and between
  # two turns of a goal's.
  def control(%{stage: stage} = s, %{"type" => "answer"} = cmd)
      when stage in [:sent, :running, :waiting],
      do: Approvals.answer(s, cmd)

  # Codex has ended its own turn by then, so there is nothing of it to stop.
  def control(%{stage: :planned} = s, %{"type" => "interrupt"}), do: over(s, "interrupted")

  # An interrupt takes only a running native turn, as a steer does: one not
  # yet started, already ended, or with too many unanswered controls refuses it.
  def control(s, %{"type" => "interrupt"}), do: Driver.rejected(s, "interrupt")

  # The owner pauses the goal or clears it, and the turn of Codex's that runs goes on to its
  # end. Once the turn is over the engine asks Codex another way.
  def control(%{stage: stage} = s, %{"type" => "goal", "ref" => ref, "action" => action})
      when is_binary(ref) and action in ["pause", "clear"] do
    cond do
      stage in [:idle, :done] ->
        {:ok, s, []}

      stage in [:sent, :running, :waiting, :planned] ->
        {method, params} = Goal.rest(s.thread, action)
        sent(s, {"goal", ref}, method, params)

      true ->
        Driver.rejected(s, "goal", ref)
    end
  end

  # The time the goal's next turn had to begin is over, and none did. One that began
  # meanwhile made this the end of an earlier wait.
  def control(%{stage: :waiting, goal: %{waits: n}} = s, %{"type" => "goal_turn", "wait" => n}),
    do: unfollowed(s)

  def control(s, %{"type" => "goal_turn"}), do: {:ok, s, []}

  # Once the turn ends no request waits on an answer.
  def control(%{stage: :done} = s, %{"type" => "answer"}), do: Driver.rejected(s, "answer")
  def control(_, _), do: {:error, :invalid_control}

  # The turn that the message stands in the place of, which Codex takes back with all that
  # came after it. The message goes in once Codex has (`native/2`).
  defp back_to(%{"rewind_to" => turn}) when is_binary(turn) and turn != "", do: {:ok, turn}
  defp back_to(cmd) when is_map_key(cmd, "rewind_to"), do: {:error, :invalid_control}
  defp back_to(_cmd), do: {:ok, nil}

  defp revert(s, turn, input) do
    asked = %{id: s.counter, input: input, stage: s.stage}
    next = %{s | stage: :reverting, reverting: asked, counter: s.counter + 1}
    params = %{"threadId" => s.thread, "beforeTurnId" => turn}
    {:ok, next, [rpc(asked.id, "thread/revert", params)]}
  end

  defp start(s, input) do
    args = %{
      "threadId" => s.thread,
      "input" => input,
      "model" => s.model,
      "effort" => s.effort,
      "serviceTier" => s.tier,
      "additionalContext" => context(s.note),
      "collaborationMode" => Plan.named(s)
    }

    next = next_turn(s)
    next = if s.goal.ahead, do: put_in(next.goal.unread, :asked), else: next
    {:ok, next, writes} = named(next, [rpc(next.starting, "turn/start", args)])
    goal_asked(next, writes)
  end

  # A goal is asked for in steps. What its turns run with is named first, since a goal takes
  # none of it and no message names it for them. What the thread opened with holds too. Then
  # the goal of before is cleared: Codex changes one that is there, a done one too, and goes on
  # with its numbers, so that a new one's limit would be used up in part before it began.
  defp aim(s, goal) do
    settings = %{
      "threadId" => s.thread,
      "model" => s.model,
      "effort" => s.effort,
      "serviceTier" => s.tier,
      "collaborationMode" => Plan.named(s)
    }

    next = put_in(next_turn(s).goal.asks, goal)
    {:ok, next, [rpc(next.starting, "thread/settings/update", settings)]}
  end

  defp aimed(s, :set, %{"goal" => goal}) when is_map(goal) do
    {next, told} = Goal.heard(put_in(s.goal.asks, nil), %{"goal" => goal})
    {:ok, next, pause} = paused(next)
    {:ok, next, after_it} = if next.stage == :sent, do: first_awaited(next), else: waited(next)
    {:ok, next, told ++ pause ++ after_it}
  end

  defp aimed(_s, :set, _nameless), do: {:error, :invalid_native_frame}

  # The one of before is gone, so nothing of it is left to pause either.
  defp aimed(s, {:clear, goal}, _cleared) do
    {next, told} = Goal.heard(%{s | goal: %{s.goal | asks: nil, due: false}}, %{})
    {:ok, next, more} = if s.stopping, do: unset(next), else: set(next, goal)
    {:ok, next, told ++ more}
  end

  defp aimed(%{stopping: true} = s, _goal, _settled), do: unset(s)
  defp aimed(s, :resume, _settled), do: set(s, :resume)

  defp aimed(s, goal, _settled) do
    {next, clear} = asked_for(s, {:clear, goal}, Goal.rest(s.thread, "clear"))
    {:ok, next, [clear]}
  end

  defp set(s, goal) do
    {next, set} = asked_for(s, :set, Goal.set(s.thread, goal))
    named(next, [set])
  end

  # The owner stopped it before Codex was asked for the goal. A turn that runs ends by its own
  # interrupt.
  defp unset(s) do
    next = put_in(s.goal.asks, nil)
    if s.stage == :sent, do: over(next, "interrupted"), else: waited(next)
  end

  defp asked_for(s, asks, {method, params}) do
    next = %{s | starting: s.counter, counter: s.counter + 1}
    {put_in(next.goal.asks, asks), request(next.starting, method, params)}
  end

  defp first_awaited(s), do: if(Goal.active?(s), do: Goal.wait(s), else: unfollowed(s))

  # A turn of Codex's ended by itself or was ended, and that of Fermix's with it where nothing of
  # Codex's follows.
  defp ended(%{stopping: true} = s, outcome),
    do: if(Goal.follows?(s), do: Goal.wait(s), else: over(s, @status[outcome]))

  defp ended(s, "completed") do
    cond do
      Plan.asks?(s) -> Plan.ask(s)
      Goal.follows?(s) -> Goal.wait(s)
      true -> over(s, "completed")
    end
  end

  defp ended(s, outcome),
    do: if(gives_way?(s), do: Goal.wait(s), else: over(s, @status[outcome]))

  # Codex ends a turn of the goal's to shorten the thread, which is a turn of its own.
  defp gives_way?(%{compact: asked} = s), do: asked == :asked and Goal.starts?(s)

  # The first turn starts with the request ID the opening leaves free; any
  # other of the thread's takes the next free ID. Where a turn of the goal's
  # runs already, what is asked goes into that.
  defp next_turn(%{stage: stage, goal: %{ahead: ahead} = goal} = s) do
    first? = stage == :bound or ahead
    {id, counter} = if first?, do: {3, s.counter}, else: {s.counter, s.counter + 1}
    next = %{s | stage: if(ahead, do: :running, else: :sent), starting: id, counter: counter}
    %{next | compact: nil, plan: nil, stopping: false, goal: Goal.next(goal)}
  end

  # A thread that had turns before may have a goal, which its owner may have set elsewhere.
  # Codex is asked beside the first turn, which does not wait for the answer.
  defp goal_asked(%{goal: %{said: :unknown}} = s, writes) do
    if "goal_read" in Map.values(s.controls) do
      {:ok, s, writes}
    else
      {method, params} = Goal.read_call(s.thread)
      {:ok, next, asked} = sent(s, "goal_read", method, params)
      {:ok, next, writes ++ asked}
    end
  end

  defp goal_asked(s, writes), do: {:ok, s, writes}

  # Codex answers each control by its ID; an error answers only that control.
  defp sent(s, control, method, params) do
    next = %{s | counter: s.counter + 1, controls: Map.put(s.controls, s.counter, control)}
    {:ok, next, [rpc(s.counter, method, params)]}
  end

  # The oldest steer Codex has yet to be asked to take, if any.
  defp steered(%{steers: []} = s), do: {:ok, s, []}
  defp steered(%{stage: :waiting} = s), do: {:ok, s, []}

  defp steered(%{steers: [{_ref, text} | _]} = s) do
    params = %{"threadId" => s.thread, "expectedTurnId" => s.turn, "input" => input(text)}
    sent(s, {"steer", s.turn}, "turn/steer", params)
  end

  # Whether Codex was asked to take one and has yet to answer.
  defp steering?(s), do: Enum.any?(s.controls, &match?({_id, {"steer", _turn}}, &1))

  # Codex answered the steer it was asked to take, so the next one goes.
  defp steer_answered(%{steers: [{ref, _text} | left]} = s, said) do
    {:ok, next, asked} = steered(%{s | steers: left})
    {:ok, next, [{:event, said.("steer", ref)} | asked]}
  end

  # The turn a steer was for had ended, and the goal goes on: it is the next one's.
  defp steer_refused(s, turn) do
    if turn != s.turn or s.stage == :waiting,
      do: steered(s),
      else: steer_answered(s, &Wire.rejection/2)
  end

  defp interrupt(s) do
    params = %{"threadId" => s.thread, "turnId" => s.turn}
    sent(s, "interrupt", "turn/interrupt", params)
  end

  # An interrupt alone leaves a goal active, and Codex goes on with it behind the owner's
  # back, so it is paused before that. It is kept as it is where the process ends with its
  # engine: nobody gave it up, and nothing goes on with it there. So is one that is held.
  defp goal_stopped(%{goal: %{held: true}} = s, _cmd), do: {:ok, s, []}

  defp goal_stopped(%{goal: goal} = s, %{"goal" => "kept"}),
    do: {:ok, %{s | goal: %{goal | stop: goal.stop or Goal.active?(s)}}, []}

  defp goal_stopped(%{goal: goal} = s, _cmd) do
    stopped = %{s | goal: %{goal | due: true}}

    cond do
      match?({:clear, _goal}, goal.asks) -> {:ok, stopped, []}
      Goal.active?(s) -> paused(stopped)
      goal.asks == :set or goal.said == :unknown -> goal_asked(stopped, [])
      true -> {:ok, s, []}
    end
  end

  # The owner stopped the turn: its goal is paused as soon as it is known to go on. One that is
  # being cleared is not there to pause.
  defp paused(%{goal: %{asks: {:clear, _goal}}} = s), do: {:ok, s, []}

  defp paused(%{goal: %{due: true} = goal} = s) do
    if Goal.active?(s) do
      {method, params} = Goal.rest(s.thread, "pause")
      sent(%{s | goal: %{goal | due: false, stop: true}}, "goal_stop", method, params)
    else
      {:ok, s, []}
    end
  end

  defp paused(s), do: {:ok, s, []}

  # A new thread's name follows its first turn's start, as Codex keeps a new
  # thread only from its first message on. It is a control of its own: the
  # turn never waits for its answer.
  defp named(%{name: nil} = s, writes), do: {:ok, s, writes}

  defp named(s, writes) do
    params = %{"threadId" => s.thread, "name" => s.name}
    {:ok, next, rename} = sent(%{s | name: nil}, "rename", "thread/name/set", params)
    {:ok, next, writes ++ rename}
  end

  defp initialize(s, open, source) do
    with {:ok, door} <- Door.offer(open), {:ok, turn} <- back_to(open) do
      call =
        rpc(1, "initialize", %{
          "clientInfo" => @client,
          "capabilities" => %{"experimentalApi" => true}
        })

      asked = %{requested: open["native_id"], fork_of: source, back_to: turn}
      asked = Map.merge(asked, %{name: open["title"], door: door})
      asked = if open["goal"] == "held", do: Map.put(asked, :goal, Goal.held(s.goal)), else: asked
      {:ok, Map.merge(%{s | stage: :init}, asked), [call]}
    end
  end

  defp input(text), do: [%{"type" => "text", "text" => text, "text_elements" => []}]

  # A picture is the absolute path of its stored copy; the app-server reads
  # and resizes it itself.
  defp images(entries) when is_list(entries) and length(entries) <= 8 do
    if Enum.all?(entries, &image?/1),
      do: {:ok, Enum.map(entries, &%{"type" => "localImage", "path" => &1["path"]})},
      else: {:error, :invalid_control}
  end

  defp images(_), do: {:error, :invalid_control}

  defp image?(%{"path" => path}) when is_binary(path), do: Path.type(path) == :absolute
  defp image?(_), do: false

  # A skill the owner chose goes beside the text by the name and file Codex listed it with,
  # which is how Codex reads what it says.
  defp skill(nil), do: {:ok, []}

  defp skill(%{"name" => name, "path" => path})
       when is_binary(name) and name != "" and is_binary(path) and path != "",
       do: {:ok, [%{"type" => "skill", "name" => name, "path" => path}]}

  defp skill(_), do: {:error, :invalid_control}

  # What has no value is left out, as Codex then keeps its own.
  defp rpc(id, method, params),
    do: request(id, method, Map.reject(params, fn {_, v} -> is_nil(v) end))

  defp request(id, method, params),
    do: {:write, %{"id" => id, "method" => method, "params" => params}}

  @impl true
  def native(%{stage: :done} = s, _frame), do: {:ok, s, []}

  # A retained thread waits for its next send. A request or a turn it
  # starts on its own is not Fermix's, and the engine unloads it.
  def native(%{stage: :idle}, %{"id" => _, "method" => _}), do: {:error, :unsupported_decision}

  def native(%{stage: :idle, thread: thread} = s, %{
        "method" => "thread/goal/" <> _,
        "params" => %{"threadId" => thread} = note
      }),
      do: {:ok, Goal.noted(s, note), []}

  def native(%{stage: :idle}, %{"method" => "turn/started"}),
    do: Driver.refused(:unexpected_turn, "turn started in stage idle")

  # What is left of the owner's plan, which Codex says as its numbers change. It is of no
  # thread, and comes at rest too.
  def native(s, %{"method" => "account/rateLimits/updated", "params" => note})
      when is_map(note),
      do: {:ok, s, Driver.usage_note(note)}

  # It names none of them, and is of no thread too.
  def native(s, %{"method" => "skills/changed"}),
    do: {:ok, s, [Driver.commands_changed()]}

  def native(%{stage: :idle} = s, %{"method" => _}), do: {:ok, s, []}

  def native(s, %{"id" => _, "method" => _} = req), do: Approvals.receive_request(s, req)

  def native(%{stage: :init} = s, %{"id" => 1, "result" => %{"userAgent" => agent}})
      when is_binary(agent) do
    # Any release is taken: the CLI is the user's own install, updated on its
    # own. A frame this driver cannot take ends the turn on the word for the
    # check it failed (`Driver.refused/2`).
    if String.starts_with?(agent, "fermix/"),
      do: greeted(%{s | stage: :opening}, {:write, %{"method" => "initialized"}}),
      else: Driver.refused(:unexpected_turn, "user agent names another client")
  end

  def native(%{stage: :opening} = s, %{
        "id" => 2,
        "result" => %{"thread" => %{"id" => id} = thread} = result
      })
      when is_binary(id) and byte_size(id) > 0 do
    with :ok <- opened(s, id, thread, result),
         {:ok, policy} <- verify(s, result) do
      policy = if s.mode, do: Map.put(policy, "mode", s.mode), else: policy

      bound = %{
        "type" => "bound",
        "native_id" => id,
        "model" => result["model"],
        "model_provider" => result["modelProvider"],
        "effective" => policy
      }

      own = Map.take(result, ~w(model reasoningEffort))
      open = %{s | stage: :bound, thread: id, ran: result["model"], door: Door.opened(s.door)}
      open = if s.requested || s.fork_of, do: %{open | goal: Goal.unknown(s.goal)}, else: open
      {:ok, %{open | own: own, effective: policy}, [{:event, bound}]}
    else
      {:error, :permission_mismatch} -> Driver.refused(:incompatible, "permissions differ")
      {:error, _word_of_its_own} = refused -> refused
    end
  end

  # The thread is as it was before that turn, so the message goes in. Where Codex takes
  # nothing back, it is not sent.
  def native(%{reverting: %{id: id} = asked} = s, %{"id" => id, "result" => _}),
    do: start(%{s | reverting: nil, stage: asked.stage, carries_out: false}, asked.input)

  def native(%{reverting: %{id: id}} = s, %{"id" => id, "error" => error}) do
    words = if is_map(error), do: error["message"]
    Driver.failed(%{s | reverting: nil}, :not_rewound, Door.words(s.door, words))
  end

  def native(%{starting: id, goal: %{asks: asked}} = s, %{"id" => id, "result" => result})
      when not is_nil(asked),
      do: aimed(s, asked, result)

  def native(%{starting: start} = s, %{"id" => start, "result" => %{"turn" => %{"id" => id}}})
      when is_binary(id),
      do: turn_named(s, id)

  def native(%{starting: start, compact: asked} = s, %{"id" => start, "result" => _})
      when not is_nil(asked),
      do: {:ok, s, []}

  def native(s, %{"id" => id, "result" => result}) when is_map_key(s.controls, id) do
    {control, controls} = Map.pop(s.controls, id)
    taken(%{s | controls: controls}, control, result)
  end

  # A steer or an interrupt the native turn refused, for one that has just
  # ended for instance. Errors answering the opening requests end the turn.
  def native(s, %{"id" => id, "error" => error}) when is_map_key(s.controls, id) do
    {control, controls} = Map.pop(s.controls, id)
    refused(%{s | controls: controls}, control, error)
  end

  # A different app-server reports notLoaded even when an external
  # terminal owns the thread. Only the native resume claim arbitrates it.
  def native(%{stage: :opening, requested: id} = s, %{
        "id" => 2,
        "error" => %{"code" => -32_600, "message" => text}
      })
      when is_binary(id) do
    if text == "thread #{id} already has an active writer",
      do: Driver.failed(s, :held_elsewhere),
      else: Driver.failed(s, :resume_unconfirmed)
  end

  def native(s, %{"id" => _, "error" => %{"data" => data}}), do: failure(s, data)
  def native(s, %{"id" => _, "error" => _}), do: Driver.failed(s, :native_error)

  # A request ID is this connection's, whichever thread asked: this turn's
  # or a helper's, which may have ended by the time its request resolves.
  def native(s, %{"method" => "serverRequest/resolved", "params" => %{"requestId" => id}}),
    do: Approvals.resolve(s, id)

  # The goal is the thread's, and the word on it can name no turn, or one that is over.
  def native(%{thread: thread} = s, %{
        "method" => "thread/goal/" <> _,
        "params" => %{"threadId" => thread} = note
      }),
      do: goal_heard(s, note)

  # The servers of a thread start as it opens, before its ID is known.
  def native(s, %{"method" => "mcpServer/startupStatus/updated", "params" => params})
      when is_map(params),
      do: Door.heard(s, params)

  def native(s, %{"method" => method, "params" => %{"threadId" => thread} = params})
      when thread == s.thread,
      do: notification(s, method, params)

  # A helper's own steps arrive on its own thread: each one it finishes
  # counts, and a file change it starts is kept for its approval card.
  def native(s, %{"method" => "item/started", "params" => %{"threadId" => thread, "item" => item}})
      when is_map_key(s.helpers, thread) and is_map(item),
      do: {:ok, patches(s, item, "item/started"), []}

  def native(s, %{
        "method" => "item/fileChange/patchUpdated",
        "params" => %{"threadId" => thread, "itemId" => id, "changes" => changes}
      })
      when is_map_key(s.helpers, thread),
      do: {:ok, patched(s, id, changes), []}

  def native(s, %{
        "method" => "item/completed",
        "params" => %{"threadId" => thread, "item" => %{"type" => type} = item}
      })
      when is_map_key(s.helpers, thread) and type in @calls do
    facts = Map.update!(s.helpers[thread], :calls, &(&1 + 1))
    {:ok, put_in(patches(s, item, "item/completed").helpers[thread], facts), [running(facts)]}
  end

  def native(s, %{"method" => _}), do: {:ok, s, []}
  def native(_, _), do: {:error, :invalid_native_frame}

  # The controls the engine waits on: a steer, and a change of the goal.
  defp taken(s, {"steer", _turn}, _result), do: steer_answered(s, &Wire.acceptance/2)

  # The engine has what the goal is now as it answers its caller.
  defp taken(s, {"goal", ref}, result) when is_map(result) do
    {next, told} = Goal.heard(s, result)
    {:ok, next, over} = waited(next)
    {:ok, next, told ++ [{:event, Wire.acceptance("goal", ref)} | over]}
  end

  defp taken(s, "goal_first", result) when is_map(result) do
    next = Goal.hold(s, result)
    {:ok, next, [open(next)]}
  end

  defp taken(s, "goal_" <> _, result) when is_map(result), do: goal_heard(s, result)
  defp taken(s, _control, _result), do: {:ok, s, []}

  defp refused(s, {"steer", turn}, _error), do: steer_refused(s, turn)

  defp refused(s, {"goal", ref}, error) do
    words = if is_map(error), do: error["message"]
    Driver.rejected(s, "goal", ref, Door.words(s.door, words))
  end

  # A Codex that has no goals says so of one it is asked for.
  defp refused(s, "goal_first", _error), do: {:ok, s, [open(s)]}
  defp refused(s, "goal_read", _error), do: goal_heard(s, %{})

  defp refused(s, "goal_stop", _error) do
    {:ok, next, said} = Driver.rejected(s, "goal_stop")
    {:ok, next, over} = waited(next)
    {:ok, next, said ++ over}
  end

  defp refused(s, control, _error), do: Driver.rejected(s, control)

  defp goal_heard(s, answer) do
    {next, told} = Goal.heard(s, answer)
    {:ok, next, pause} = paused(next)
    {:ok, next, over} = waited(next)
    {:ok, next, told ++ pause ++ over}
  end

  # Between two turns of a goal's, what was heard can say that none follows.
  defp waited(%{stage: :waiting} = s),
    do: if(Goal.follows?(s), do: {:ok, s, []}, else: unfollowed(s))

  defp waited(s), do: {:ok, s, []}

  # A turn of Fermix's that no turn of Codex's began in did nothing, and nobody stopped it.
  defp unfollowed(%{stopping: true} = s), do: over(s, "interrupted")
  defp unfollowed(%{goal: %{began: false, stop: false}} = s), do: Driver.failed(s, :timeout)
  defp unfollowed(s), do: over(s, "completed")

  # Codex goes on with a goal as it opens the thread, in the mode that carries out work, and a
  # message sent then goes into that turn. So one in Plan mode asks for the goal first.
  defp greeted(%{mode: "plan", requested: id, goal: %{held: false}} = s, hello)
       when is_binary(id) do
    {method, params} = Goal.read_call(id)
    {:ok, next, asked} = sent(s, "goal_first", method, params)
    {:ok, next, [hello | asked]}
  end

  defp greeted(s, hello), do: {:ok, s, [hello, open(s)]}

  defp open(s) do
    params =
      Map.merge(Door.opening(s.door), %{
        "cwd" => s.cwd,
        "runtimeWorkspaceRoots" => roots(s),
        "model" => s.model,
        "serviceTier" => s.tier,
        "approvalPolicy" => s.policy["approval"],
        "approvalsReviewer" => s.policy["reviewer"],
        "sandbox" => s.policy["sandbox"]
      })

    params = if s.goal.held, do: configured(params, %{"features.goals" => false}), else: params

    cond do
      s.requested ->
        rpc(
          2,
          "thread/resume",
          Map.merge(params, %{
            "threadId" => s.requested,
            "excludeTurns" => true
          })
          |> configured(before_it(s))
        )

      s.fork_of ->
        rpc(
          2,
          "thread/fork",
          Map.merge(params, %{
            "threadId" => s.fork_of,
            "beforeTurnId" => s.back_to,
            "excludeTurns" => true
          })
        )

      true ->
        rpc(2, "thread/start", params)
    end
  end

  # What a message says for its own turn and those after it holds from the opening of the thread
  # on: Codex goes on with a goal there before any message is in.
  defp before_it(%{effort: nil}), do: %{}
  defp before_it(%{effort: effort}), do: %{"model_reasoning_effort" => effort}

  defp configured(params, said) when said == %{}, do: params

  defp configured(params, said),
    do: Map.update(params, "config", said, &Map.merge(&1, said))

  # The thread Codex opened is the one asked for, or which part is not.
  defp opened(s, id, thread, result) do
    with :ok <- same_thread(s, id, thread),
         :ok <- same_place(s, thread, result),
         :ok <- same_folders(s, result),
         do: same_model(s, result)
  end

  defp same_thread(s, id, thread) do
    cond do
      not (is_nil(s.requested) or id == s.requested) ->
        Driver.refused(:binding_mismatch, "thread id differs")

      not (is_nil(s.fork_of) or thread["forkedFromId"] == s.fork_of) ->
        Driver.refused(:binding_mismatch, "fork source differs")

      true ->
        :ok
    end
  end

  # Every thread opens in the folder asked for, neither running nor broken.
  defp same_place(s, thread, result) do
    status = get_in(thread, ["status", "type"])

    cond do
      result["cwd"] != s.cwd ->
        Driver.refused(:binding_mismatch, "folder differs")

      status in ["active", "systemError"] ->
        Driver.refused(:unexpected_turn, "thread status #{status}")

      true ->
        :ok
    end
  end

  # Codex answers the list the thread has from then on. One that answers none knows of no
  # folder but the thread's own, so it works in fewer than its session has.
  defp same_folders(s, result) do
    if Enum.sort(result["runtimeWorkspaceRoots"] || [s.cwd]) == Enum.sort(roots(s)),
      do: :ok,
      else: {:error, :folders_unconfirmed}
  end

  defp same_model(s, result) do
    cond do
      not compatible?(s.model, result["model"]) ->
        Driver.refused(
          :incompatible,
          "model #{s.model} asked, #{Driver.named(result["model"])} reported"
        )

      not compatible?(s.provider, result["modelProvider"]) ->
        Driver.refused(
          :incompatible,
          "model provider #{s.provider} asked, #{Driver.named(result["modelProvider"])} reported"
        )

      true ->
        :ok
    end
  end

  defp compatible?(nil, _observed), do: true
  defp compatible?(value, value), do: true
  defp compatible?(_, _), do: false

  # Which folders it writes in (`writableRoots`) is no part of this. Those Code named are
  # `same_folders/2`'s to look at. Any other is one that Codex's settings open to every thread
  # there: the owner's own, or those of a project they trust in Codex. They are in effect here
  # as in a terminal, as the network is.
  defp verify(s, %{
         "sandbox" => %{"type" => kind} = sandbox,
         "approvalPolicy" => approval,
         "approvalsReviewer" => who
       })
       when is_map_key(@access, kind) and approval in ["on-request", "untrusted"] and
              who in ["user", "auto_review"] do
    actual = %{
      "sandbox" => @access[kind],
      "approval" => approval,
      "reviewer" => who,
      "network" => sandbox["networkAccess"]
    }

    if Enum.all?(s.policy, fn {k, v} -> actual[k] == v end),
      do: {:ok, actual},
      else: {:error, :permission_mismatch}
  end

  defp verify(_, _), do: {:error, :permission_mismatch}

  defp started(%{stage: :sent} = s, id), do: begins(s, id)
  defp started(%{turn: id} = s, id), do: {:ok, s, []}

  # Codex starts the turns of a goal by itself: the next one as one ended, and the first as it
  # opens the thread, which can be before the message is there, or as that is on its way.
  defp started(%{stage: stage} = s, id) do
    cond do
      not Goal.starts?(s) or stage == :planned ->
        Driver.refused(:unexpected_turn, "turn started in stage #{stage}")

      stage in [:bound, :reverting] ->
        ahead(s, id)

      true ->
        begins(s, id)
    end
  end

  defp begins(s, id) do
    {s, heard} = s |> Goal.began(id) |> Goal.news()
    {next, told} = Plan.told(%{s | stage: :running, turn: id})
    {:ok, next, asked} = caught_up(next)
    start = {:event, %{"type" => "started", "native_turn" => id, "model" => s.ran}}
    {:ok, next, [start | told ++ heard ++ asked]}
  end

  # What came between two turns of Codex's is for the one that begins.
  defp caught_up(%{stopping: true} = s), do: interrupt(s)
  defp caught_up(s), do: if(steering?(s), do: {:ok, s, []}, else: steered(s))

  # It runs while the thread waits for the message, or for Codex to go back to before one.
  defp ahead(s, id) do
    {:ok, next, said} = begins(%{s | turn: nil}, id)
    {:ok, at(put_in(next.goal.ahead, true), s, :running), said}
  end

  defp at(next, %{reverting: nil}, stage), do: %{next | stage: stage}

  defp at(next, %{reverting: asked}, stage),
    do: %{next | stage: :reverting, reverting: %{asked | stage: stage}}

  # Codex's answer to a message names the turn it makes of it. Where one of the goal's runs,
  # the message went into that.
  defp turn_named(%{stage: stage, turn: turn} = s, id)
       when stage in [:running, :waiting] and turn != id do
    if Goal.starts?(s),
      do: {:ok, Goal.named(s, id), []},
      else: Driver.refused(:unexpected_turn, "turn started in stage #{stage}")
  end

  defp turn_named(s, id) do
    with {:ok, next, said} <- started(s, id), do: {:ok, Goal.named(next, id), said}
  end

  defp notification(s, "turn/started", %{"turn" => %{"id" => id}}) when is_binary(id),
    do: started(s, id)

  defp notification(s, _, %{"turnId" => other}) when other != s.turn, do: {:ok, s, []}

  # The turn runs on another model than the thread opened with: the turn
  # is started again under the model that runs it.
  defp notification(%{stage: :running} = s, "model/rerouted", %{"toModel" => model})
       when is_binary(model) do
    event = %{"type" => "started", "native_turn" => s.turn, "model" => model}
    {:ok, %{s | ran: model}, [{:event, event}]}
  end

  # One of the goal's that ended before the message was there is no part of its turn.
  defp notification(%{turn: id, goal: %{ahead: true}} = s, "turn/completed", %{
         "turn" => %{"id" => id}
       })
       when is_binary(id),
       do: {:ok, at(put_in(s.goal.ahead, false), s, :bound), []}

  defp notification(%{turn: id} = s, "turn/completed", %{
         "turn" => %{"id" => id, "status" => outcome} = turn
       })
       when is_map_key(@status, outcome) and is_binary(id),
       do: if(outcome == "failed", do: failure(s, turn["error"]), else: ended(s, outcome))

  defp notification(s, "thread/tokenUsage/updated", %{"tokenUsage" => %{"total" => totals}})
       when is_map(totals) do
    counts = %{
      "scope" => "thread",
      "input" => totals["inputTokens"],
      "cached" => totals["cachedInputTokens"],
      "output" => totals["outputTokens"],
      "reasoning" => totals["reasoningOutputTokens"],
      "total" => totals["totalTokens"]
    }

    {:ok, s, [Driver.item("usage", counts)]}
  end

  defp notification(s, "turn/plan/updated", %{"plan" => plan}) do
    case Items.checklist(plan) do
      {:ok, fields} -> {:ok, s, [Driver.item("checklist", Map.put(fields, "phase", "final"))]}
      :none -> {:ok, s, []}
    end
  end

  defp notification(s, "item/agentMessage/delta", p), do: delta(s, "reply", p)
  defp notification(s, "item/reasoning/summaryTextDelta", p), do: delta(s, "summary", p)
  defp notification(s, "item/plan/delta", p), do: delta(s, "plan", p)

  defp notification(s, method, %{"item" => %{"type" => "subAgentActivity"} = item})
       when method in ["item/started", "item/completed"],
       do: helper(s, activity(item), item)

  defp notification(s, method, %{"item" => item})
       when method in ["item/started", "item/completed"] and is_map(item) do
    state = s |> patches(item, method) |> commands(item, method) |> Plan.written(item, method)
    state = Goal.read(state, item)
    shown = if Plan.typed?(s, item), do: [], else: project(item, method, s.cwd)
    {:ok, compressed(state, shown), shown}
  end

  defp notification(s, "error", %{"willRetry" => true}),
    do: {:ok, s, [Driver.item("progress", %{"phase" => "retry"})]}

  defp notification(s, "error", p), do: failure(s, p["error"])

  defp notification(s, "modelProvider/authRecoveryStarted", _),
    do: {:ok, s, [Driver.item("progress", %{"phase" => "auth_recovery_started"})]}

  defp notification(s, "modelProvider/authRecoveryCompleted", _),
    do: {:ok, s, [Driver.item("progress", %{"phase" => "auth_recovery_completed"})]}

  defp notification(s, "item/fileChange/patchUpdated", %{"itemId" => id, "changes" => changes}),
    do: {:ok, patched(s, id, changes), []}

  defp notification(s, _, _), do: {:ok, s, []}

  # The type is Fermix's, from Codex's structured `codexErrorInfo` only; the
  # words are Codex's own, its error's `message`.
  defp failure(s, %{"codexErrorInfo" => info} = error),
    do: Driver.failed(s, reason(info), Door.words(s.door, error["message"]))

  defp failure(s, %{} = error),
    do: Driver.failed(s, :native_error, Door.words(s.door, error["message"]))

  defp failure(s, _), do: Driver.failed(s, :native_error)

  defp reason("unauthorized"), do: :signed_out
  defp reason("rateLimitExceeded"), do: :rate_limited
  defp reason("contextWindowExceeded"), do: :context_full
  defp reason("sandboxError"), do: :sandbox_unavailable
  defp reason("modelNotFound"), do: :model_unavailable
  defp reason("serverOverloaded"), do: :provider_busy

  defp reason(value)
       when value in ~w(sessionBudgetExceeded usageLimitExceeded apiKeySpendLimitExceeded projectSpendLimitExceeded organizationSpendLimitExceeded gatewaySpendLimitExceeded),
       do: :quota

  defp reason(info) when is_map(info) and map_size(info) == 1 do
    case Map.to_list(info) do
      [{kind, %{"httpStatusCode" => status}}]
      when kind in ~w(httpConnectionFailed responseStreamConnectionFailed responseStreamDisconnected responseTooManyFailedAttempts) ->
        Driver.http_error(status)

      _ ->
        :native_error
    end
  end

  defp reason(_), do: :native_error

  # A helper is one item from its start to its end, as history gives its
  # start and its end under one ID. Codex sends each activity as started and
  # again as completed; the first one says it. The live view also counts
  # the calls the helper makes, which history does not keep.
  defp helper(s, {:started, thread, _}, item)
       when not is_map_key(s.helpers, thread) and map_size(s.helpers) < 64 do
    [start] = items(item, :desktop, %{dir: s.cwd})
    facts = %{item_id: start.item_id, calls: 0}
    {:ok, put_in(s.helpers[thread], facts), [running(Map.merge(start, facts))]}
  end

  defp helper(s, {:ended, thread, _}, item) when is_map_key(s.helpers, thread) do
    {facts, helpers} = Map.pop(s.helpers, thread)
    ended = for shown <- items(item, :desktop, %{dir: s.cwd}), do: Map.merge(shown, facts)

    {:ok, %{s | helpers: helpers},
     Enum.map(ended, &Driver.projected(Map.put(&1, :phase, "final")))}
  end

  defp helper(s, _, _), do: {:ok, s, []}

  defp running(facts),
    do:
      Driver.projected(Map.merge(facts, %{kind: "subagent", phase: "started", status: "running"}))

  # A summary's parts are items of their own, numbered as history numbers
  # them after the first.
  defp delta(s, kind, %{"delta" => text} = p) when is_binary(text) do
    id =
      case {p["itemId"], p["summaryIndex"]} do
        {item, n} when is_binary(item) and is_integer(n) and n > 0 -> "#{item}:#{n}"
        {item, _} -> item
      end

    {shown, _cut} = FermixCoding.Items.whole(text)
    {:ok, s, [Driver.item(kind, %{"item_id" => id, "text" => shown, "phase" => "delta"})]}
  end

  defp delta(s, _, _), do: {:ok, s, []}

  defp patches(s, %{"id" => id, "type" => "fileChange", "changes" => changes}, "item/started"),
    do: patched(s, id, changes)

  defp patches(s, %{"id" => id}, "item/completed"), do: %{s | patches: Map.delete(s.patches, id)}
  defp patches(s, _, _), do: s

  # A file change's patch, kept for its approval card: as the item starts,
  # and whole again each time Codex updates it. One past the card's bound
  # is dropped, never kept stale.
  defp patched(s, id, changes) when is_binary(id) and is_list(changes) do
    cond do
      byte_size(Jason.encode!(changes)) > 32_000 -> %{s | patches: Map.delete(s.patches, id)}
      is_map_key(s.patches, id) or map_size(s.patches) < 12 -> put_in(s.patches[id], changes)
      true -> s
    end
  end

  defp patched(s, _id, _changes), do: s

  # A command runs until its item ends with an exit code. One that ends
  # with a terminal process and no exit code may still run in the
  # background; one past the bound is never seen to end.
  defp commands(s, %{"type" => "commandExecution", "id" => id}, "item/started")
       when is_binary(id) do
    if map_size(s.commands) < 64,
      do: put_in(s.commands[id], true),
      else: put_in(s.commands[:untracked], true)
  end

  defp commands(s, %{"type" => "commandExecution", "id" => id} = item, "item/completed") do
    if is_binary(item["processId"]) and is_nil(item["exitCode"]),
      do: put_in(s.commands[id], true),
      else: %{s | commands: Map.delete(s.commands, id)}
  end

  defp commands(s, _, _), do: s

  # Whether a turn that was to shorten the thread has what it was asked for, which is the
  # compaction alone.
  defp compressed(%{compact: :asked} = s, shown),
    do: if(Enum.any?(shown, &compaction?/1), do: %{s | compact: :done}, else: s)

  defp compressed(s, _shown), do: s

  defp compaction?({:event, %{"phase" => "final", "kind" => "compaction"}}), do: true
  defp compaction?(_shown), do: false

  # Nothing of the turn runs on: no command, helper, question or control.
  # The thread can take the next send as it is, so it may stay loaded.
  # One whose goal is active starts turns by itself, so that goes with its turn, and so does
  # one that can go on with no goal.
  defp quiet?(s) do
    s.commands == %{} and s.helpers == %{} and s.pending == %{} and s.controls == %{} and
      not Goal.active?(s) and not s.goal.held
  end

  # It was stopped as its goal went on, whichever came first, its stop or a turn's end.
  defp over(%{goal: %{stop: true}} = s, "completed"), do: over(s, "interrupted")
  defp over(%{compact: :asked} = s, "completed"), do: Driver.failed(s, :not_compacted)

  # The goal was to go on, and what the owner's plan allows is used up, which is no end of it.
  defp over(%{goal: %{spent: true}} = s, "completed"), do: Driver.failed(s, :quota)

  defp over(s, outcome) do
    result = %{"type" => "result", "outcome" => outcome}

    if outcome == "completed" and quiet?(s),
      do: rest(s, result),
      else: {:ok, %{s | stage: :done}, [{:event, unnamed(s, result)}]}
  end

  # What the owner sent into the turn and none of Codex's took is no part of the next.
  defp rest(s, result) do
    next = %{s | stage: :idle, patches: %{}, steers: []}
    {:ok, next, [{:event, Map.put(result, "idle", true)}]}
  end

  # A turn that ends before Codex answered the thread's name says so, for
  # the engine's log: the thread is not kept loaded for it.
  defp unnamed(s, result) do
    if "rename" in Map.values(s.controls),
      do: Map.put(result, "name", "unanswered"),
      else: result
  end

  # Each item shows as history gives it, through the one projection, so the
  # live item is the item history gives. A reasoning item says only that the
  # agent is thinking until it ends with its summary.
  defp project(%{"type" => "reasoning"}, "item/started", _),
    do: [Driver.item("progress", %{"phase" => "thinking"})]

  defp project(item, method, dir) do
    phase = if method == "item/completed", do: "final", else: "started"

    for shown <- items(item, :desktop, %{dir: dir}),
        do: Driver.projected(Map.put(shown, :phase, phase))
  end
end
