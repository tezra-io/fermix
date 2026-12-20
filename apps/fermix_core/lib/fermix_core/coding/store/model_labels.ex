defmodule FermixCore.Coding.Store.ModelLabels do
  @moduledoc """
  The vendor's own name for each model id, as this computer's CLI last
  listed it, kept per agent so a page names a session's models in the same
  words after a restart and for sessions Fermix did not start.
  `Coding.Executor.Options` records a list's names whenever it holds one;
  every projection that shows a model id reads its name beside it (`sql/2`,
  or `read/3` for one id outside a page). A name recorded for the first
  time, or changed, changes the row of every session of that agent whose
  thread or turn names that model, so a page read before the list catches up;
  a session Fermix runs a turn in catches up at the turn's end.
  """
  alias FermixCore.StoreSql, as: DB

  @agents ~w(codex claude)
  # The most names one agent keeps; the least recently listed go first.
  @kept 1_000

  @upsert """
  INSERT INTO coding_model_labels(agent,model,label,seen_at)
    SELECT ?1,key,value,?3 FROM json_each(?2) WHERE true
  ON CONFLICT(agent,model) DO UPDATE SET label=excluded.label,seen_at=excluded.seen_at
  """
  # The ids in a list whose name this agent has not recorded as it is now.
  @renamed """
  SELECT j.key FROM json_each(?2) j
    LEFT JOIN coding_model_labels l ON l.agent=?1 AND l.model=j.key
  WHERE l.label IS NOT j.value
  """
  # A session Fermix runs a turn in keeps its revision, which Stop, an
  # answer and a steer hold to; the turn's end is its row change.
  @touch """
  UPDATE coding_tasks SET revision=revision+1 WHERE task_id IN (
    SELECT h.task_id FROM coding_threads h
      WHERE h.vendor=?1 AND h.model IN (SELECT value FROM json_each(?2))
    UNION
    SELECT v.task_id FROM coding_turns v JOIN coding_threads h ON h.thread_id=v.thread_id
      WHERE h.vendor=?1 AND (v.requested_model IN (SELECT value FROM json_each(?2))
        OR v.observed_model IN (SELECT value FROM json_each(?2))))
  AND NOT EXISTS (SELECT 1 FROM coding_turns r WHERE r.task_id=coding_tasks.task_id
    AND r.ended_at IS NULL AND r.intent!='external')
  """
  @trim """
  DELETE FROM coding_model_labels WHERE agent=?1 AND model NOT IN (
    SELECT model FROM coding_model_labels WHERE agent=?1 ORDER BY seen_at DESC,model LIMIT ?2)
  """

  @doc """
  The name each model id in a CLI's list goes by. A row's own model id is
  its label. Claude's resolved id is that row's label too, unless a row
  lists that id as its own; the default alias names its resolved id only
  when no other row resolves to it. Where two rows would name one id, the
  row whose own id sorts first names it, so the list's order never matters.
  """
  @spec entries([map()]) :: %{String.t() => String.t()}
  def entries(rows) when is_list(rows) do
    named = rows |> Enum.filter(&named?/1) |> Enum.sort_by(&{&1.model, &1.label})
    own = Enum.reduce(named, %{}, &Map.put_new(&2, &1.model, &1.label))
    resolving = Enum.frequencies(for %{resolved: id} <- named, is_binary(id), do: id)
    Enum.reduce(named, own, &resolved(&2, own, resolving, &1))
  end

  defp named?(%{model: model, label: label}),
    do: is_binary(model) and is_binary(label) and model != "" and label != ""

  defp named?(_row), do: false

  defp resolved(acc, own, resolving, %{resolved: id, label: label} = row) when is_binary(id) do
    cond do
      is_map_key(own, id) -> acc
      row[:default] == true and Map.fetch!(resolving, id) > 1 -> acc
      true -> Map.put_new(acc, id, label)
    end
  end

  defp resolved(acc, _own, _resolving, _row), do: acc

  @doc "The name `model` goes by in `labels`: the id itself when they never name it, nil with no id."
  @spec label(%{String.t() => String.t()}, String.t() | nil) :: String.t() | nil
  def label(labels, nil) when is_map(labels), do: nil

  def label(labels, model) when is_map(labels) and is_binary(model),
    do: Map.get(labels, model, model)

  @doc """
  Record `labels` as `agent`'s CLI listed them at `now`, in one
  transaction, and keep its #{@kept} most recently listed: of those last
  listed at one moment, the first in id order stay. A session naming a
  model whose name is new or changed gets a new revision, so its row
  changes; answers how many sessions did.
  """
  @spec save(term(), String.t(), %{String.t() => String.t()}, integer()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def save(conn, agent, labels, now)
      when agent in @agents and is_map(labels) and map_size(labels) <= @kept and
             is_integer(now) do
    DB.in_transaction(conn, fn ->
      with {:ok, json} <- Jason.encode(labels),
           {:ok, renamed} <- DB.query_all(conn, @renamed, [agent, json]),
           :ok <- DB.execute(conn, @upsert, [agent, json, now]),
           :ok <- DB.execute(conn, @trim, [agent, @kept]),
           do: touch(conn, agent, List.flatten(renamed))
    end)
  end

  defp touch(_conn, _agent, []), do: {:ok, 0}

  defp touch(conn, agent, models) do
    with {:ok, json} <- Jason.encode(models),
         do: DB.execute_changes(conn, @touch, [agent, json])
  end

  @doc "The name `model` goes by for `agent`, as `sql/2` reads it."
  @spec read(term(), String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def read(conn, agent, model) when agent in @agents and is_binary(model) do
    case DB.query_all(conn, "SELECT " <> sql("?1", "?2"), [agent, model]) do
      {:ok, [[label]]} -> {:ok, label}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  SQL for the name of the model id the SQL expression `model` gives, for
  the agent the SQL expression `agent` gives: its recorded label, else the
  id, NULL with a NULL id.
  """
  @spec sql(String.t(), String.t()) :: String.t()
  def sql(agent, model) when is_binary(agent) and is_binary(model) do
    "COALESCE((SELECT l.label FROM coding_model_labels l WHERE l.agent=#{agent} AND " <>
      "l.model=#{model}),#{model})"
  end
end
