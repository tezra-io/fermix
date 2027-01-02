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
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Coding.Home.Stops
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Coding.Store.Recaps
  alias FermixCore.Coding.Usage
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo

  @fields ~w(home owner kind task_id turn_id subject revision outcome agent at recap seq event_id)a
  @max_signals Executor.Sync.max_signals()
  @outcomes Protocol.outcomes()
  # The changes an app is shown, which name their agent and their time: a
  # recap says when its session was last used.
  @shown ~w(result request login recap)
  # A turn's words: its live statuses, then the outcomes it settles with.
  @relayed Protocol.turn_statuses()
  # The longest name a computer gives a session: 160 characters of four bytes.
  @name_bytes 640
  @states Pages.states()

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
  What the scope's computer says of the sessions `ids` now: each one's title,
  folder name, project and state (`Store.Pages.states/0`). Each answer asks anew.
  A linked computer that is away, or does not say in time, names none.
  """
  @spec names(map(), [String.t(), ...]) :: {:ok, %{String.t() => map()}} | {:error, term()}
  def names(%{peer: %{connected: false}}, [_ | _]), do: {:ok, %{}}

  def names(%{peer: _} = s, [_ | _] = ids) do
    case Route.call(s, Map.put(message(s), "names", ids)) do
      {:ok, %{"names" => names}} when is_map(names) ->
        {:ok, Map.new(ids, &{&1, called(names[&1])})}

      other ->
        Logger.info("Code sessions of #{s.executor_id} go without names: #{unnamed(other)}")
        {:ok, %{}}
    end
  end

  def names(%{store: store} = s, [_ | _] = ids),
    do: MachineStore.operation({:catalog, {:names, s, ids}}, server: store)

  defp called(%{} = row) do
    names =
      for key <- ~w(title folder_name project_id)a, into: %{} do
        value = row[Atom.to_string(key)]
        {key, if(is_binary(value) and byte_size(value) <= @name_bytes, do: value)}
      end

    Map.put(names, :state, if(row["state"] in @states, do: row["state"]))
  end

  defp called(_unknown), do: %{}

  defp unnamed({:error, reason}), do: inspect(reason)
  defp unnamed({:ok, _}), do: "an answer of another shape"

  @doc """
  One standing watch on a linked computer. `seen` is the list revision the
  last answer carried, nil for none; the answer's comes back to be passed
  to the next watch, after how many changes it brought and before whether
  more of them wait there.
  """
  @spec follow(map(), non_neg_integer() | nil) ::
          {:ok, non_neg_integer(), non_neg_integer(), boolean()} | {:error, term()}
  def follow(%{peer: _, repo: repo} = s, seen) when is_nil(seen) or is_integer(seen) do
    with {:ok, cursor} <- Repo.coding({:sync_cursor, s}, server: repo),
         {:ok, projects} <- keeping(s),
         req = Map.merge(message(s), %{"after_seq" => cursor, "recaps" => projects}),
         req = if(seen, do: Map.put(req, "index_rev", seen), else: req),
         {:ok, n, %{"index_rev" => rev, "more" => more}}
         when is_integer(rev) and is_boolean(more) <- exchange(s, req) do
      {:ok, n, rev, more}
    else
      {:ok, _, _} -> {:error, :invalid_change}
      {:error, reason} -> {:error, reason}
    end
  end

  # The projects that keep recaps, each with how often the home dropped the ones
  # of this computer, which it is told with every look at its changes
  # (`Coding.Store.Recaps`).
  defp keeping(s) do
    most = Recaps.max_projects()

    with {:ok, projects} <- Repo.coding({:recaps, {:keeping, s, most + 1}}, server: s.repo) do
      if length(projects) > most,
        do: Logger.warning("Code keeps recaps of its first #{most} projects on a computer only")

      {:ok, projects |> Enum.take(most) |> Map.new()}
    end
  end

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

  defp relay(s, %{"kind" => "options", "agent" => agent, "folder" => folder})
       when is_binary(folder) and byte_size(folder) in 1..128 do
    if Harnesses.member?(agent),
      do: Activity.announce(s, {:coding_options, s.executor_id, agent, folder}),
      else: :quiet
  end

  defp relay(s, %{"kind" => "commands", "agent" => agent, "folder" => folder})
       when is_binary(folder) and byte_size(folder) in 1..128 do
    if Harnesses.member?(agent),
      do: Activity.announce(s, {:coding_commands, s.executor_id, agent, folder}),
      else: :quiet
  end

  # With none, nothing is held there any more.
  defp relay(s, %{"kind" => "usage", "agent" => agent} = signal) do
    usage = signal["usage"]

    if Harnesses.member?(agent) and (not is_map_key(signal, "usage") or Usage.told?(usage)),
      do: Activity.announce(s, {:coding_usage, s.executor_id, agent, usage}),
      else: :quiet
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
       do: Repo.coding(incoming(s.executor_id, change, s.opts), server: s.repo),
       else: {:error, :invalid_change}
  end

  defp apply_event(_, _), do: {:error, :invalid_change}

  defp valid_event?(e) do
    e.seq in 1..9_007_199_254_740_991 and e.revision in 1..9_007_199_254_740_991 and
      e.kind in ~w(request resolved result forgotten login login_cleared recap) and
      (e.kind in ~w(forgotten recap) or is_binary(e.turn_id)) and
      Enum.all?([e.task_id, e.subject], &is_binary/1) and
      (e.kind not in @shown or
         (Harnesses.member?(e.agent) and e.at in 0..9_007_199_254_740_991))
  end

  # An app that has the session open can show the owner this change at once,
  # so its alerts wait for that read (`CodingDelivery.enqueue/3`).
  defp incoming(executor, change, opts) do
    key = {:open, change.home, change.owner, executor, change.task_id}
    clock = Keyword.get(opts, :clock, fn -> System.system_time(:millisecond) end)
    {:change, executor, change, if(Activity.heard?(opts, key), do: clock.())}
  end

  defp ack(_, _, nil), do: :ok

  defp ack(s, m, %{"seq" => seq, "event_id" => id}) do
    with {:ok, %{"through" => ^seq}} <-
           Route.call(s, Map.merge(m, %{"through" => seq, "event_id" => id})),
         do: :ok
  end

  @doc "Tells the home's own computer which projects keep recaps, as a linked one's watch does."
  @spec keep(map()) :: :ok | {:error, term()}
  def keep(%{store: store} = s) do
    with {:ok, drops} <- keeping(s),
         {:ok, :kept} <- MachineStore.operation({:recaps, {:projects, s, drops}}, server: store),
         do: :ok
  end

  @doc "Drain at most one page. `waiting?/1` says whether there is more work."
  @spec flush(map(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def flush(%{store: store, home: home} = s, opts \\ []) when is_list(opts) do
    with {:ok, pending} <- MachineStore.operation({:journal, {:pending, home}}, server: store) do
      Enum.reduce_while(pending, {:ok, 0}, fn event, {:ok, n} -> deliver(s, event, n, opts) end)
    end
  end

  defp deliver(s, event, n, opts) do
    op = incoming(s.executor_id, event, Map.get(s, :opts, []))

    with {:ok, status} when status in [:accepted, :duplicate] <- Repo.coding(op, opts),
         {:ok, :acknowledged} <-
           MachineStore.operation({:journal, {:ack, event}}, server: s.store) do
      {:cont, {:ok, n + 1}}
    else
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  @doc "Whether the home's own computer still has a change it has not taken in."
  @spec waiting?(map()) :: {:ok, boolean()} | {:error, term()}
  def waiting?(%{store: store, home: home}),
    do: MachineStore.operation({:journal, {:waiting, home, 0}}, server: store)

  @doc "Tell the home's deliveries and every connection that the home committed through its head."
  @spec committed(map()) :: :ok | {:error, term()}
  def committed(s) when is_map(s) do
    with {:ok, cursor} <- Repo.coding({:head, s}, server: s.repo) do
      :ok = Activity.signal(s.opts, :deliveries, :drain)
      Activity.announce(s, {:coding_cursor, s.executor_id, cursor})
    end
  end
end
