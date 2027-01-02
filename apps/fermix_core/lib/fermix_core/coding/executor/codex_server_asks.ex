defmodule FermixCore.Coding.Executor.CodexServerAsks do
  @moduledoc """
  What the sessions that Codex's server has loaded ask, and how each of it stands, as
  `CodexServerState` knows it. Pure, as all of that state.

  A request holds its turn, and the server says when it is resolved, whoever answered. So
  a card whose answer came from here ends as that answer said, and any other was answered
  in the terminal: a step that is then declined, or a turn that is then stopped, was a no,
  and anything else a yes. The server says either within milliseconds, and after a second
  nothing more is waited for.

  A question that holds nothing is open until a message of the owner's answers each part of
  it. Codex has a form for that, which names the parts, and an answer from here has it too.
  Any other message of the owner's closes them all, as the person there saw them all.

  A request that gets no card is never answered from here: the terminal is there for it.
  """
  alias FermixCoding.Codex.Terminal
  alias FermixCore.Coding.Executor.CodexServerCalls
  alias FermixCore.Coding.Executor.CodexServerThreads
  alias FermixCore.Coding.Protocol

  @confirm_ms 10_000
  @closing_ms 1_000
  # Of the questions answered from here, enough that no page read before asks one again.
  @given 64
  # No later try changes these.
  @for_good [:too_long_to_show, :nothing_to_show, :invalid_question, :unsupported_card] ++
              [:unsupported_decision, :already_asked]
  # What of the session's standing can have changed since it was asked of.
  @standing [:coding_off, :unknown_session, :not_approved, :archived, :fermix_turn] ++
              [:agent_unavailable]

  @typedoc "A part of a question: the item that asked, and its place there, from 0."
  @type part :: {String.t(), non_neg_integer()}

  # --- what is asked ----------------------------------------------------------------

  @doc "A request of the server's. The server sends one again to a follower that came back."
  @spec request(map(), map()) :: map()
  def request(
        state,
        %{"id" => id, "method" => method, "params" => %{"threadId" => thread} = params}
      )
      when is_binary(thread) do
    asked = %{method: method, params: params, id: id, item: params["itemId"]}
    opened(state, {:request, thread, id}, thread, Map.put(asked, :turn, text(params["turnId"])))
  end

  def request(state, %{"method" => method}),
    do: CodexServerCalls.log_once(state, {:unshown, method})

  defp text(value), do: if(is_binary(value), do: value)

  @doc """
  An entry of a session's history, read from the newest back: a question, a message of the
  owner's that answers parts of some, or any other message of theirs.
  """
  @spec read(map(), String.t(), map()) ::
          :message | :nothing | {:answers, [part()]} | {:question, map()}
  def read(_state, _thread, %{"turnId" => turn, "item" => %{"type" => "userMessage"} = item})
      when is_binary(turn) do
    case Terminal.answered(item) do
      {:ok, parts} -> {:answers, parts}
      :error -> :message
    end
  end

  def read(state, thread, %{"turnId" => turn, "item" => %{"id" => id} = item})
      when is_binary(turn) and is_binary(id) do
    key = {:question, thread, id}

    case Terminal.question(item) do
      {:ok, asked} -> if key in state.given, do: :nothing, else: question(key, turn, asked)
      :error -> :nothing
    end
  end

  def read(_state, _thread, _unknown), do: :nothing

  defp question({:question, _thread, item} = key, turn, asked),
    do: {:question, %{key: key, questions: asked, item: item, turn: turn}}

  @doc """
  What a reading found: questions, of those known before the answered, and the parts of any
  that were answered by name.
  """
  @spec read_back(map(), String.t(), [map()], [term()], [part()]) :: map()
  def read_back(state, thread, found, answered, parts) do
    state = Enum.reduce(answered, state, &answered_there(&2, state.asks[&1]))

    found
    |> Enum.reduce(state, &opened(&2, &1.key, thread, Map.delete(&1, :key)))
    |> answered_in_part(thread, parts)
  end

  @doc "An item of a thread is done."
  @spec completed(map(), String.t(), String.t() | nil, map()) :: map()
  def completed(state, thread, _turn, %{"type" => "userMessage"} = item) do
    state = CodexServerThreads.overtaken(state, thread)

    case Terminal.answered(item) do
      {:ok, parts} -> answered_in_part(state, thread, parts)
      :error -> spoken(state, thread)
    end
  end

  def completed(state, thread, turn, %{"id" => id} = item) do
    how = if item["status"] == "declined", do: :denied, else: :allowed
    state = decided(state, thread, &(&1.item == id), how)

    case read(state, thread, %{"turnId" => turn, "item" => item}) do
      {:question, asked} -> read_back(state, thread, [asked], [], [])
      _nothing -> state
    end
  end

  def completed(state, _thread, _turn, _item), do: state

  # Every open question of the thread, whichever the person there meant.
  defp spoken(state, thread) do
    Enum.reduce(questions(state, thread), state, &answered_there(&2, state.asks[&1]))
  end

  defp answered_in_part(state, thread, parts) do
    Enum.reduce(questions(state, thread), state, fn {_, _, item} = key, state ->
      named = for {^item, n} <- parts, do: n
      if named == [], do: state, else: part_answered(state, state.asks[key], named)
    end)
  end

  # It is over once each part of it is answered.
  defp part_answered(state, %{questions: asked} = ask, named) do
    parts = Enum.filter(Enum.uniq(named ++ ask.parts), &(&1 < length(asked)))

    cond do
      length(parts) < length(asked) -> put(state, %{ask | parts: parts})
      ask.stands == :answered -> taken(state, ask)
      true -> answered_there(state, ask)
    end
  end

  @doc "The open questions of a thread."
  @spec questions(map(), String.t()) :: [term()]
  def questions(state, thread),
    do: for({{:question, ^thread, _item} = key, _ask} <- state.asks, do: key)

  # An answer on its way from here is told by its own reply.
  defp answered_there(state, %{stands: :answered}), do: state
  defp answered_there(state, %{stands: :held} = ask), do: ended(state, ask, by_terminal(:allowed))
  defp answered_there(state, %{} = ask), do: uncounted(state, ask)
  defp answered_there(state, nil), do: state

  defp opened(state, key, _thread, _asked) when is_map_key(state.asks, key), do: state

  defp opened(state, {kind, _, _} = key, thread, asked) do
    ask =
      Map.merge(asked, %{
        key: key,
        kind: kind,
        thread: thread,
        # Its place among the others: the oldest is shown first.
        nth: state.nth,
        request_id: Protocol.id(),
        since: state.now,
        stands: :waiting,
        due: true,
        rested: false,
        told: false,
        task: nil,
        why: nil,
        card: nil,
        # Of a question, the parts that are answered.
        parts: [],
        replies: %{},
        given: nil,
        refused: false,
        how: nil
      })

    %{put(state, ask) | nth: state.nth + 1}
  end

  # --- its card ---------------------------------------------------------------------

  @doc """
  A look: what has no card yet is tried again. A thread at rest holds no request, so one
  that it still has at the second look is over, and the server said nothing of it.
  """
  @spec look(map()) :: map()
  def look(state), do: state |> in_order() |> Enum.reduce(state, &look(&2, &1))

  defp look(state, ask) do
    rests? = ask.kind == :request and match?(%{status: :rest}, state.threads[ask.thread])

    if rests? and ask.rested,
      do: lost(state, ask, :call_over),
      else: put(state, %{ask | due: true, rested: rests?})
  end

  defp in_order(state), do: state.asks |> Map.values() |> Enum.sort_by(& &1.nth)

  @doc "Brings each in line with its session: a card for the owner's, none for any other."
  @spec settle(map()) :: map()
  def settle(state) do
    state
    |> in_order()
    |> Enum.reject(&(&1.stands == :closing))
    |> Enum.reduce(state, &settle(&2, &1))
  end

  defp settle(state, ask) do
    case {state.threads[ask.thread], CodexServerThreads.owner(state, ask.thread)} do
      {%{status: :gone}, _owner} -> lost(state, ask, :session_closed)
      {_thread, {:other, reason}} -> lost(state, ask, reason)
      {%{parent: up}, _ours} when is_binary(up) and ask.kind == :question -> drop(state, ask)
      {_thread, {:ours, root, session}} -> place(state, ask, root, session)
      {_thread, :unknown} -> state
    end
  end

  defp place(state, %{stands: :waiting, due: true} = ask, root, session) do
    {state, ask} = told(state, ask, session)
    native = if root == ask.thread, do: ask.turn || turn(state, root), else: turn(state, root)

    # The newest turn of a session is known once its items are read.
    if native,
      do: carded(state, ask, session, native),
      else: put(state, %{ask | why: :no_turn})
  end

  defp place(state, _ask, _root, _session), do: state

  defp turn(state, root), do: state.threads[root].turn

  defp told(state, %{told: true} = ask, _session), do: {state, ask}

  defp told(state, ask, session) do
    ask = Map.merge(ask, %{told: true, task: session.task_id})
    {state |> put(ask) |> point(ask, %{state: :asked}), ask}
  end

  defp carded(state, ask, session, native) do
    case card(state, ask, session) do
      {:ok, event, replies} ->
        hold = %{
          request_id: ask.request_id,
          session: session,
          tool: ask[:method] || "question",
          input: %{"request" => ask[:id] || ask.item, "asked" => asked(ask)},
          native_turn: native,
          event: event,
          since: ask.since
        }

        state
        |> put(%{ask | replies: replies, due: false})
        |> CodexServerCalls.emit({:hold, ask.key, hold})

      {:error, reason} ->
        uncarded(state, ask, reason)
    end
  end

  defp asked(%{kind: :question} = ask), do: %{"questions" => ask.questions}
  defp asked(ask), do: ask.params

  defp card(_state, %{kind: :question} = ask, _session), do: Terminal.question_card(ask.questions)

  defp card(state, ask, session) do
    thread = state.threads[ask.thread]
    helper = if thread.parent, do: thread.name || :unnamed

    place = %{
      cwd: session.cwd,
      home: state.home,
      changes: thread.changes[ask.item],
      helper: helper
    }

    Terminal.card(ask.method, ask.params, place)
  end

  @doc "What the holder said of a card it was handed."
  @spec held(map(), term(), {:ok, String.t()} | {:error, term()}) :: map()
  def held(state, key, said) do
    case {state.asks[key], said} do
      {nil, _said} ->
        state

      {ask, {:ok, card}} ->
        put(state, %{ask | stands: :held, card: card, why: nil})

      {ask, {:error, reason}} when reason in @for_good ->
        uncarded(state, ask, reason)

      {ask, {:error, reason}} ->
        state |> put(%{ask | why: word(reason)}) |> standing(ask.thread, reason)
    end
  end

  defp standing(state, thread, reason) when reason in @standing do
    case CodexServerThreads.owner(state, thread) do
      {:ours, root, _session} -> CodexServerThreads.session(state, root, {:error, reason})
      _not_ours -> state
    end
  end

  defp standing(state, _thread, _can_change), do: state

  defp word(reason) when is_atom(reason), do: reason
  defp word(reason) when is_tuple(reason) and is_atom(elem(reason, 0)), do: elem(reason, 0)
  defp word(_reason), do: :operation_failed

  @doc "The holder is gone with its cards: what still waits gets another at the next look."
  @spec holder_gone(map()) :: map()
  def holder_gone(state) do
    asks = for {key, ask} <- state.asks, ask.stands != :closing, into: %{}, do: {key, unheld(ask)}
    %{state | asks: asks}
  end

  defp unheld(%{stands: :held} = ask),
    do: %{ask | stands: :waiting, card: nil, why: :holder_unavailable}

  defp unheld(ask), do: ask

  # --- its answer -------------------------------------------------------------------

  @doc "An app's answer to a card (`t:FermixCore.Coding.Executor.TerminalRequests.answer/0`)."
  @spec answered(map(), String.t(), map()) :: map()
  def answered(state, card, answer) do
    # What the terminal has decided meanwhile takes none any more.
    case Enum.find(state.asks, fn {_key, ask} -> ask.card == card and ask.stands == :held end) do
      {_key, ask} -> give(state, ask, answer)
      nil -> state
    end
  end

  defp give(state, %{kind: :request} = ask, answer) do
    chosen = ask.replies[answer.choice]

    case Terminal.result(chosen, answer.answers) do
      {:ok, result} ->
        refused = answer.kind == :deny or Terminal.bars?(chosen)

        state
        |> put(%{ask | stands: :answered, given: answer.kind, refused: refused})
        |> CodexServerCalls.emit({:send, %{"id" => ask.id, "result" => result}})
        |> CodexServerCalls.emit({:timer, {:confirm, ask.key}, @confirm_ms})

      :invalid ->
        unusable(state, ask, answer.kind)
    end
  end

  defp give(state, %{kind: :question} = ask, answer) do
    case Terminal.message(ask.item, ask.questions, answer.answers) do
      {:ok, text} ->
        ask = %{ask | stands: :answered, given: answer.kind}
        say(state, Map.put(ask, :text, text), way(state.threads[ask.thread]))

      :invalid ->
        unusable(state, ask, answer.kind)
    end
  end

  # Into the turn while it runs, else as the next one.
  defp way(%{status: :active, turn: turn}) when is_binary(turn), do: {:steer, turn}
  defp way(_thread), do: :start

  # Nothing but the message: the session keeps its model and its permissions.
  defp say(state, ask, way) do
    input = %{"threadId" => ask.thread, "input" => [%{"type" => "text", "text" => ask.text}]}
    state = put(state, %{ask | how: way})

    case way do
      {:steer, turn} ->
        params = Map.put(input, "expectedTurnId", turn)
        CodexServerCalls.call(state, {:message, ask.key}, "turn/steer", params)

      :start ->
        CodexServerCalls.call(state, {:message, ask.key}, "turn/start", input)
    end
  end

  defp unusable(state, ask, kind) do
    state
    |> CodexServerCalls.emit({:log, {:unusable, kind}})
    |> CodexServerCalls.emit({:ended, ask.card, unanswered(:answer_unusable, nil)})
    |> put(%{ask | stands: :uncarded, card: nil})
  end

  @doc "The reply to the message that answers a question."
  @spec replied(map(), term(), {:ok, map()} | {:error, map()}) :: map()
  def replied(state, key, reply) do
    case {state.asks[key], reply} do
      {%{stands: :answered} = ask, {:ok, _turn}} -> taken(state, ask)
      {%{stands: :answered} = ask, {:error, error}} -> refused(state, ask, error)
      _over_by_then -> state
    end
  end

  defp refused(state, %{how: {:steer, _turn}} = ask, %{"message" => why}) when is_binary(why) do
    # The turn it was for has ended, or another has begun.
    if why =~ "active turn", do: say(state, ask, :start), else: refused(state, ask)
  end

  defp refused(state, ask, _error), do: refused(state, ask)

  defp refused(state, ask) do
    state
    |> CodexServerCalls.emit({:log, :refused})
    |> CodexServerCalls.emit({:ended, ask.card, unanswered(:answer_refused, nil)})
    |> put(%{ask | stands: :uncarded, card: nil})
  end

  # The message itself can come back before the reply to it does. A page that was asked for
  # before has the question and not the message.
  defp taken(state, ask) do
    given = Enum.take([ask.key | state.given], @given)
    ended(%{state | given: given}, ask, by_app(ask))
  end

  # --- how it ends ------------------------------------------------------------------

  @doc "The server says that a request is resolved, and not by whom."
  @spec resolved(map(), String.t(), term()) :: map()
  def resolved(state, thread, id) do
    case state.asks[{:request, thread, id}] do
      %{stands: :answered} = ask ->
        ended(state, ask, by_app(ask))

      %{stands: :held} = ask ->
        state
        |> put(%{ask | stands: :closing})
        |> CodexServerCalls.emit({:closing, ask.card})
        |> CodexServerCalls.emit({:timer, {:closing, ask.key}, @closing_ms})

      %{stands: :closing} ->
        state

      %{} = ask ->
        uncounted(state, ask)

      nil ->
        state
    end
  end

  @doc "A turn is over, and every request of it with it."
  @spec turn_over(map(), String.t(), map()) :: map()
  def turn_over(state, thread, %{"id" => turn} = over) do
    how = if over["status"] == "interrupted", do: :denied, else: :allowed
    own? = &(&1.kind == :request and &1.turn in [nil, turn])
    state = decided(state, thread, own?, how)
    left = Enum.filter(in_order(state), &(&1.thread == thread and own?.(&1)))
    Enum.reduce(left, state, &lost(&2, &1, :call_over))
  end

  def turn_over(state, _thread, _turn), do: state

  # What came after the terminal's answer says which it was.
  defp decided(state, thread, which?, how) do
    closing = Enum.filter(in_order(state), &(&1.stands == :closing and &1.thread == thread))
    Enum.reduce(Enum.filter(closing, which?), state, &ended(&2, &1, by_terminal(how)))
  end

  @doc "A time is up: for the word of an answer given here, or for that of one given there."
  @spec timer(map(), {:confirm | :closing, term()}) :: map()
  def timer(state, {what, key}) do
    case {what, state.asks[key]} do
      {:confirm, %{stands: :answered} = ask} ->
        CodexServerCalls.emit(state, {:unconfirmed, ask.card})

      {:closing, %{stands: :closing} = ask} ->
        ended(state, ask, by_terminal(:allowed))

      _over_by_then ->
        state
    end
  end

  @doc "Whether what becomes of a request in this thread is still to be told."
  @spec awaited?(map(), String.t()) :: boolean()
  def awaited?(state, thread) do
    Enum.any?(state.asks, fn {_key, ask} ->
      ask.thread == thread and ask.kind == :request and ask.stands in [:held, :answered, :closing]
    end)
  end

  @spec any?(map(), String.t()) :: boolean()
  def any?(state, thread), do: Enum.any?(state.asks, fn {_key, ask} -> ask.thread == thread end)

  @doc "The connection is gone, and everything it was asked on with it."
  @spec closed(map(), atom()) :: map()
  def closed(state, reason),
    do: state |> in_order() |> Enum.reduce(state, &lost(&2, &1, reason))

  # Nobody will say any more what came of it.
  defp lost(state, %{stands: :closing} = ask, _reason),
    do: ended(state, ask, by_terminal(:allowed))

  defp lost(state, %{stands: stands} = ask, reason) when stands in [:held, :answered],
    do: ended(state, ask, unanswered(reason || :session_closed, ask.given))

  defp lost(state, ask, reason), do: uncounted(state, %{ask | why: ask.why || reason})

  defp ended(state, ask, ending),
    do: state |> drop(ask) |> CodexServerCalls.emit({:ended, ask.card, ending})

  # It is over and never had a card, or has none any more.
  defp uncounted(state, %{stands: :waiting, told: true} = ask),
    do: state |> no_card(ask, ask.why) |> drop(ask)

  defp uncounted(state, ask), do: drop(state, ask)

  # It stays known until it is over, so that it is not tried again.
  defp uncarded(state, ask, reason) do
    state = no_card(state, ask, reason)
    put(state, %{ask | stands: :uncarded, why: reason})
  end

  defp no_card(state, ask, reason) do
    state = point(state, ask, %{state: :ended, outcome: :no_card, reason: reason})

    if reason == :unsupported_decision,
      do: CodexServerCalls.log_once(state, {:unshown, ask.method}),
      else: CodexServerCalls.emit(state, {:log, {:no_card, reason}})
  end

  defp point(state, ask, more) do
    ids = %{request_id: ask.request_id, vendor: "codex", task_id: ask.task}
    waited = %{waited_ms: state.now - ask.since}
    CodexServerCalls.emit(state, {:point, ids |> Map.merge(waited) |> Map.merge(more)})
  end

  defp by_app(ask) do
    outcome = if ask.refused, do: :denied, else: :allowed
    %{outcome: outcome, by: :app, reason: nil}
  end

  defp by_terminal(outcome), do: %{outcome: outcome, by: :terminal, reason: nil}
  defp unanswered(reason, kind), do: %{outcome: :unanswered, by: nil, reason: reason, given: kind}

  defp put(state, ask), do: %{state | asks: Map.put(state.asks, ask.key, ask)}
  defp drop(state, ask), do: %{state | asks: Map.delete(state.asks, ask.key)}
end
