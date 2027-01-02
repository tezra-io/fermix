defmodule FermixCoding.Codex do
  @moduledoc "One app-server connection. No user input until the engine commits the returned native thread id."
  @behaviour FermixCoding.Driver
  alias FermixCoding.Codex.Approvals
  alias FermixCoding.Codex.Door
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

  def control(%{stage: stage} = s, %{"type" => "send", "text" => text} = cmd)
      when stage in [:bound, :idle] and is_binary(text) do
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
  def control(%{stage: stage} = s, %{"type" => "compact"} = cmd)
      when stage in [:bound, :idle] and not is_map_key(cmd, "text") do
    next = %{next_turn(s) | compact: :asked}
    {:ok, next, [rpc(next.starting, "thread/compact/start", %{"threadId" => s.thread})]}
  end

  # Codex answers a steer at once, so one goes at a time, and the agent reads
  # them in the order they came.
  def control(%{stage: :running} = s, %{"type" => "steer", "ref" => ref, "text" => text})
      when is_binary(ref) and is_binary(text) and length(s.steers) < @steers do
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
  def control(%{stage: :running} = s, %{"type" => "interrupt"}) when map_size(s.controls) < 16 do
    {asked, unasked} = Enum.split(s.steers, 1)
    params = %{"threadId" => s.thread, "turnId" => s.turn}
    asked = %{s | steers: asked, stopping: true}
    {:ok, next, stop} = sent(asked, "interrupt", "turn/interrupt", params)
    refused = for {ref, _text} <- unasked, do: {:event, Wire.rejection("steer", ref)}
    {:ok, next, stop ++ refused}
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

  # What a helper asked can still wait as the turn that carries a plan out is sent.
  def control(%{stage: stage} = s, %{"type" => "answer"} = cmd) when stage in [:sent, :running],
    do: Approvals.answer(s, cmd)

  # Codex has ended its own turn by then, so there is nothing of it to stop.
  def control(%{stage: :planned} = s, %{"type" => "interrupt"}), do: over(s, "interrupted")

  # An interrupt takes only a running native turn, as a steer does: one not
  # yet started, already ended, or with too many unanswered controls refuses it.
  def control(s, %{"type" => "interrupt"}), do: Driver.rejected(s, "interrupt")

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
    named(next, [rpc(next.starting, "turn/start", args)])
  end

  # The first turn starts with the request ID the opening leaves free; any
  # other of the thread's takes the next free ID.
  defp next_turn(%{stage: stage} = s) do
    {id, counter} = if stage == :bound, do: {3, s.counter}, else: {s.counter, s.counter + 1}
    next = %{s | stage: :sent, starting: id, counter: counter}
    %{next | compact: nil, plan: nil, stopping: false}
  end

  # Codex answers each control by its ID; an error answers only that control.
  defp sent(s, control, method, params) do
    next = %{s | counter: s.counter + 1, controls: Map.put(s.controls, s.counter, control)}
    {:ok, next, [rpc(s.counter, method, params)]}
  end

  # The oldest steer Codex has yet to be asked to take, if any.
  defp steered(%{steers: []} = s), do: {:ok, s, []}

  defp steered(%{steers: [{_ref, text} | _]} = s) do
    params = %{"threadId" => s.thread, "expectedTurnId" => s.turn, "input" => input(text)}
    sent(s, "steer", "turn/steer", params)
  end

  # Codex answered the steer it was asked to take, so the next one goes.
  defp steer_answered(%{steers: [{ref, _text} | left]} = s, said) do
    {:ok, next, asked} = steered(%{s | steers: left})
    {:ok, next, [{:event, said.("steer", ref)} | asked]}
  end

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

  defp rpc(id, method, params),
    do:
      {:write,
       %{
         "id" => id,
         "method" => method,
         "params" => Map.reject(params, fn {_, v} -> is_nil(v) end)
       }}

  @impl true
  def native(%{stage: :done} = s, _frame), do: {:ok, s, []}

  # A retained thread waits for its next send. A request or a turn it
  # starts on its own is not Fermix's, and the engine unloads it.
  def native(%{stage: :idle}, %{"id" => _, "method" => _}), do: {:error, :unsupported_decision}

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
      do: {:ok, %{s | stage: :opening}, [{:write, %{"method" => "initialized"}}, open(s)]},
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

  def native(%{starting: start} = s, %{"id" => start, "result" => %{"turn" => %{"id" => id}}})
      when is_binary(id),
      do: started(s, id)

  def native(%{starting: start, compact: asked} = s, %{"id" => start, "result" => _})
      when not is_nil(asked),
      do: {:ok, s, []}

  # A steer the native turn took is the one control the engine waits on.
  def native(s, %{"id" => id, "result" => _}) when is_map_key(s.controls, id) do
    {control, controls} = Map.pop(s.controls, id)
    next = %{s | controls: controls}
    if control == "steer", do: steer_answered(next, &Wire.acceptance/2), else: {:ok, next, []}
  end

  # A steer or an interrupt the native turn refused, for one that has just
  # ended for instance. Errors answering the opening requests end the turn.
  def native(s, %{"id" => id, "error" => _}) when is_map_key(s.controls, id) do
    {control, controls} = Map.pop(s.controls, id)
    next = %{s | controls: controls}

    if control == "steer",
      do: steer_answered(next, &Wire.rejection/2),
      else: Driver.rejected(next, control)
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

    cond do
      s.requested ->
        rpc(
          2,
          "thread/resume",
          Map.merge(params, %{"threadId" => s.requested, "excludeTurns" => true})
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

  defp started(%{stage: :sent} = s, id) do
    {next, told} = Plan.told(%{s | stage: :running, turn: id})
    {:ok, next, [{:event, %{"type" => "started", "native_turn" => id, "model" => s.ran}} | told]}
  end

  defp started(%{turn: id} = s, id), do: {:ok, s, []}

  defp started(%{stage: stage}, _id),
    do: Driver.refused(:unexpected_turn, "turn started in stage #{stage}")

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

  defp notification(%{turn: id} = s, "turn/completed", %{
         "turn" => %{"id" => id, "status" => outcome} = turn
       })
       when is_map_key(@status, outcome) and is_binary(id) do
    cond do
      outcome == "failed" -> failure(s, turn["error"])
      outcome == "completed" and s.compact == :asked -> Driver.failed(s, :not_compacted)
      outcome == "completed" and Plan.asks?(s) -> Plan.ask(s)
      true -> over(s, @status[outcome])
    end
  end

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
  defp quiet?(s),
    do: s.commands == %{} and s.helpers == %{} and s.pending == %{} and s.controls == %{}

  defp over(s, outcome) do
    result = %{"type" => "result", "outcome" => outcome}

    if outcome == "completed" and quiet?(s),
      do: rest(s, result),
      else: {:ok, %{s | stage: :done}, [{:event, unnamed(s, result)}]}
  end

  defp rest(s, result),
    do: {:ok, %{s | stage: :idle, patches: %{}}, [{:event, Map.put(result, "idle", true)}]}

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
