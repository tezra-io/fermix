defmodule FermixCore.Coding.Executor.Sync do
  @moduledoc """
  The executor's side of the exchange with its primary: check a watch,
  answer it with one bounded page of the journal and the signals there are
  for that home (`Executor.Listener`), advance the cursor the home
  acknowledges, and say what a page of sessions is called here. The home's
  side is `Coding.Home.Sync`.
  """
  alias FermixCore.Coding.Executor.Listener
  alias FermixCore.Coding.Executor.TerminalCards
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Recaps
  alias FermixCore.Harness.MachineStore

  # How long a standing watch waits for a signal.
  @wait_ms 20_000
  # The most sessions one question names: a page of the inbox.
  @named 50
  @projects Recaps.max_projects()

  @doc "The most signals one watch answer carries."
  @spec max_signals() :: pos_integer()
  def max_signals, do: Listener.most()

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
       when map_size(m) == 2 and is_map(projects),
       do:
         seq?(seq) and map_size(projects) <= @projects and
           Enum.all?(projects, fn {id, rev} -> id?(id) and seq?(rev) end)

  defp valid_watch?(%{"index_rev" => rev} = m) when map_size(m) == 3,
    do: seq?(rev) and valid_watch?(Map.delete(m, "index_rev"))

  defp valid_watch?(%{"names" => ids} = m) when map_size(m) == 1 and is_list(ids),
    do: length(ids) in 1..@named and Enum.all?(ids, &id?/1)

  defp valid_watch?(%{"event_id" => id, "through" => through} = m) when map_size(m) == 2,
    do: is_binary(id) and is_integer(through) and through > 0

  defp valid_watch?(_), do: false

  defp seq?(n), do: n in 0..9_007_199_254_740_991
  defp id?(id), do: is_binary(id) and byte_size(id) in 1..128

  defp valid_check?("request", _, m), do: map_size(m) == 6

  defp valid_check?("login", subject, %{"turn_id" => turn}),
    do: Protocol.login_subject?(subject) and is_binary(turn) and byte_size(turn) in 1..128

  defp valid_check?(_, _, _), do: false

  @spec watch(map(), map()) :: {:ok, map()} | {:error, term()}
  def watch(s, %{"check" => "request", "task_id" => id, "subject" => decision}) do
    case TerminalCards.question(s, id, decision) do
      {:ok, _} ->
        {:ok, %{"active" => true}}

      {:error, {:already_resolved, _sentence}} ->
        {:ok, %{"active" => false}}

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
      }) do
    asked = {:login_active, s, Harnesses.known!(vendor), task, turn}

    with {:ok, active} <- MachineStore.operation(asked, server: s.store),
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

  def watch(s, %{"after_seq" => cursor, "recaps" => projects} = req)
      when is_integer(cursor) and cursor >= 0 and is_map(projects) do
    # Listening before the list's revision and the journal are read, so what
    # changes meanwhile is told.
    with {:ok, :kept} <-
           MachineStore.operation({:recaps, {:projects, s, projects}}, server: s.store),
         {:ok, listener} <- Listener.open(s),
         {:ok, rev} <- index_rev(s),
         {:ok, events} <- pending(s),
         :ok <- joined(events, cursor) do
      answer(s, listener, events, cursor, {req["index_rev"], rev})
    end
  end

  defp joined([%{seq: first} | _], cursor) when first > cursor + 1, do: {:error, :change_gap}
  defp joined(_events, _cursor), do: :ok

  # The revision that goes back was read before the wait, so a change during it
  # that nobody announces is the next watch's to find.
  defp answer(s, listener, [], cursor, {rev, rev}) do
    if watching = s.opts[:watching], do: watching.(cursor)

    with {:ok, signals} <- Listener.take(listener, [], false, @wait_ms),
         {:ok, events} <- pending(s),
         do: told(s, events, signals, rev)
  end

  # A list change since the home's last answer (`seen`) is told at once, and
  # beside whatever the journal holds.
  defp answer(s, listener, events, _cursor, {seen, rev}) do
    moved = if rev == seen, do: [], else: [%{kind: "index"}]

    with {:ok, signals} <- Listener.take(listener, moved, is_nil(seen), 0),
         do: told(s, events, signals, rev)
  end

  # `more` says that this page is not all the home has to take in.
  defp told(s, events, signals, rev) do
    with {:ok, more} <- more(s, List.last(events)),
         do: {:ok, %{events: events, signals: signals, index_rev: rev, more: more}}
  end

  defp more(_s, nil), do: {:ok, false}
  defp more(s, %{seq: last}), do: journal(s, {:waiting, s.home, last})

  defp index_rev(s), do: MachineStore.operation({:catalog, :index_revision}, server: s.store)

  # A home that says which harnesses it knows, or is known to know the first two alone, is
  # told of no other's changes (`Executor.Link`).
  defp pending(%{knows: names} = s), do: journal(s, {:pending, s.home, names})
  defp pending(s), do: journal(s, {:pending, s.home})

  defp journal(s, op), do: MachineStore.operation({:journal, op}, server: s.store)
end
