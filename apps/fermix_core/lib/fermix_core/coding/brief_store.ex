defmodule FermixCore.Coding.BriefStore do
  @moduledoc """
  The coding writer commits observations with their source. There is one
  coalescing entry per task. Its random stamp fences a late response even
  after deletion and re-creation of a brief at the same revision.
  """
  alias FermixCore.Coding.BriefEvidence
  alias FermixCore.Coding.Native
  alias FermixCore.Memory.Repo.KeptSql, as: DB

  @key "home=? AND owner=? AND project_id=?"
  @ttl 30 * 86_400
  @quiet 300
  @eligible """
  FROM coding_tasks t JOIN coding_threads h ON t.primary_thread=h.thread_id
  JOIN coding_brief_grants g ON g.home=t.home AND g.owner=t.owner AND g.project_id=t.project_id
  JOIN coding_project_roots f ON f.home=t.home AND f.owner=t.owner AND f.folder_id=t.folder_id
  JOIN coding_sources a ON a.home=t.home AND a.owner=t.owner AND a.account_id=h.account_id AND a.vendor=h.vendor
  WHERE g.enabled=1 AND f.approved=1 AND t.task_id=?
  """
  @read """
  SELECT j.task_id,j.revision,j.stamp,j.sources,j.correction,j.changed,j.due,j.attempts,
    b.revision,b.facts,b.updated_at,b.sources
  FROM coding_brief_jobs j LEFT JOIN coding_briefs b ON b.task_id=j.task_id AND b.owner=j.owner
    AND b.project_id=j.project_id
  WHERE j.home=? AND j.owner=? AND j.project_id=?
  """

  @spec execute(term(), map(), String.t(), pos_integer(), tuple()) ::
          {:ok, term()} | {:error, term()}
  def execute(conn, %{home: home, owner: owner}, project, gen, op)
      when is_binary(project) and is_integer(gen) and gen > 0 and is_tuple(op) do
    key = [home, owner, project]
    DB.in_transaction(conn, fn -> apply_operation(conn, key, gen, op) end)
  end

  defp apply_operation(conn, key, gen, {:select, enabled, now})
       when is_boolean(enabled) and is_integer(now) do
    flag = if enabled, do: 1, else: 0

    case current(conn, key) do
      {:ok, [[^gen, ^flag]]} -> {:ok, :current}
      {:ok, [[rev, _]]} when rev >= gen -> {:error, :brief_revoked}
      {:ok, _} -> select(conn, key, gen, flag, now)
      {:error, reason} -> {:error, reason}
    end
  end

  defp apply_operation(conn, key, gen, op) do
    case current(conn, key) do
      {:ok, [[^gen, 1]]} -> authorized(conn, key, op)
      {:ok, _} -> {:error, :brief_revoked}
      {:error, reason} -> {:error, reason}
    end
  end

  defp current(conn, key),
    do:
      DB.query_all(conn, "SELECT generation,enabled FROM coding_brief_grants WHERE #{@key}", key)

  defp select(conn, key, gen, flag, now) do
    sql = """
    INSERT INTO coding_brief_grants VALUES(?,?,?,?,?,?) ON CONFLICT(home,owner,project_id)
    DO UPDATE SET generation=excluded.generation,enabled=excluded.enabled,since=excluded.since
    """

    with :ok <- DB.execute(conn, sql, key ++ [gen, flag, now]),
         :ok <- DB.execute(conn, "DELETE FROM coding_brief_jobs WHERE #{@key}", key),
         do: {:ok, :current}
  end

  @doc "Called in the inventory or turn transaction, never by a second watcher."
  @spec observe(term(), String.t(), integer(), map()) :: :ok | {:error, term()}
  def observe(conn, id, at, event) when is_binary(id) and is_integer(at) and is_map(event) do
    sql = "SELECT t.home,t.owner,t.project_id,t.revision,g.since " <> @eligible

    case DB.query_all(conn, sql, [id]) do
      {:ok, [[h, o, p, revision, since]]} when at >= since ->
        event =
          if event[:started] && event.started < since, do: Map.delete(event, :owner), else: event

        queue(conn, [h, o, p], id, revision, at, event)

      {:ok, _} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp queue(conn, key, id, revision, at, event) do
    sql = """
    INSERT INTO coding_brief_jobs(task_id,home,owner,project_id,revision,stamp,sources,changed,due)
    VALUES(?,?,?,?,1,?,?,?,?) ON CONFLICT(task_id) DO UPDATE SET revision=revision+1,
      stamp=excluded.stamp,sources=excluded.sources,changed=excluded.changed,due=excluded.due,attempts=0
    """

    with {:ok, prior} <- prior(conn, key, id) do
      sources = Enum.take(prior ++ evidence(event, revision), -10)
      data = [Native.id(), Jason.encode!(sources), at, at + @quiet]
      DB.execute(conn, sql, [id | key] ++ data)
    end
  end

  defp prior(conn, key, id) do
    case DB.query_all(
           conn,
           "SELECT sources FROM coding_brief_jobs WHERE #{@key} AND task_id=?",
           key ++ [id]
         ) do
      {:ok, [[data]]} -> Jason.decode(data)
      {:ok, []} -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  defp evidence(event, rev) do
    for kind <- [:observed, :owner, :agent],
        text = BriefEvidence.excerpt(event[kind]),
        is_binary(text),
        do: BriefEvidence.source(Atom.to_string(kind), text, rev, event[:turn_id])
  end

  defp authorized(conn, key, {:pending, now}) when is_integer(now) do
    query = " AND j.due<=? AND j.attempts<2 ORDER BY j.due,j.task_id LIMIT 4"
    with :ok <- expire(conn, key, now), do: read(conn, key, query, [now])
  end

  # A published brief stays readable, with its own date, while newer activity
  # waits for a summary. The row's covered revision shows the gap.
  defp authorized(conn, key, {:recent, now}) when is_integer(now) do
    sql = " AND j.changed>? AND b.revision IS NOT NULL ORDER BY j.changed DESC,j.task_id LIMIT 4"
    with {:ok, rows} <- read(conn, key, sql, [now - @ttl]), do: {:ok, Enum.map(rows, &view/1)}
  end

  defp authorized(conn, key, {:list, now, cursor}) when is_integer(now) and is_binary(cursor) do
    with :ok <- expire(conn, key, now),
         {:ok, rows} <- read(conn, key, " AND j.task_id>? ORDER BY j.task_id LIMIT 4", [cursor]) do
      {:ok, Enum.map(rows, &view/1)}
    end
  end

  defp authorized(conn, key, {:backfill, id, rev, now}) do
    sql = "SELECT t.home,t.owner,t.project_id,t.title " <> @eligible <> " AND t.revision=?"

    with {:ok, [[h, o, p, title]]} when [h, o, p] == key <- DB.query_all(conn, sql, [id, rev]),
         event = %{observed: "Owner requested a summary of this task.", agent: title},
         :ok <- queue(conn, key, id, rev, now, event) do
      {:ok, :queued}
    else
      {:ok, _} -> {:error, :stale_brief}
      {:error, reason} -> {:error, reason}
    end
  end

  defp authorized(conn, key, {:forget, id, rev}) do
    sql = "DELETE FROM coding_brief_jobs WHERE #{@key} AND task_id=? AND revision=?"
    change(conn, sql, key ++ [id, rev], %{forgotten: true})
  end

  defp authorized(conn, key, {:correct, id, rev, text, now}) do
    if BriefEvidence.safe?(text),
      do: correct(conn, key, id, rev, text, now),
      else: {:error, :unsafe_brief}
  end

  defp authorized(conn, key, {:failure, job, now}) do
    sql = """
    UPDATE coding_brief_jobs SET attempts=attempts+1,due=?,stamp=?
      WHERE #{@key} AND task_id=? AND stamp=? AND attempts<2
    """

    change(
      conn,
      sql,
      [now + @quiet, Native.id()] ++ key ++ [job["task_id"], job["stamp"]],
      :failed
    )
  end

  defp authorized(conn, key, {:save, job, facts, now}) do
    with {:ok, row} <- find(conn, key, job, now),
         {:ok, verified} <- BriefEvidence.facts(row, facts),
         :ok <- publish(conn, key, row, verified, now) do
      clear(conn, key, row, verified)
    end
  end

  defp authorized(conn, key, {:check, job, now}) do
    with {:ok, _} <- find(conn, key, job, now), do: {:ok, :current}
  end

  defp expire(conn, key, now) do
    DB.execute(
      conn,
      "DELETE FROM coding_brief_jobs WHERE #{@key} AND changed<=?",
      key ++ [now - @ttl]
    )
  end

  defp read(conn, key, query, args) do
    with {:ok, rows} <- DB.query_all(conn, @read <> query, key ++ args) do
      Enum.reduce_while(rows, {:ok, []}, &decode_row/2)
    end
  end

  defp decode_row(row, {:ok, acc}) do
    case decode(row) do
      {:ok, map} -> {:cont, {:ok, acc ++ [map]}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp decode([id, rev, stamp, data, pin, at, due, attempts, covered, facts, updated, trail]) do
    with {:ok, sources} <- Jason.decode(data),
         {:ok, correction} <- Jason.decode(pin || "null"),
         {:ok, previous} <- Jason.decode(facts || "[]"),
         {:ok, evidence} <- Jason.decode(trail || "[]") do
      inputs = Enum.uniq(List.wrap(correction) ++ evidence ++ sources)

      {:ok,
       %{
         "task_id" => id,
         "revision" => rev,
         "stamp" => stamp,
         "sources" => inputs,
         "correction" => correction,
         "changed" => at,
         "covered" => covered || 0,
         "facts" => previous,
         "updated_at" => updated,
         "status" => status(due, attempts)
       }}
    end
  end

  defp status(nil, _), do: "current"
  defp status(_, 2), do: "failed"
  defp status(_, 1), do: "retry"
  defp status(_, _), do: "pending"

  defp view(row) do
    sources = for s <- row["sources"], do: Map.take(s, ~w(id revision turn_id kind))
    row |> Map.drop(~w(stamp correction)) |> Map.put("sources", sources)
  end

  defp find(conn, key, job, now) do
    params = [job["task_id"], job["stamp"], job["revision"], now - @ttl]

    query =
      " AND j.task_id=? AND j.stamp=? AND j.revision=? AND j.changed>? AND j.due IS NOT NULL AND j.attempts<2"

    case read(conn, key, query, params) do
      {:ok, [row]} -> {:ok, row}
      {:ok, []} -> {:error, :stale_brief}
      {:error, reason} -> {:error, reason}
    end
  end

  defp correct(conn, key, id, rev, text, now) do
    sql = """
    UPDATE coding_brief_jobs SET revision=revision+1,correction=?,stamp=?,changed=?,due=NULL,attempts=0,
      sources='[]' WHERE #{@key} AND task_id=? AND revision=?
    """

    with {:ok, [[source_rev]]} <-
           DB.query_all(conn, "SELECT revision FROM coding_tasks WHERE task_id=?", [id]),
         pin = BriefEvidence.source("owner", text, source_rev, nil),
         data = [Jason.encode!(pin), Native.id(), now],
         {:ok, :updated} <- change(conn, sql, data ++ key ++ [id, rev], :updated),
         row = %{"task_id" => id, "revision" => rev + 1, "sources" => [pin], "changed" => now},
         :ok <- publish(conn, key, row, [Map.take(pin, ~w(id kind text))], now) do
      {:ok, %{revision: rev + 1}}
    else
      {:ok, []} -> {:error, :stale_brief}
      {:error, reason} -> {:error, reason}
    end
  end

  defp publish(conn, [_h, o, p], row, facts, now) do
    sql = """
    INSERT INTO coding_briefs VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(owner,project_id,task_id)
    DO UPDATE SET revision=excluded.revision,sources=excluded.sources,facts=excluded.facts,
      updated_at=excluded.updated_at,expires_at=excluded.expires_at
    """

    ids = MapSet.new(facts, & &1["id"])
    trail = Enum.filter(row["sources"], &MapSet.member?(ids, &1["id"]))

    DB.execute(conn, sql, [
      o,
      p,
      row["task_id"],
      row["revision"],
      Jason.encode!(trail),
      Jason.encode!(facts),
      now,
      row["changed"] + @ttl
    ])
  end

  defp clear(conn, key, row, facts) do
    keep = row["correction"] && Enum.any?(facts, &(&1["id"] == row["correction"]["id"]))

    sql = """
    UPDATE coding_brief_jobs SET sources='[]',stamp=?,due=NULL,attempts=0,
      correction=CASE WHEN ? THEN correction END WHERE #{@key} AND task_id=? AND stamp=?
    """

    change(
      conn,
      sql,
      [Native.id(), if(keep, do: 1, else: 0)] ++ key ++ [row["task_id"], row["stamp"]],
      :saved
    )
  end

  defp change(conn, sql, params, value) do
    case DB.execute_changes(conn, sql, params) do
      {:ok, 1} -> {:ok, value}
      {:ok, _} -> {:error, :stale_brief}
      {:error, reason} -> {:error, reason}
    end
  end
end
