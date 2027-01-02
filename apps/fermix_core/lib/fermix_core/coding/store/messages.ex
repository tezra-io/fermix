defmodule FermixCore.Coding.Store.Messages do
  @moduledoc """
  The messages one session of this computer sends another, and the answers
  that go back, as transactions of this computer's store.

  A message is `waiting` until a turn takes it (`reading`) and its agent has it
  (`read`). One that wants an answer is `answered` in the transaction that
  writes the answer, a message of its own: what a turn at work sends back with
  the tool, or what the turn that read it ended on, as it is settled. One that
  never reaches its session is `returned`. A message's text is kept only while
  it waits: the statement that records it read or returned deletes it.

  Every step answers the points it made for the trace, which name the message
  and never hold its text. What a session waits for is on its row, so a step
  that moves it records a row change (`Pages.touch/2`).

  A session its owner stopped stays stopped until they write in it: whatever is
  for it waits till then, and starts nothing.

  An answer or a notice is never lost to a turn that failed: it waits for the
  next one in which that session's agent runs, and starts none by itself.
  """
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.StoreSql, as: DB

  # The longest text one message or answer carries, in bytes.
  @text_bytes 32_768
  # How many messages may follow one another, or go out of one turn, without a
  # word from the owner, how many may wait for one session, and how many one turn
  # may have waiting.
  @in_a_row 20
  @for_one 20
  @of_one 10
  # How long a message waits to be read. What it asks for is stale by then; an
  # answer or a notice is not, and waits for as long as its session is there.
  @waits_s 86_400
  @kept_s 30 * 86_400
  @several 10
  @cut "\n\n[The answer was longer than 32 KB and was cut here.]"
  @between "\n\n"

  # A message that still owes its sender an answer.
  @awaited "kind='message' AND reply=1 AND state IN ('waiting','reading','read')"
  @point "message_id,from_task,to_task,kind,depth,state,created_at"
  # Whether message `m` can go now. One that a failed turn never read
  # (`after_seq`) goes once its session's agent has run in a later turn of
  # Fermix's: another turn on it alone would fail as that one did. An archived
  # session takes nothing, so there it goes to be told so.
  @ready """
  m.state='waiting' AND (m.after_seq IS NULL OR
    EXISTS (SELECT 1 FROM coding_tasks a WHERE a.task_id=m.to_task AND a.archived=1) OR
    EXISTS (SELECT 1 FROM coding_turns v WHERE v.task_id=m.to_task AND v.seq>m.after_seq
      AND v.intent!='external' AND v.native_turn IS NOT NULL))
  """
  # What is owed for session ?1 once it is gone, and what the rows call it: to
  # who wrote to it and heard nothing, and to who has yet to get its last word.
  # Nothing is owed to a session that is gone too.
  @owed """
  SELECT m.from_task,m.to_task,m.message_id,m.depth,m.binding,m.home,m.owner,
    CASE m.from_task WHEN ?1 THEN m.title ELSE m.to_title END,
    CASE m.from_task WHEN ?1 THEN m.agent ELSE m.to_agent END
  FROM coding_messages m JOIN coding_tasks o
    ON o.task_id=CASE m.from_task WHEN ?1 THEN m.to_task ELSE m.from_task END
  WHERE (m.to_task=?1 AND m.kind='message' AND
      (m.state IN ('waiting','reading') OR (m.state='read' AND m.reply=1)))
    OR (m.from_task=?1 AND m.kind!='message' AND m.state='waiting')
  ORDER BY m.rowid
  """

  @typedoc "What the trace is told of one message: never its text."
  @type point :: %{
          message_id: String.t(),
          from_task: String.t(),
          to_task: String.t(),
          kind: String.t(),
          depth: non_neg_integer(),
          state: String.t(),
          waited_ms: non_neg_integer()
        }

  @doc "The longest text one message or answer carries, in bytes."
  @spec text_bytes() :: pos_integer()
  def text_bytes, do: @text_bytes

  @doc "How many messages may be sent in a row without a word from the owner."
  @spec in_a_row() :: pos_integer()
  def in_a_row, do: @in_a_row

  @spec execute(term(), tuple() | atom(), integer()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:send, s, from, ask}, now)
      when is_map(s) and is_map(from) and is_map(ask) and is_integer(now) do
    DB.in_transaction(conn, fn -> send_message(conn, s, from, ask, now) end)
  end

  # What a session's running turn may write to, as rows of the list.
  def execute(conn, {:reachable, s, %{task_id: id} = from, ask}, now)
      when is_map(s) and is_binary(id) and is_map(ask) and is_integer(now) do
    with {:ok, _sender} <- sender(conn, s, from), do: Pages.others(conn, s, id, ask, now)
  end

  # The sessions a message waits for, the longest waiting first: by the rows, as
  # a computer's clock can go back between two of them. One that is being handed
  # a message is not among them: it takes one at a time.
  def execute(conn, :due, _now) do
    sql = """
    SELECT to_task FROM coding_messages m WHERE #{@ready} AND NOT EXISTS (
      SELECT 1 FROM coding_messages r WHERE r.to_task=m.to_task AND r.state='reading')
    GROUP BY to_task ORDER BY MIN(rowid)
    """

    with {:ok, rows} <- DB.query_all(conn, sql, []), do: {:ok, List.flatten(rows)}
  end

  def execute(conn, {:next, to}, now) when is_binary(to) and is_integer(now),
    do: next(conn, to, now)

  # Why it still waits, for the owner of this computer's store to read.
  def execute(conn, {:refused, id, reason}, _now) when is_binary(id) and is_binary(reason),
    do: with(:ok <- refused(conn, id, reason), do: {:ok, :waiting})

  # Answer or notice `id` waits for the person to clear its way. It stays the
  # first for its session, and what is in its way is in that of all behind it,
  # so each message there goes back now, for the same reason.
  def execute(conn, {:hold, id, code, sentence}, now)
      when is_binary(id) and is_binary(code) and is_binary(sentence) and is_integer(now) do
    behind = """
    to_task=(SELECT to_task FROM coding_messages WHERE message_id=? AND state='waiting')
      AND state='waiting' AND kind='message'
    """

    why = fn _agent -> sentence end

    DB.in_transaction(conn, fn ->
      with :ok <- refused(conn, id, code),
           {:ok, rows} <- close(conn, behind, [id], code, now),
           do: returned(conn, rows, why, now)
    end)
  end

  def execute(conn, {:hand, id, turn}, _now) when is_binary(id) and is_binary(turn) do
    DB.in_transaction(conn, fn ->
      with {:ok, _running} <- running(conn, turn), do: hand(conn, id, turn)
    end)
  end

  def execute(conn, {:back, id, reason}, now) when is_binary(id) and is_binary(reason) do
    sql = """
    UPDATE coding_messages SET state='waiting',read_turn=NULL,refusal=?
    WHERE message_id=? AND state='reading' RETURNING #{@point}
    """

    one(conn, sql, [reason, id], now)
  end

  def execute(conn, {:read, id, turn}, now)
      when is_binary(id) and is_binary(turn) and is_integer(now),
      do: DB.in_transaction(conn, fn -> read(conn, id, turn, now) end)

  def execute(conn, {:return, id, code, sentence}, now)
      when is_binary(id) and is_binary(code) and is_binary(sentence) and is_integer(now) do
    why = fn _agent -> sentence end

    DB.in_transaction(conn, fn ->
      with {:ok, [_ | _] = rows} <-
             close(conn, "message_id=? AND state='waiting'", [id], code, now),
           do: returned(conn, rows, why, now)
    end)
  end

  # The access message `id` was sent under has ended, so nothing sent under it
  # is delivered or answered any more, and no session is told.
  def execute(conn, {:close, id}, now) when is_binary(id) and is_integer(now) do
    where = """
    binding=(SELECT binding FROM coding_messages WHERE message_id=?)
      AND (state='waiting' OR (state='read' AND reply=1))
    """

    DB.in_transaction(conn, fn ->
      with {:ok, rows} <- close(conn, where, [id], "access_ended", now),
           {:ok, _} <- Pages.touch(conn, askers(rows)),
           do: {:ok, points(rows, now)}
    end)
  end

  # The owner spoke in a running turn: what it sends from here on follows
  # from the owner's words and no longer from the messages it read.
  def execute(conn, {:owner_word, turn}, _now) when is_binary(turn) do
    with :ok <- DB.execute(conn, "UPDATE coding_turns SET depth=0 WHERE turn_id=?", [turn]),
         do: {:ok, :heard}
  end

  def execute(_conn, _op, _now), do: {:error, :unknown_operation}

  @doc """
  The message that starts the turn of this claim, if one does, is that turn's
  to read. Runs inside the transaction that begins the turn, so neither stands
  without the other. A session its owner stopped since the message was looked at
  begins none.
  """
  @spec claimed(term(), map()) :: :ok | {:error, term()}
  def claimed(conn, %{message_id: id, turn_id: turn, task_id: task}) when is_binary(id) do
    sql = """
    UPDATE coding_messages SET state='reading',read_turn=?
    WHERE message_id=? AND to_task=? AND state='waiting'
    """

    with {:ok, false} <- stopped?(conn, task, turn),
         {:ok, 1} <- DB.execute_changes(conn, sql, [turn, id, task]) do
      :ok
    else
      {:ok, true} -> {:error, :owner_stop}
      {:ok, 0} -> {:error, :message_closed}
      {:error, reason} -> {:error, reason}
    end
  end

  def claimed(_conn, _claim), do: :ok

  # Whether the last turn Fermix ran in session `task`, but for turn `but`, is
  # one its owner stopped.
  defp stopped?(conn, task, but) do
    sql = """
    SELECT stopped FROM coding_turns WHERE task_id=? AND turn_id IS NOT ? AND intent!='external'
    ORDER BY seq DESC LIMIT 1
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [task, but]), do: {:ok, rows == [[1]]}
  end

  @doc """
  What the end of a turn does to the messages it was given, inside the
  transaction that settles it. One it never read waits again, but for the turn's
  own first words: a turn that fails on them would fail again, so a message is
  returned, and an answer or a notice waits for a later turn there. Where the
  owner stopped the turn, or Fermix itself stopped, they wait as any other. They
  do so under a new ID, since a turn starts only once by one. `r.answers` holds
  what the turn said since it read each message, by its ID, so one it names
  counts as read though the store has yet to hear so. Each session that wanted
  an answer gets one message: that, or what happened instead.
  """
  @spec settled(term(), map(), String.t()) :: {:ok, [point()]} | {:error, term()}
  def settled(conn, r, result) when is_map(r) and is_binary(result) do
    with {:ok, [[now]]} <- DB.query_all(conn, "SELECT unixepoch()", []),
         {:ok, late} <- read_late(conn, r, now),
         {:ok, unread} <- unread(conn, r, result, now),
         {:ok, awaited} <- awaited(conn, r.turn_id),
         {:ok, answered} <- answered(conn, r, result, awaited, now),
         do: {:ok, late ++ unread ++ answered}
  end

  @doc """
  Remove what is left of sessions that are gone, as `removing/3` does, but for
  Fermix's own word that one is. An engine from before messages, which knew only
  its own tables, leaves it when it forgets a session.
  """
  @spec orphaned(term()) :: :ok | {:error, term()}
  def orphaned(conn) do
    gone = """
    SELECT id,unixepoch() FROM (
      SELECT from_task AS id FROM coding_messages WHERE kind!='notice'
      UNION SELECT to_task FROM coding_messages)
    WHERE NOT EXISTS (SELECT 1 FROM coding_tasks t WHERE t.task_id=id)
    """

    with {:ok, rows} <- DB.query_all(conn, gone, []),
         {:ok, _told} <- each(rows, fn [id, now] -> orphaned(conn, id, now) end),
         do: :ok
  end

  defp orphaned(conn, id, now) do
    with {:ok, rows} <- DB.query_all(conn, @owed, [id]),
         [title, agent] = rows |> Enum.at(0, [nil, nil]) |> Enum.take(-2),
         :ok <- left(conn, %{from_task: id, title: title, agent: agent}, rows, now),
         do: {:ok, id}
  end

  @doc """
  The turns that are over and still have a message to read or to answer, each as
  `settled/3` takes it: an engine from before messages settled them.
  """
  @spec unsettled(term()) :: {:ok, [map()]} | {:error, term()}
  def unsettled(conn) do
    sql = """
    SELECT DISTINCT m.read_turn,m.to_task,COALESCE((
      SELECT r.request_id FROM coding_requests r WHERE r.turn_id=m.read_turn),'')
    FROM coding_messages m WHERE (m.state='reading' OR (m.state='read' AND m.reply=1))
      AND NOT EXISTS (
        SELECT 1 FROM coding_turns v WHERE v.turn_id=m.read_turn AND v.ended_at IS NULL)
    """

    with {:ok, rows} <- DB.query_all(conn, sql, []),
         do:
           {:ok,
            for([turn, task, id] <- rows, do: %{turn_id: turn, task_id: task, request_id: id})}
  end

  @doc """
  Remove session `id` with `remove`, which runs inside the caller's
  transaction. The messages it sent go with it, and so do those sent to it,
  whose senders are told that nothing comes.
  """
  @spec removing(term(), String.t(), (-> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def removing(conn, id, remove) when is_binary(id) and is_function(remove, 0) do
    gone = """
    SELECT t.title,h.vendor,t.project_id,unixepoch() FROM coding_tasks t
    JOIN coding_threads h ON h.thread_id=t.primary_thread WHERE t.task_id=?
    """

    with {:ok, rows} <- DB.query_all(conn, @owed, [id]),
         {:ok, [[title, agent, project, now]]} <- DB.query_all(conn, gone, [id]),
         {:ok, removed} <- remove.(),
         from = %{from_task: id, title: title, agent: agent, project_id: project},
         :ok <- left(conn, from, rows, now) do
      {:ok, removed}
    else
      {:ok, []} -> remove.()
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Run `change`, which can give session `id` another title, and record a row
  change of each session that waits for it by that name.
  """
  @spec naming(term(), String.t(), (-> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def naming(conn, id, change) when is_binary(id) and is_function(change, 0) do
    sql = """
    SELECT DISTINCT m.from_task,t.title FROM coding_messages m
    JOIN coding_tasks t ON t.task_id=m.to_task WHERE m.to_task=? AND #{@awaited}
    """

    with {:ok, before} <- DB.query_all(conn, sql, [id]),
         {:ok, result} <- change.(),
         {:ok, left} <- renamed(conn, sql, id, before),
         {:ok, _} <- Pages.touch(conn, for([from, _] <- left -- before, do: from)),
         do: {:ok, result}
  end

  defp renamed(_conn, _sql, _id, []), do: {:ok, []}
  defp renamed(conn, sql, id, _before), do: DB.query_all(conn, sql, [id])

  # --- sending --------------------------------------------------------------------

  defp send_message(conn, s, from, %{to: to, text: text, reply: reply} = ask, now)
       when is_binary(to) and is_binary(text) and is_boolean(reply) do
    with {:ok, sender} <- sender(conn, s, from),
         :ok <- worded(text),
         {:ok, whom} <- addressed(conn, s, from, ask, now) do
      case whom do
        {:asked, asked} -> reply(conn, sender, asked, text, now)
        {:session, target} -> tell(conn, from, {sender, target}, ask, now)
      end
    end
  end

  defp send_message(_conn, _s, _from, _ask, _now), do: {:error, :invalid_message}

  # A turn that took in a message at work answers it by what it tells that
  # session without asking anything back. Who asked is looked for before any
  # bound or refusal: the turn's final reply would reach that session whatever
  # it is at, so its answer does.
  defp addressed(conn, s, from, %{to: to, reply: reply}, now) do
    with {:ok, nil} <- asked(conn, from.turn_id, to, reply),
         {:ok, target} <- target(conn, s, from.task_id, to, now),
         do: {:ok, {:session, target}}
  end

  # The oldest message that turn `turn` read at work and has yet to answer, of
  # the one session `by` names by its ID or its title. The message that started
  # the turn is not among them: its answer is the turn's final reply, and what
  # goes before can be a word of how far it is.
  defp asked(_conn, _turn, _by, true), do: {:ok, nil}

  defp asked(conn, turn, by, false) do
    sql = """
    SELECT m.message_id,m.depth,m.binding,t.task_id,t.title,h.vendor FROM coding_messages m
    JOIN coding_tasks t ON t.task_id=m.from_task JOIN coding_threads h ON h.thread_id=t.primary_thread
    WHERE m.read_turn=?1 AND (t.task_id=?2 OR t.title=?2)
      AND m.state='read' AND m.kind='message' AND m.reply=1 AND NOT EXISTS (
        SELECT 1 FROM coding_requests r WHERE r.turn_id=?1 AND r.request_id=m.message_id)
    ORDER BY m.rowid
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [turn, by]), do: {:ok, sole(rows)}
  end

  # Of several that asked under one title none is meant. One answer is for one
  # message, so how many more of that session's wait for theirs goes with it.
  defp sole([[id, depth, binding, task, title, agent] | more]) do
    asked = %{message_id: id, depth: depth, binding: binding, unanswered: length(more)}
    target = %{task_id: task, title: title, agent: agent}
    if Enum.all?(more, &(Enum.at(&1, 3) == task)), do: {:asked, Map.put(asked, :target, target)}
  end

  defp sole([]), do: nil

  defp reply(conn, sender, asked, text, now) do
    done = """
    UPDATE coding_messages SET state='answered',closed_at=?
    WHERE message_id=? AND state='read' RETURNING #{@point}
    """

    fields = %{to_task: asked.target.task_id, answers: asked.message_id, depth: asked.depth + 1}
    fields = Map.merge(fields, %{kind: "answer", binding: asked.binding, text: text})

    with {:ok, answered} <- one(conn, done, [now, asked.message_id], now),
         {:ok, point} <- write(conn, Map.merge(sender, fields), now),
         :ok <- counted(conn, sender),
         {:ok, _} <- Pages.touch(conn, [asked.target.task_id]) do
      told = Map.take(asked, [:target, :unanswered])
      {:ok, sent(point, [answered, point], Map.put(told, :answered, true))}
    end
  end

  defp tell(conn, from, {sender, target}, %{text: text, reply: reply}, now) do
    with :ok <- in_a_row(sender.depth),
         :ok <- room(conn, from.turn_id, target.task_id),
         {:ok, binding} <- Jason.encode(from.binding),
         {:ok, standing} <- standing(conn, target),
         message =
           Map.merge(sender, %{
             to_task: target.task_id,
             to_title: target.title,
             to_agent: target.agent,
             kind: "message",
             reply: reply,
             depth: sender.depth + 1,
             binding: binding,
             text: text
           }),
         {:ok, point} <- write(conn, message, now),
         :ok <- counted(conn, sender),
         {:ok, _} <- Pages.touch(conn, if(reply, do: [from.task_id], else: [])) do
      told = %{target: Map.take(target, ~w(task_id title agent)a), standing: standing}
      {:ok, sent(point, [point], Map.put(told, :answered, false))}
    end
  end

  defp sent(point, points, fields),
    do: Map.merge(%{message_id: point.message_id, depth: point.depth, points: points}, fields)

  # Only the turn that runs now sends: a call that comes as it stops or after
  # its end is no one's.
  defp sender(conn, s, %{task_id: task, turn_id: turn}) do
    sql = """
    SELECT t.title,h.vendor,t.project_id,v.depth FROM coding_turns v
    JOIN coding_tasks t ON t.task_id=v.task_id JOIN coding_threads h ON h.thread_id=t.primary_thread
    WHERE v.turn_id=? AND v.task_id=? AND t.home=? AND t.owner=?
      AND v.status IN ('running','needs_input') AND v.ended_at IS NULL
    """

    case DB.query_all(conn, sql, [turn, task, s.home, s.owner]) do
      {:ok, [[title, agent, project, depth]]} ->
        from = %{from_task: task, from_turn: turn, title: title, agent: agent}
        {:ok, Map.merge(from, %{home: s.home, owner: s.owner, project_id: project, depth: depth})}

      {:ok, []} ->
        {:error, :turn_over}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp worded(text) do
    cond do
      byte_size(text) > @text_bytes -> {:error, :message_too_long}
      String.trim(text) == "" -> {:error, :empty_message}
      true -> :ok
    end
  end

  # Each one its turn sends counts as each one it reads does, so that a session
  # at work, which reads at once, cannot be written to without end.
  defp counted(conn, %{from_turn: turn}),
    do: DB.execute(conn, "UPDATE coding_turns SET depth=depth+1 WHERE turn_id=?", [turn])

  defp in_a_row(depth) when depth >= @in_a_row, do: {:error, :exchange_limit}
  defp in_a_row(_depth), do: :ok

  defp room(conn, turn, to) do
    sql = """
    SELECT COUNT(*) FILTER (WHERE to_task=?1),
      COUNT(*) FILTER (WHERE from_turn=?2 AND state='waiting')
    FROM coding_messages WHERE state IN ('waiting','reading')
    """

    case DB.query_all(conn, sql, [to, turn]) do
      {:ok, [[_waiting, sent]]} when sent >= @of_one -> {:error, :too_many_from_turn}
      {:ok, [[waiting, _sent]]} when waiting >= @for_one -> {:error, :too_many_waiting}
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # A session is named by its ID, or by a title only one of them has. Several
  # are named with their IDs; one that no message can reach answers for itself
  # only when no other has the title. One that is a run's answers as none.
  defp target(conn, s, own, name, now) do
    sql = """
    SELECT t.task_id FROM coding_tasks t JOIN coding_threads h ON h.thread_id=t.primary_thread
    WHERE t.home=?1 AND t.owner=?2 AND (t.task_id=?3 OR t.title=?3) AND NOT #{OneShot.its_session()}
    ORDER BY t.task_id=?3 DESC,t.updated_at DESC,t.task_id
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [s.home, s.owner, name]) do
      case List.flatten(rows) do
        [] -> {:error, :unknown_session}
        [^name | _] -> found(conn, s, own, name, now)
        ids -> titled(conn, s, own, ids, now)
      end
    end
  end

  defp titled(conn, s, own, ids, now) do
    looked = for id <- Enum.take(ids, 2 * @several), do: found(conn, s, own, id, now)

    case for {:ok, target} <- looked, do: target do
      [target] ->
        {:ok, target}

      [] ->
        Enum.find(looked, hd(looked), &(&1 != {:error, :own_session}))

      several ->
        keys = ~w(task_id title agent project_id folder_name updated_at)a
        {:error, {:several, several |> Enum.take(@several) |> Enum.map(&Map.take(&1, keys))}}
    end
  end

  defp found(_conn, _s, own, own, _now), do: {:error, :own_session}

  defp found(conn, s, _own, id, now) do
    with {:ok, [[0]]} <-
           DB.query_all(conn, "SELECT archived FROM coding_tasks WHERE task_id=?", [id]),
         {:ok, task} <- Pages.details(conn, s, id, now) do
      cond do
        elsewhere?(task) -> {:error, {:open_elsewhere, task.agent}}
        Pages.hold(task) == :hold_unknown -> {:error, :hold_unknown}
        true -> {:ok, task}
      end
    else
      {:ok, _archived} -> {:error, :archived}
      {:error, :access_required} -> {:error, :folder_not_approved}
      {:error, reason} -> {:error, reason}
    end
  end

  # An app that sits at its own prompt in the session holds it too: the
  # session is open there, and its owner may type at any time.
  defp elsewhere?(task), do: task.holder == "external" or task.activity == "open_elsewhere"

  # --- what a session is at -------------------------------------------------------

  # Whether a message can be handed over now: a running turn takes it, an idle
  # session's next turn starts with it, and any other waits, for the reason
  # named.
  defp standing(conn, task) do
    case stopped?(conn, task.task_id, nil) do
      {:ok, true} -> {:ok, {:waits, "owner_stop"}}
      {:ok, false} -> at(conn, task)
      {:error, reason} -> {:error, reason}
    end
  end

  defp at(_conn, %{status: "running", active_turn_id: turn}) when is_binary(turn),
    do: {:ok, :running}

  # The turn that waits is one in the owner's terminal, which takes no message.
  defp at(_conn, %{status: "needs_input", terminal_cards: true}),
    do: {:ok, {:waits, "external_writer"}}

  defp at(_conn, %{status: "needs_input", active_turn_id: turn}) when is_binary(turn),
    do: {:ok, {:waits, "needs_input"}}

  defp at(_conn, %{active_turn_id: turn}) when is_binary(turn),
    do: {:ok, {:waits, "turn_active"}}

  defp at(_conn, task),
    do: {:ok, if(elsewhere?(task), do: {:waits, "external_writer"}, else: :idle)}

  # The oldest message that can go to session `to` now, or nil: none can, or
  # one is being handed over. One that has waited too long goes before all
  # others, so that its sender is told whatever waits ahead of it.
  defp next(conn, to, now) do
    sql = """
    SELECT m.message_id,m.text,m.kind,m.reply,m.depth,m.binding,m.from_task,m.title,m.agent,
      m.project_id,m.home,m.owner,m.created_at,t.archived FROM coding_messages m
    JOIN coding_tasks t ON t.task_id=m.to_task
    WHERE m.to_task=?1 AND #{@ready} AND NOT EXISTS (
      SELECT 1 FROM coding_messages r WHERE r.to_task=?1 AND r.state='reading')
    ORDER BY m.kind='message' AND m.created_at<=?2 DESC,m.rowid LIMIT 1
    """

    case DB.query_all(conn, sql, [to, now - @waits_s]) do
      {:ok, []} -> {:ok, nil}
      {:ok, [row]} -> handing(conn, to, row, now)
      {:error, reason} -> {:error, reason}
    end
  end

  defp handing(conn, to, row, now) do
    [id, text, kind, reply, depth, binding, from, title, agent, project | rest] = row
    [home, owner, at, archived] = rest

    with {:ok, binding} <- Jason.decode(binding),
         {:ok, standing} <- stands(conn, %{home: home, owner: owner}, to, now) do
      {:ok,
       %{
         message_id: id,
         text: text,
         kind: kind,
         reply: reply == 1,
         depth: depth,
         binding: binding,
         home: home,
         owner: owner,
         sender: %{task_id: from, title: title, agent: agent, project_id: project},
         expired: kind == "message" and now - at >= @waits_s,
         archived: archived == 1,
         standing: standing
       }}
    end
  end

  # A session whose lookup is refused, such as one whose folder is no longer
  # approved, stands refused: its message is not lost to that answer.
  defp stands(conn, s, id, now) do
    case Pages.details(conn, s, id, now) do
      {:ok, task} -> standing(conn, task)
      {:error, reason} when is_atom(reason) -> {:ok, {:refused, reason}}
      {:error, reason} -> {:error, reason}
    end
  end

  # --- reading --------------------------------------------------------------------

  defp running(conn, turn) do
    sql = "SELECT 1 FROM coding_turns WHERE turn_id=? AND status='running' AND ended_at IS NULL"

    case DB.query_all(conn, sql, [turn]) do
      {:ok, [_]} -> {:ok, turn}
      {:ok, []} -> {:error, :turn_over}
      {:error, reason} -> {:error, reason}
    end
  end

  defp hand(conn, id, turn) do
    sql =
      "UPDATE coding_messages SET state='reading',read_turn=? WHERE message_id=? AND state='waiting'"

    case DB.execute_changes(conn, sql, [turn, id]) do
      {:ok, 1} -> {:ok, :handed}
      {:ok, 0} -> {:error, :message_closed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read(conn, id, turn, now) do
    sql = """
    UPDATE coding_messages SET state='read',text=NULL,refusal=NULL,read_at=?,
      closed_at=CASE WHEN reply=1 THEN NULL ELSE ?1 END
    WHERE message_id=? AND read_turn=? AND state='reading' RETURNING #{@point}
    """

    deeper = "UPDATE coding_turns SET depth=MAX(depth,?) WHERE turn_id=?"

    with {:ok, point} <- one(conn, sql, [now, id, turn], now),
         :ok <- DB.execute(conn, deeper, [point.depth, turn]),
         do: {:ok, point}
  end

  # --- answering ------------------------------------------------------------------

  # A write that failed for its caller can have been made all the same.
  defp read_late(conn, r, now) do
    ids = Map.keys(r[:answers] || %{})

    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, points} ->
      case read(conn, id, r.turn_id, now) do
        {:ok, point} -> {:cont, {:ok, [point | points]}}
        {:error, :message_closed} -> {:cont, {:ok, points}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp unread(conn, r, result, now) do
    again = """
    UPDATE coding_messages SET state='waiting',read_turn=NULL,refusal='turn_ended',
      message_id=CASE message_id WHEN ?2 THEN ?3 ELSE message_id END
    WHERE read_turn=?1 AND state='reading' AND (message_id!=?2 OR ?4 IS 'engine_stopped' OR
      EXISTS (SELECT 1 FROM coding_turns WHERE turn_id=?1 AND stopped=1)) RETURNING #{@point}
    """

    # What is left is the turn's own first words.
    own = "read_turn=? AND state='reading'"

    later = """
    UPDATE coding_messages SET state='waiting',read_turn=NULL,refusal='turn_ended',message_id=?,
      after_seq=(SELECT seq FROM coding_turns WHERE turn_id=coding_messages.read_turn)
    WHERE #{own} AND kind!='message' RETURNING #{@point}
    """

    given = [r.turn_id, r.request_id, Protocol.id(), r[:failure]]

    with {:ok, waiting} <- DB.query_all(conn, again, given),
         {:ok, resting} <- DB.query_all(conn, later, [Protocol.id(), r.turn_id]),
         {:ok, rows} <- close(conn, own, [r.turn_id], "turn_ended", now),
         {:ok, returned} <- returned(conn, rows, &ending(result, {r[:failure], &1}), now),
         do: {:ok, points(waiting ++ resting, now) ++ returned}
  end

  # The messages turn `turn` read that want an answer, by their senders, the
  # last read of each sender's last.
  defp awaited(conn, turn) do
    sql = """
    SELECT from_task,message_id,depth,binding FROM coding_messages
    WHERE read_turn=? AND state='read' AND kind='message' AND reply=1 ORDER BY rowid
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [turn]), do: {:ok, Enum.group_by(rows, &hd/1)}
  end

  defp answered(_conn, _r, _result, senders, _now) when senders == %{}, do: {:ok, []}

  defp answered(conn, r, result, senders, now) do
    done = """
    UPDATE coding_messages SET state='answered',closed_at=?
    WHERE read_turn=? AND state='read' AND kind='message' AND reply=1 RETURNING #{@point}
    """

    with {:ok, rows} <- DB.query_all(conn, done, [now, r.turn_id]),
         {:ok, from} <- answerer(conn, r),
         {:ok, written} <- each(senders, &answer(conn, from, &1, {r, result, now})),
         {:ok, _} <- Pages.touch(conn, Map.keys(senders)),
         do: {:ok, points(rows, now) ++ written}
  end

  # One message for all a session wrote, so it holds what was said since the
  # first of them.
  defp answer(conn, from, {to, [[_to, first | _] | _] = rows}, {r, result, now}) do
    [_to, id, _depth, binding] = List.last(rows)
    depth = rows |> Enum.map(&Enum.at(&1, 2)) |> Enum.max()
    {kind, text} = outcome(result, {r[:failure], from.agent}, (r[:answers] || %{})[first] || [])
    fields = %{to_task: to, answers: id, depth: depth + 1, binding: binding}
    write(conn, from |> Map.merge(fields) |> Map.merge(%{kind: kind, text: text}), now)
  end

  defp answerer(conn, r) do
    sql = """
    SELECT t.home,t.owner,t.title,h.vendor,t.project_id FROM coding_tasks t
    JOIN coding_threads h ON h.thread_id=t.primary_thread WHERE t.task_id=?
    """

    with {:ok, [[home, owner, title, agent, project]]} <- DB.query_all(conn, sql, [r.task_id]) do
      from = %{home: home, owner: owner, from_task: r.task_id, from_turn: r.turn_id}
      {:ok, Map.merge(from, %{title: title, agent: agent, project_id: project})}
    else
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp outcome("completed", why, said) do
    case Enum.reject(said, &(String.trim(&1) == "")) do
      [] -> {"notice", ending("completed", why)}
      replies -> {"answer", joined(replies)}
    end
  end

  defp outcome(result, why, _said), do: {"notice", ending(result, why)}

  # What came of a turn, for the agent that waits for its answer: `why` is the turn's
  # failure, and the harness it was of.
  defp ending("completed", _why), do: "That turn ended without a final answer."

  defp ending("interrupted", {"owner_stop", _agent}),
    do: "The person stopped that turn, so no answer comes."

  defp ending("interrupted", why), do: told("That turn was stopped, so no answer comes.", why)
  defp ending("failed", why), do: told("That turn failed, so no answer comes.", why)

  defp ending(_unknown, why),
    do: told("What came of that turn is not known, so no answer comes.", why)

  defp told(sentence, {nil, _agent}), do: sentence

  defp told(sentence, {failure, agent}),
    do: "#{sentence} #{failure |> Protocol.failure() |> Protocol.failure_message(agent)}"

  # Several replies share the room one has, so that none of them is lost to a
  # longer one.
  defp joined(replies) do
    whole = Enum.join(replies, @between)
    room = div(@text_bytes, length(replies)) - byte_size(@between)

    if byte_size(whole) <= @text_bytes,
      do: whole,
      else: Enum.map_join(replies, @between, &cut(&1, room))
  end

  defp cut(text, room) when byte_size(text) <= room, do: text
  defp cut(text, room), do: whole(binary_part(text, 0, room - byte_size(@cut))) <> @cut

  # The characters of a text cut in its bytes: the last one may be a part.
  defp whole(bytes) do
    case :unicode.characters_to_binary(bytes) do
      whole when is_binary(whole) -> whole
      {_kind, whole, _rest} -> whole
    end
  end

  # --- returning ------------------------------------------------------------------

  defp refused(conn, id, reason) do
    sql = """
    UPDATE coding_messages SET refusal=?1 WHERE message_id=?2 AND state='waiting'
      AND refusal IS NOT ?1
    """

    DB.execute(conn, sql, [reason, id])
  end

  # A row closed and its text gone, as every closing writes it.
  defp close(conn, where, args, code, now) do
    sql = """
    UPDATE coding_messages SET state='returned',text=NULL,refusal=?,closed_at=?
    WHERE #{where} RETURNING #{@point},binding,reply
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [code, now | args]), do: {:ok, rows}
  end

  # Fermix's own notice to the sender of each message that came back, with `why` as
  # the harness it was sent to has it. An answer or a notice for an archived session
  # ends here: no one waits for it.
  defp returned(conn, rows, why, now) do
    messages = Enum.filter(rows, &(Enum.at(&1, 3) == "message"))

    with {:ok, notices} <- each(messages, &unread_notice(conn, &1, why, now)),
         {:ok, _} <- Pages.touch(conn, askers(rows)),
         do: {:ok, points(rows, now) ++ notices}
  end

  defp unread_notice(conn, [id, sender, target, _kind, depth, _state, _at, binding | _], why, now) do
    with {:ok, from} <- answerer(conn, %{task_id: target, turn_id: nil}) do
      text = "Your message was not read. #{why.(from.agent)}"
      fields = %{to_task: sender, answers: id, depth: depth + 1, binding: binding}
      write(conn, Map.merge(from, Map.merge(fields, %{kind: "notice", text: text})), now)
    end
  end

  # No row of a forgotten session stays, and each session it leaves without a
  # word gets one notice.
  defp left(conn, %{from_task: id} = from, rows, now) do
    sql = "DELETE FROM coding_messages WHERE from_task=?1 OR to_task=?1"
    with :ok <- DB.execute(conn, sql, [id]), do: bereaved(conn, from, rows, now)
  end

  defp bereaved(conn, from, rows, now) do
    text = "This session was forgotten on this computer, so nothing more comes of your message."

    owed =
      for [sender, to, id, depth, binding, home, owner | _name] <- rows, into: %{} do
        other = if sender == from.from_task, do: to, else: sender
        {other, %{answers: id, depth: depth + 1, binding: binding, home: home, owner: owner}}
      end

    notice = fn {to, fields} ->
      told = Map.merge(from, %{kind: "notice", text: text, to_task: to})
      write(conn, Map.merge(fields, told), now)
    end

    with {:ok, _points} <- each(owed, notice),
         {:ok, _} <- Pages.touch(conn, Map.keys(owed)),
         do: :ok
  end

  # --- rows -----------------------------------------------------------------------

  defp write(conn, m, now) do
    sql = """
    INSERT INTO coding_messages(message_id,home,owner,from_task,from_turn,title,agent,project_id,
      to_task,to_title,to_agent,kind,reply,answers,depth,binding,text,state,created_at)
    VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,'waiting',?) RETURNING #{@point}
    """

    params = [
      Protocol.id(),
      m.home,
      m.owner,
      m.from_task,
      m[:from_turn],
      m.title,
      m.agent,
      m[:project_id],
      m.to_task,
      m[:to_title],
      m[:to_agent],
      m.kind,
      if(m[:reply], do: 1, else: 0),
      m[:answers],
      m.depth,
      m.binding,
      m.text,
      now
    ]

    prune = "DELETE FROM coding_messages WHERE closed_at<?"

    with :ok <- DB.execute(conn, prune, [now - @kept_s]), do: one(conn, sql, params, now)
  end

  defp one(conn, sql, params, now) do
    case DB.query_all(conn, sql, params) do
      {:ok, [row]} -> {:ok, point(row, now)}
      {:ok, []} -> {:error, :message_closed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp each(items, write) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, done} ->
      case write.(item) do
        {:ok, point} -> {:cont, {:ok, [point | done]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> then(fn result -> with {:ok, done} <- result, do: {:ok, Enum.reverse(done)} end)
  end

  defp points(rows, now), do: Enum.map(rows, &point(&1, now))

  defp point([id, from, to, kind, depth, state, at | _], now) do
    %{
      message_id: id,
      from_task: from,
      to_task: to,
      kind: kind,
      depth: depth,
      state: state,
      waited_ms: max(now - at, 0) * 1000
    }
  end

  # The senders of closed messages that wanted an answer.
  defp askers(rows) do
    for [_id, from, _to, "message", _depth, _state, _at, _binding, 1] <- rows,
        uniq: true,
        do: from
  end
end
