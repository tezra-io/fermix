defmodule FermixCoding.Codex.Goal do
  @moduledoc """
  A goal of a Codex session: a sentence it works toward by itself, turn after turn, until it is
  done or something stops it. Codex keeps the goal with the session and starts each of those
  turns, with no message of anyone's in it, whoever set the goal and wherever. So a turn of
  Fermix's goes on over them, and ends with the one that none follows.

  What is known of it is kept here beside the turn that runs (`t:t/0`). The sentence is its
  owner's text: no log and no trace has it.
  """
  alias FermixCoding.Driver

  # What a goal is doing in Code's words, by Codex's.
  @states %{
    "active" => "active",
    "paused" => "paused",
    "blocked" => "blocked",
    "usageLimited" => "usage_limited",
    "budgetLimited" => "budget_limited",
    "complete" => "complete"
  }
  # Codex tells what its owner did from what it does to a goal itself.
  @owner %{"origin" => "user"}
  # How long the next turn of a goal has to begin. Codex starts it within a moment.
  @next_ms 30_000

  @typedoc """
  A goal as every app is told it: the `objective`, its `state`, and what was used of it, in
  tokens and in seconds, with the most tokens it may use, nil where it has no such limit.
  """
  @type shown :: %{String.t() => String.t() | non_neg_integer() | nil}

  @typedoc """
    * `said`: the last word on the goal, nil for none, `:unknown` until Codex said so of a
      session that had one turn or more before.
    * `told`: what the engine was told of it, and holds while the session is loaded.
    * `asks`: what is asked of Codex as the turn begins, where that is its goal: what its turns
      run with, for `{:new, _, _}` or `:resume`, then the clear of the one of before, for
      `{:clear, new}`, and then the goal itself, for `:set`.
    * `ahead`: a turn of the goal's began before the owner's message was there.
    * `unread`: the message may not be in the turn that runs: `:asked` until Codex named a turn
      for it, and then that turn.
    * `began`: a turn of Codex's was this one of Fermix's.
    * `stop`: a stop came while the session went on with it.
    * `due`: the owner stopped the turn before Codex said how the goal stands, so it is paused
      then if it goes on.
    * `spent`: what the owner's plan allows stopped it in this turn.
    * `waits`: which wait for a next turn this is, so that an earlier one's end says nothing.
    * `held`: the program runs without Codex's goals, so no turn of this one's begins in it.
  """
  @type new :: {:new, String.t(), pos_integer() | nil}
  @type t :: %{
          said: shown() | nil | :unknown,
          told: shown() | nil | :unknown,
          asks: new() | :resume | {:clear, new()} | :set | nil,
          ahead: boolean(),
          unread: String.t() | :asked | nil,
          began: boolean(),
          stop: boolean(),
          due: boolean(),
          spent: boolean(),
          waits: non_neg_integer(),
          held: boolean()
        }

  @spec new() :: t()
  def new,
    do: Map.merge(%{said: nil, told: nil, ahead: false, waits: 0, held: false}, afresh())

  defp afresh,
    do: %{asks: nil, unread: nil, began: false, stop: false, due: false, spent: false}

  @doc "What is kept of the goal of a session that had a turn before: nothing is known of it yet."
  @spec unknown(t()) :: t()
  def unknown(goal) when is_map(goal), do: %{goal | said: :unknown, told: :unknown}

  @doc "What is kept of it as the next turn of Fermix's begins."
  @spec next(t()) :: t()
  def next(goal) when is_map(goal), do: goal |> Map.merge(afresh()) |> Map.put(:ahead, false)

  @doc """
  What is kept of it in a program that is to leave goals alone: the thread opens without Codex's,
  which leaves the one there as it is, and the next program goes on with it.
  """
  @spec held(t()) :: t()
  def held(goal) when is_map(goal), do: %{goal | held: true}

  @doc """
  The driver's state before the thread opens, by what Codex `answer`ed of its goal: one that is
  active is held (`held/1`).
  """
  @spec hold(map(), map()) :: map()
  def hold(%{goal: goal} = s, answer) when is_map(answer),
    do: %{s | goal: %{goal | held: match?(%{"state" => "active"}, shown(answer["goal"]))}}

  @doc "A goal as Codex says it, in Code's words: nil for none, and for one in a state Code does not know."
  @spec shown(term()) :: shown() | nil
  def shown(%{"objective" => text, "status" => status} = goal)
      when is_binary(text) and is_map_key(@states, status) do
    %{
      "objective" => text,
      "state" => @states[status],
      "tokens_used" => count(goal["tokensUsed"]) || 0,
      "token_limit" => count(goal["tokenBudget"]),
      "seconds_used" => count(goal["timeUsedSeconds"]) || 0
    }
  end

  def shown(_none), do: nil

  defp count(n) when is_integer(n) and n >= 0, do: n
  defp count(_none), do: nil

  @doc "The driver's state with what an answer or a note of Codex's says of the goal, and what the engine is told."
  @spec heard(map(), map()) :: {map(), [Driver.action()]}
  def heard(s, answer) when is_map(s) and is_map(answer), do: s |> noted(answer) |> news()

  @doc "The same of a session at rest, whose next turn tells the engine."
  @spec noted(map(), map()) :: map()
  def noted(%{goal: goal} = s, answer) when is_map(answer) do
    now = shown(answer["goal"])
    spent = active?(s) and is_map(now) and now["state"] == "usage_limited"
    due = goal.due and (changing?(s) or match?(%{"state" => "active"}, now))
    %{s | goal: %{goal | said: now, spent: goal.spent or spent, due: due}}
  end

  @doc "What the engine has yet to be told of the goal."
  @spec news(map()) :: {map(), [Driver.action()]}
  def news(%{goal: %{said: said, told: told}} = s) when said == :unknown or said == told,
    do: {s, []}

  def news(%{goal: %{said: said} = goal} = s),
    do: {%{s | goal: %{goal | told: said}}, [Driver.goal(said)]}

  @doc "Whether the session goes on with its goal by itself, as far as is known."
  @spec active?(map()) :: boolean()
  def active?(%{goal: %{said: %{"state" => "active"}}}), do: true
  def active?(s) when is_map(s), do: false

  @doc "Whether Codex was asked to give the session another goal, and has yet to do it."
  @spec changing?(map()) :: boolean()
  def changing?(%{goal: %{asks: asks}}), do: asks == :set or match?({:clear, _goal}, asks)

  @doc "Whether a turn of Codex's can begin beside those Fermix asked for: the goal's, or a message's that went into none yet."
  @spec starts?(map()) :: boolean()
  def starts?(%{goal: %{said: said, unread: unread}} = s),
    do: said == :unknown or active?(s) or not is_nil(unread)

  @doc """
  Whether another turn of Codex's follows the one that ended: the goal's next, or that of a
  message which went into none yet, or the first of a goal that is being set. In Plan mode Codex
  leaves a goal alone, and a goal that is held back has no turn after it either. Once the owner
  stopped the turn none does, as soon as Codex said that the goal is paused, or that it does not
  go on.
  """
  @spec follows?(map()) :: boolean()
  def follows?(%{stopping: true, goal: %{due: due}} = s),
    do: due or (active?(s) and "goal_stop" in Map.values(s.controls))

  def follows?(%{goal: goal} = s) do
    (active?(s) and s.mode != "plan" and not goal.held) or not is_nil(goal.unread) or
      not is_nil(goal.asks)
  end

  @doc "The state that waits for the goal's next turn, which its own clock bounds."
  @spec wait(map()) :: Driver.reply()
  def wait(%{goal: goal} = s) do
    n = goal.waits + 1
    expiry = {:after, @next_ms, %{"type" => "goal_turn", "wait" => n}}
    {:ok, %{s | stage: :waiting, patches: %{}, goal: %{goal | waits: n}}, [expiry]}
  end

  @doc "Turn `id` of Codex's began: the message's own, or one that its message may not be in."
  @spec began(map(), String.t()) :: map()
  def began(%{goal: goal, stage: stage, turn: named} = s, id) when is_binary(id) do
    unread =
      cond do
        goal.unread == id -> nil
        # Codex named this turn for the message, and another one runs.
        stage == :running and named != id -> named
        true -> goal.unread
      end

    %{s | goal: %{goal | began: true, unread: unread}}
  end

  @doc """
  Codex named turn `id` for the message. Where that is another than the one that runs, the
  message went into that one, or has its own once it ended: which, Codex says later.
  """
  @spec named(map(), String.t()) :: map()
  def named(%{goal: goal, turn: turn} = s, id) when is_binary(id),
    do: %{s | goal: %{goal | unread: if(turn != id, do: id), began: goal.began or turn == id}}

  @doc "A message shows in the turn that runs once it is read there."
  @spec read(map(), map()) :: map()
  def read(%{goal: goal} = s, %{"type" => "userMessage"}),
    do: %{s | goal: %{goal | unread: nil, began: true}}

  def read(s, item) when is_map(s) and is_map(item), do: s

  @doc """
  What sets a goal on `thread`, or goes on with the one it has: the method and its parameters.
  A goal with no limit says so, or Codex keeps the limit of the one before.
  """
  @spec set(String.t(), new() | :resume) :: {String.t(), map()}
  def set(thread, {:new, text, limit}) when is_binary(thread) and is_binary(text),
    do: change(thread, %{"status" => "active", "objective" => text, "tokenBudget" => limit})

  def set(thread, :resume) when is_binary(thread), do: change(thread, %{"status" => "active"})

  @doc "What pauses the goal of `thread`, or clears it: the method and its parameters."
  @spec rest(String.t(), String.t()) :: {String.t(), map()}
  def rest(thread, "pause") when is_binary(thread), do: change(thread, %{"status" => "paused"})

  def rest(thread, "clear") when is_binary(thread),
    do: {"thread/goal/clear", Map.put(@owner, "threadId", thread)}

  defp change(thread, fields),
    do: {"thread/goal/set", @owner |> Map.merge(fields) |> Map.put("threadId", thread)}

  @doc "What reads the goal of `thread`: the method and its parameters."
  @spec read_call(String.t()) :: {String.t(), map()}
  def read_call(thread) when is_binary(thread), do: {"thread/goal/get", %{"threadId" => thread}}
end
