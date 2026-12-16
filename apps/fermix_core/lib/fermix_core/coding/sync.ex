defmodule FermixCore.Coding.Sync do
  @moduledoc """
  Exchange one bounded executor page with its primary. The acknowledgement
  is private to the authenticated computer link and follows the last home
  commit. Neither phone nor desktop can advance this cursor.
  """
  alias FermixCore.Coding.Journal
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Route
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo

  @fields ~w(home owner kind task_id turn_id subject revision outcome seq event_id)a
  @spec valid?(map()) :: boolean()
  def valid?(%{"type" => "coding_watch", "executor_id" => id, "binding_revision" => rev} = m)
      when is_binary(id) and is_integer(rev) and rev > 0 do
    map_size(m) == 3 or
      (map_size(m) == 5 and is_binary(m["event_id"]) and
         is_integer(m["through"]) and m["through"] > 0)
  end

  def valid?(_), do: false

  @spec watch(map(), map()) :: {:ok, map()} | {:error, term()}
  def watch(s, %{"through" => seq, "event_id" => id}) do
    with {:ok, :acknowledged} <- journal(s, {:through, s.home, seq, id}),
         do: {:ok, %{through: seq}}
  end

  def watch(s, %{"type" => "coding_watch"}) do
    with {:ok, events} <- journal(s, {:pending, s.home}), do: {:ok, %{events: events}}
  end

  defp journal(s, op), do: MachineStore.operation({:journal, op}, server: s.store)

  @spec pull(map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def pull(%{peer: _} = s) do
    message = %{
      "type" => "coding_watch",
      "executor_id" => s.executor_id,
      "binding_revision" => s.binding_revision
    }

    with {:ok, %{"events" => events}} when is_list(events) and length(events) <= 100 <-
           Route.call(s, message),
         :ok <- commit(s, events),
         :ok <- ack(s, message, List.last(events)) do
      {:ok, length(events)}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_change}
    end
  end

  def pull(%{repo: repo} = s), do: Journal.flush(s, server: repo)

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
      e.kind in ~w(request resolved result forgotten login) and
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
