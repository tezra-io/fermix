defmodule FermixCore.Coding.Executor.Sync do
  @moduledoc """
  The executor's side of the exchange with its primary: check a watch,
  answer it with one bounded page of the journal and the signals queued
  behind it, advance the cursor the home acknowledges, and say what a page
  of sessions is called here. The home's side is `Coding.Home.Sync`.
  """
  alias FermixCore.Coding.Executor.Backlog
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Store.Recaps
  alias FermixCore.Harness.MachineStore

  # How long a standing watch waits for a signal, and how many more that
  # queued behind the first it drains into the same answer.
  @wait_ms 20_000
  @drained 32
  # The most sessions one question names: a page of the inbox.
  @named 50
  @projects Recaps.max_projects()

  @doc """
  The most signals one watch answer carries: the first, those drained behind
  it, and the questions about a project's list that wait for the home.
  """
  @spec max_signals() :: pos_integer()
  def max_signals, do: @drained + 1 + Backlog.carried()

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

  defp valid_watch?(%{"after_seq" => seq, "recaps" => projects} = m)
       when map_size(m) == 2 and is_list(projects),
       do: seq?(seq) and length(projects) <= @projects and Enum.all?(projects, &id?/1)

  defp valid_watch?(%{"index_rev" => rev} = m) when map_size(m) == 3,
    do: seq?(rev) and valid_watch?(Map.delete(m, "index_rev"))

  defp valid_watch?(%{"names" => ids} = m) when map_size(m) == 1 and is_list(ids),
    do: length(ids) in 1..@named and Enum.all?(ids, &id?/1)

  defp valid_watch?(%{"event_id" => id, "through" => through} = m) when map_size(m) == 2,
    do: is_binary(id) and is_integer(through) and through > 0

  defp valid_watch?(%{"backlog" => id, "text" => text, "failed" => failed?} = m)
       when map_size(m) == 3,
       do: Backlog.answer?(id, text, failed?)

  defp valid_watch?(_), do: false

  defp seq?(n), do: n in 0..9_007_199_254_740_991
  defp id?(id), do: is_binary(id) and byte_size(id) in 1..128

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

  def watch(s, %{"names" => ids}) do
    with {:ok, names} <- MachineStore.operation({:catalog, {:names, s, ids}}, server: s.store),
         do: {:ok, %{names: names}}
  end

  def watch(s, %{"through" => seq, "event_id" => id}) do
    with {:ok, :acknowledged} <- journal(s, {:through, s.home, seq, id}),
         do: {:ok, %{through: seq}}
  end

  def watch(s, %{"backlog" => id, "text" => text, "failed" => failed?}),
    do: {:ok, %{"taken" => Backlog.answered(s, id, text, failed?)}}

  def watch(s, %{"after_seq" => cursor, "recaps" => projects} = req)
      when is_integer(cursor) and cursor >= 0 and is_list(projects) do
    registry = Keyword.get(s.opts, :registry, FermixCore.Coding.Registry)
    topic = {:index, s.home, s.owner}

    with {:ok, :kept} <-
           MachineStore.operation({:recaps, {:projects, s, projects}}, server: s.store),
         {:ok, _} <- Registry.register(registry, topic, :watch) do
      try do
        page_or_wait(s, cursor, req["index_rev"])
      after
        Registry.unregister(registry, topic)
      end
    end
  end

  # This is the isolated M97 invocation process, never an owner or
  # GenServer. Register before reading the journal, the list's revision and
  # the questions that wait to cover the gap: a list change since the home's
  # last answer (`seen`) is answered at once, and the revision read here,
  # before any wait, goes back, so a change whose signal comes after this
  # answer is the next's.
  defp page_or_wait(s, cursor, seen) do
    with {:ok, rev} <- index_rev(s) do
      asked = Backlog.waiting(s)

      case journal(s, {:pending, s.home}) do
        {:ok, []} when rev != seen ->
          answer(s, [%{kind: "index"}], rev)

        {:ok, []} when asked != [] ->
          answer(s, [], rev)

        {:ok, []} ->
          wait_answer(s, cursor, rev)

        {:ok, [%{seq: first} | _] = events} when first <= cursor + 1 ->
          {:ok, %{events: events, signals: asked, index_rev: rev}}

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

  # A question woke the watch, but it is read where it waits: it may be gone.
  defp answer(s, signals, rev) do
    signals = List.delete(signals, %{kind: "backlog"}) ++ Backlog.waiting(s)

    with {:ok, events} <- journal(s, {:pending, s.home}),
         do: {:ok, %{events: events, signals: signals, index_rev: rev}}
  end

  defp index_rev(s), do: MachineStore.operation({:catalog, :index_revision}, server: s.store)

  # The first signal, then every one already queued behind it, once each:
  # the list once, each of a turn's words where it came last, a session's
  # latest positions.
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

  defp merge_signal(signal, acc), do: [signal | List.delete(acc, signal)]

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

      {:coding_options, ^id, agent, folder} ->
        %{kind: "options", agent: agent, folder: folder}

      {:coding_backlog, ^id} ->
        %{kind: "backlog"}
    after
      timeout -> nil
    end
  end

  defp journal(s, op), do: MachineStore.operation({:journal, op}, server: s.store)
end
