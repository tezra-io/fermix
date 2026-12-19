defmodule FermixCore.Coding.Home.Sync do
  @moduledoc """
  Exchange one bounded executor page with its primary. The acknowledgement
  is private to the authenticated computer link and follows the last home
  commit. Neither phone nor desktop can advance this cursor. The
  executor's side of the exchange is `Coding.Executor.Sync`.
  """
  require Logger

  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Coding.Home.Stops
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo

  @fields ~w(home owner kind task_id turn_id subject revision outcome seq event_id)a
  @max_signals Executor.Sync.max_signals()
  @outcomes Protocol.outcomes()
  # A turn's words: its live statuses, then the outcomes it settles with.
  @relayed ~w(running resolved needs_input stopping) ++ @outcomes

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

  def actionable(_, %{kind: kind}) when kind in @outcomes,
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
  def pull(%{repo: repo} = s), do: flush(s, server: repo)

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
                length(signals) <= @max_signals <- Route.call(s, req),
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

  # A Stop its computer does not take is logged by `Stops.drain/1` when it
  # starts failing and when it is answered, not here at every exchange.
  defp stops(s) do
    case Stops.drain(s) do
      :ok ->
        :ok

      {:error, {:undelivered, _}} ->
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

  @doc "Drain at most one page. Schedule another page when there is more work."
  @spec flush(map(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def flush(%{store: store, home: home, executor_id: id}, opts \\ []) when is_list(opts) do
    with {:ok, pending} <- MachineStore.operation({:journal, {:pending, home}}, server: store) do
      Enum.reduce_while(pending, {:ok, 0}, fn event, {:ok, n} ->
        deliver(store, id, event, n, opts)
      end)
    end
  end

  defp deliver(store, id, event, n, opts) do
    with {:ok, status} when status in [:accepted, :duplicate] <-
           Repo.coding({:change, id, event}, opts),
         {:ok, :acknowledged} <- MachineStore.operation({:journal, {:ack, event}}, server: store) do
      {:cont, {:ok, n + 1}}
    else
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  @doc "Tell the home's deliveries and every connection that the home committed through its head."
  @spec committed(map()) :: :ok | {:error, term()}
  def committed(s) when is_map(s) do
    with {:ok, cursor} <- Repo.coding({:head, s}, server: s.repo) do
      :ok = Activity.signal(s.opts, :deliveries, :drain)
      Activity.announce(s, {:coding_cursor, s.executor_id, cursor})
    end
  end
end
