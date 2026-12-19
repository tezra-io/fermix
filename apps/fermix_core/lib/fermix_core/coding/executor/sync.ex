defmodule FermixCore.Coding.Executor.Sync do
  @moduledoc """
  Exchange one bounded executor page with its primary. The acknowledgement
  is private to the authenticated computer link and follows the last home
  commit. Neither phone nor desktop can advance this cursor.
  """
  require Logger

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Coding.Home.Stops
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Journal
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo

  @fields ~w(home owner kind task_id turn_id subject revision outcome seq event_id)a
  # How long a standing watch waits for a signal, and how many more that
  # queued behind the first it drains into the same answer.
  @wait_ms 20_000
  @drained 32
  @spec valid?(map()) :: boolean()
  def valid?(
        %{
          "type" => "coding_watch",
          "executor_id" => id,
          "binding_revision" => rev,
          "check" => kind,
          "subject" => subject,
          "task_id" => task
        } = m
      )
      when map_size(m) in 6..7 do
    is_binary(id) and rev in 1..9_007_199_254_740_991 and is_binary(task) and
      byte_size(task) in 1..128 and
      is_binary(subject) and byte_size(subject) in 1..128 and
      valid_check?(kind, subject, m)
  end

  def valid?(%{"type" => "coding_watch", "executor_id" => id, "binding_revision" => rev} = m)
      when is_binary(id) and is_integer(rev) and rev > 0,
      do: valid_watch?(Map.drop(m, ~w(type executor_id binding_revision)))

  def valid?(_), do: false

  defp valid_watch?(m) when map_size(m) == 0, do: true
  defp valid_watch?(%{"after_seq" => seq} = m) when map_size(m) == 1, do: seq?(seq)

  defp valid_watch?(%{"after_seq" => seq, "index_rev" => rev} = m) when map_size(m) == 2,
    do: seq?(seq) and seq?(rev)

  defp valid_watch?(%{"event_id" => id, "through" => through} = m) when map_size(m) == 2,
    do: is_binary(id) and is_integer(through) and through > 0

  defp valid_watch?(_), do: false

  defp seq?(n), do: n in 0..9_007_199_254_740_991

  defp valid_check?("request", _, m), do: map_size(m) == 6

  defp valid_check?("login", subject, %{"turn_id" => turn})
       when subject in ~w(login.claude login.codex),
       do: is_binary(turn) and byte_size(turn) in 1..128

  defp valid_check?(_, _, _), do: false

  @spec watch(map(), map()) :: {:ok, map()} | {:error, term()}
  def watch(s, %{"check" => "request", "task_id" => id, "subject" => decision}) do
    case Live.question(s, id, decision) do
      {:ok, _} ->
        {:ok, %{"active" => true}}

      {:error, why} when why in [:inactive, :already_resolved, :expired_decision] ->
        {:ok, %{"active" => false}}

      {:error, why} ->
        {:error, why}
    end
  end

  def watch(s, %{
        "check" => "login",
        "task_id" => task,
        "turn_id" => turn,
        "subject" => "login." <> vendor
      })
      when vendor in ~w(codex claude) do
    with {:ok, active} <-
           MachineStore.operation({:login_active, s, vendor, task, turn}, server: s.store),
         do: {:ok, %{"active" => active}}
  end

  def watch(s, %{"through" => seq, "event_id" => id}) do
    with {:ok, :acknowledged} <- journal(s, {:through, s.home, seq, id}),
         do: {:ok, %{through: seq}}
  end

  def watch(s, %{"after_seq" => cursor} = req) when is_integer(cursor) and cursor >= 0 do
    registry = Keyword.get(s.opts, :registry, FermixCore.Coding.Registry)
    topic = {:index, s.home, s.owner}

    with {:ok, _} <- Registry.register(registry, topic, :watch) do
      try do
        page_or_wait(s, cursor, req["index_rev"])
      after
        Registry.unregister(registry, topic)
      end
    end
  end

  def watch(s, %{"type" => "coding_watch"}) do
    with {:ok, events} <- journal(s, {:pending, s.home}),
         do: {:ok, %{events: events, signals: []}}
  end

  # This is the isolated M97 invocation process, never an owner or
  # GenServer. Register before reading the journal and the list's revision
  # to cover the gap: a list change since the home's last answer (`seen`)
  # is answered at once, and the revision read here, before any wait, goes
  # back, so a change whose signal comes after this answer is the next's.
  defp page_or_wait(s, cursor, seen) do
    with {:ok, rev} <- index_rev(s) do
      case journal(s, {:pending, s.home}) do
        {:ok, []} when rev != seen ->
          answer(s, [%{kind: "index"}], rev)

        {:ok, []} ->
          wait_answer(s, cursor, rev)

        {:ok, [%{seq: first} | _] = events} when first <= cursor + 1 ->
          {:ok, %{events: events, signals: [], index_rev: rev}}

        {:ok, _} ->
          {:error, :change_gap}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp wait_answer(s, cursor, rev) do
    if watch = s.opts[:watching], do: watch.(cursor)
    answer(s, signals(s.executor_id), rev)
  end

  defp answer(s, signals, rev) do
    with {:ok, events} <- journal(s, {:pending, s.home}),
         do: {:ok, %{events: events, signals: signals, index_rev: rev}}
  end

  defp index_rev(s), do: MachineStore.operation({:catalog, :index_revision}, server: s.store)

  # The first signal, then every one already queued behind it, once each:
  # the list once, a turn's words in order, a session's latest positions.
  defp signals(id) do
    case next_signal(id, @wait_ms) do
      nil -> []
      first -> drain(id, [first], @drained)
    end
  end

  defp drain(id, seen, left) when left > 0 do
    case next_signal(id, 0) do
      nil -> coalesce(seen)
      signal -> drain(id, [signal | seen], left - 1)
    end
  end

  defp drain(_id, seen, 0), do: coalesce(seen)

  defp coalesce(newest_first) do
    newest_first
    |> Enum.reverse()
    |> Enum.reduce([], &merge_signal/2)
    |> Enum.reverse()
  end

  defp merge_signal(%{kind: "progress", task: task} = signal, acc) do
    case Enum.split_with(acc, &match?(%{kind: "progress", task: ^task}, &1)) do
      {[], _} -> [signal | acc]
      {[old], rest} -> [%{old | positions: Map.merge(old.positions, signal.positions)} | rest]
    end
  end

  defp merge_signal(%{kind: "tail", task: task, stream: stream, seq: _} = signal, acc) do
    case Enum.split_with(acc, &match?(%{kind: "tail", task: ^task, stream: ^stream, seq: _}, &1)) do
      {[], _} -> [signal | acc]
      {[_old], rest} -> [signal | rest]
    end
  end

  defp merge_signal(signal, acc), do: if(signal in acc, do: acc, else: [signal | acc])

  defp next_signal(id, timeout) do
    receive do
      {:coding_index, ^id} ->
        %{kind: "index"}

      {:coding_activity, ^id, task, status} ->
        %{kind: "activity", task: task, status: status}

      {:coding_feed, ^id, task, positions} ->
        %{kind: "progress", task: task, positions: positions}

      {:coding_tail, ^id, task, stream, :ended} ->
        %{kind: "tail", task: task, stream: stream, status: "tail_ended"}

      {:coding_tail, ^id, task, stream, seq} ->
        %{kind: "tail", task: task, stream: stream, seq: seq}
    after
      timeout -> nil
    end
  end

  defp journal(s, op), do: MachineStore.operation({:journal, op}, server: s.store)

  @spec actionable(map(), map()) :: {:ok, boolean()} | {:error, term()}
  def actionable(%{peer: %{connected: false}}, %{kind: kind}) when kind in ~w(request login),
    do: {:error, :executor_offline}

  def actionable(s, %{kind: kind} = notice) when kind in ~w(request login) do
    fields = %{"check" => kind, "subject" => notice.subject, "task_id" => notice.task_id}

    fields = if kind == "login", do: Map.put(fields, "turn_id", notice.turn_id), else: fields

    with {:ok, %{"active" => answer}} when is_boolean(answer) <-
           Route.call(s, Map.merge(message(s), fields)) do
      {:ok, answer}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_reply}
    end
  end

  def actionable(_, %{kind: kind}) when kind in ~w(completed failed interrupted unknown),
    do: {:ok, true}

  @doc """
  One standing watch on a linked computer. `seen` is the list revision the
  last answer carried, nil for none; the answer's comes back to be passed
  to the next watch.
  """
  @spec follow(map(), non_neg_integer() | nil) ::
          {:ok, non_neg_integer(), non_neg_integer()} | {:error, term()}
  def follow(%{peer: _, repo: repo} = s, seen) when is_nil(seen) or is_integer(seen) do
    with {:ok, cursor} <- Repo.coding({:sync_cursor, s}, server: repo),
         req = Map.put(message(s), "after_seq", cursor),
         req = if(seen, do: Map.put(req, "index_rev", seen), else: req),
         {:ok, n, %{"index_rev" => rev}} when is_integer(rev) <- exchange(s, req) do
      {:ok, n, rev}
    else
      {:ok, _, _} -> {:error, :invalid_change}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec pull(map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def pull(%{peer: _} = s), do: with({:ok, n, _} <- exchange(s, message(s)), do: {:ok, n})
  def pull(%{repo: repo} = s), do: Journal.flush(s, server: repo)

  defp message(s),
    do: %{
      "type" => "coding_watch",
      "executor_id" => s.executor_id,
      "binding_revision" => s.binding_revision
    }

  # Queued Stops go first, and the journal is pulled whatever they answer:
  # a Stop the computer does not answer stays queued for the next exchange
  # and never holds back that computer's outcomes and notices.
  defp exchange(s, req) do
    :ok = stops(s)

    with {:ok, %{"events" => events, "signals" => signals} = reply}
         when is_list(events) and length(events) <= 100 and is_list(signals) and
                length(signals) <= @drained + 1 <- Route.call(s, req),
         true <- authorized?(s),
         :ok <- commit(s, events),
         :ok <- ack(s, message(s), List.last(events)) do
      Enum.each(signals, &relay(s, &1))
      {:ok, length(events), reply}
    else
      false -> {:error, :not_authorized}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_change}
    end
  end

  defp stops(s) do
    case Stops.drain(s) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "coding: a queued Stop for #{s.executor_id} is not delivered yet: #{inspect(reason)}"
        )
    end
  end

  defp authorized?(%{authorized?: check}), do: check.()
  defp authorized?(s), do: Repo.coding({:device, s}, server: s.repo) == {:ok, true}

  defp relay(s, %{"kind" => "progress", "task" => task, "positions" => positions})
       when is_binary(task) and is_map(positions) do
    counters =
      for k <- [:phone, :desktop],
          v = positions[Atom.to_string(k)],
          v in 1..9_007_199_254_740_991,
          into: %{},
          do: {k, v}

    Activity.progress(s, %{task_id: task}, counters)
  end

  # A tail is one connection's: where it stands, and its end, which asks
  # that connection to open the session again, reach only it.
  defp relay(s, %{"kind" => "tail", "task" => task, "stream" => stream} = signal)
       when is_binary(task) and is_binary(stream) and byte_size(stream) in 1..128 do
    case signal do
      %{"seq" => seq} when seq in 1..9_007_199_254_740_991 -> Activity.tail(s, task, stream, seq)
      %{"status" => "tail_ended"} -> Activity.tail(s, task, stream, :ended)
      _ -> :quiet
    end
  end

  # A turn's words.
  @relayed ~w(running resolved needs_input stopping completed interrupted failed unknown)

  defp relay(s, %{"kind" => "activity", "task" => task, "status" => status})
       when is_binary(task) and status in @relayed do
    Activity.announce(s, {:coding_activity, s.executor_id, task, status})
  end

  defp relay(s, %{"kind" => "index"}), do: Activity.announce(s, {:coding_index, s.executor_id})
  defp relay(_, _), do: :quiet

  defp commit(s, events) do
    Enum.reduce_while(events, :ok, fn e, :ok ->
      case apply_event(s, e) do
        {:ok, value} when value in [:accepted, :duplicate] -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp apply_event(s, e) when is_map(e) do
    change = Map.new(@fields, &{&1, e[Atom.to_string(&1)]})
    digest = Protocol.digest(Map.drop(change, [:seq, :event_id]))

    if change.home == s.home and change.owner == s.owner and change.event_id == digest and
         valid_event?(change),
       do: Repo.coding({:change, s.executor_id, change}, server: s.repo),
       else: {:error, :invalid_change}
  end

  defp apply_event(_, _), do: {:error, :invalid_change}

  defp valid_event?(e) do
    e.seq in 1..9_007_199_254_740_991 and e.revision in 1..9_007_199_254_740_991 and
      e.kind in ~w(request resolved result forgotten login login_cleared) and
      (e.kind == "forgotten" or is_binary(e.turn_id)) and
      Enum.all?([e.task_id, e.subject], &is_binary/1)
  end

  defp ack(_, _, nil), do: :ok

  defp ack(s, m, %{"seq" => seq, "event_id" => id}) do
    with {:ok, %{"through" => ^seq}} <-
           Route.call(s, Map.merge(m, %{"through" => seq, "event_id" => id})),
         do: :ok
  end
end
