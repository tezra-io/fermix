defmodule FermixCore.Coding.BriefGrants do
  @moduledoc """
  The primary holds consent and accounting only. A privacy change commits
  here before a remote erase. Unsynchronised changes remain queued across
  disconnects. No summary, provider input or credential enters these tables.
  """
  alias FermixCore.Memory.Repo.KeptSql, as: DB

  @scope "home=? AND owner=? AND executor_id=? AND project_id=?"
  @day 86_400
  @limit 12
  @spec limit() :: pos_integer()
  def limit, do: @limit

  @spec execute(term(), atom() | tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:read, s, id}) do
    sql = """
    SELECT p.label,COALESCE(g.generation,0),g.route_id,g.binding_revision,g.dirty
    FROM coding_projects p LEFT JOIN coding_brief_projects g ON p.home=g.home
      AND p.owner=g.owner AND p.project_id=g.project_id AND g.executor_id=?3
    WHERE p.home=?1 AND p.owner=?2 AND p.project_id=?4
      AND EXISTS (SELECT 1 FROM json_each(p.destinations) WHERE json_extract(value,'$.executor_id')=?3)
    """

    case DB.query_all(conn, sql, key(s, id)) do
      {:ok, [[label, rev, route, binding, dirty]]} ->
        current = if binding == s.binding_revision, do: route

        {:ok,
         %{project_id: id, label: label, revision: rev, route_id: current, dirty: dirty == 1}}

      {:ok, []} ->
        {:error, :project_unavailable}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def execute(conn, {:change, s, id, rev, route}) when is_integer(rev) and rev >= 0 do
    DB.in_transaction(conn, fn -> change(conn, s, id, rev, route) end)
  end

  def execute(conn, {:synced, s, g}) do
    sql =
      "UPDATE coding_brief_projects SET dirty=0 WHERE #{@scope} AND generation=?"

    case DB.execute_changes(conn, sql, key(s, g.project_id) ++ [g.revision]) do
      {:ok, 1} -> {:ok, :synced}
      {:ok, _} -> {:error, :brief_revoked}
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(conn, :revoke) do
    sql =
      "UPDATE coding_brief_projects SET dirty=1,generation=generation+1,route_id=NULL WHERE route_id IS NOT NULL"

    DB.execute_changes(conn, sql, [])
  end

  def execute(conn, {:inspected, s, g}) do
    sql = """
    UPDATE coding_brief_projects SET checked=(SELECT MAX(checked)+1 FROM coding_brief_projects)
    WHERE #{@scope} AND generation=?
    """

    DB.execute_changes(conn, sql, key(s, g.project_id) ++ [g.revision])
  end

  def execute(conn, :work) do
    sql = """
    SELECT g.home,g.owner,g.executor_id,g.project_id,g.generation,g.route_id,g.dirty,
      d.device,d.client,d.epoch,d.binding_revision,d.generation,p.label,g.recall_generation,d.pairing
    FROM coding_brief_projects g JOIN coding_devices d ON d.rowid=(
      SELECT MIN(x.rowid) FROM coding_devices x WHERE x.home=g.home AND x.owner=g.owner
      AND x.executor_id=g.executor_id AND x.binding_revision=g.binding_revision AND x.client IS NOT NULL)
    LEFT JOIN coding_projects p ON g.home=p.home AND g.owner=p.owner AND g.project_id=p.project_id
    WHERE g.route_id IS NOT NULL OR g.dirty=1 ORDER BY g.checked,g.rowid LIMIT 32
    """

    with {:ok, rows} <- DB.query_all(conn, sql, []), do: {:ok, Enum.map(rows, &work/1)}
  end

  def execute(conn, {:spend, now}) when is_integer(now) do
    sql = """
    SELECT count(*),COALESCE(SUM(input),0),COALESCE(SUM(output),0),count(*)-count(input)
    FROM coding_brief_calls WHERE started>=?
    """

    with {:ok, [[calls, input, output, unknown]]} <- DB.query_all(conn, sql, [day(now)]),
         do: {:ok, %{calls: calls, input: input, output: output, unreported: unknown}}
  end

  def execute(conn, {:reserve, s, g, id, now}) when is_binary(id) and is_integer(now) do
    sql = """
    INSERT INTO coding_brief_calls(id,started) SELECT ?,? FROM coding_brief_projects
    WHERE #{@scope} AND generation=? AND route_id=? AND dirty=0
      AND (SELECT count(*) FROM coding_brief_calls WHERE started>=?)<?
    """

    params = [id, now] ++ key(s, g.project_id) ++ [g.revision, g.route_id, day(now), @limit]

    with :ok <-
           DB.execute(conn, "DELETE FROM coding_brief_calls WHERE started<?", [
             day(now) - 30 * @day
           ]),
         {:ok, []} <- DB.query_all(conn, "SELECT 1 FROM coding_brief_calls WHERE id=?", [id]),
         {:ok, 1} <- DB.execute_changes(conn, sql, params) do
      {:ok, :reserved}
    else
      {:ok, [[1]]} -> {:error, :already_charged}
      {:ok, 0} -> {:error, :budget_or_permission_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(conn, {:charged, id, input, output}) when is_binary(id) do
    sql = "UPDATE coding_brief_calls SET input=?,output=? WHERE id=?"
    with :ok <- DB.execute(conn, sql, [input, output, id]), do: {:ok, :recorded}
  end

  defp key(s, id), do: [s.home, s.owner, s.executor_id, id]
  defp day(now), do: div(now, @day) * @day

  defp change(conn, s, id, expected, route) do
    sql = """
    INSERT INTO coding_brief_projects(home,owner,executor_id,project_id,binding_revision,generation,route_id)
    VALUES(?,?,?,?,?,?,?) ON CONFLICT(home,owner,executor_id,project_id)
    DO UPDATE SET generation=excluded.generation,route_id=excluded.route_id,
      binding_revision=excluded.binding_revision,dirty=1
    """

    params = key(s, id) ++ [s.binding_revision, expected + 1, route]

    with {:ok, %{revision: ^expected}} <- execute(conn, {:read, s, id}),
         :ok <- DB.execute(conn, sql, params) do
      execute(conn, {:read, s, id})
    else
      {:ok, %{revision: rev}} -> {:error, {:stale_revision, rev}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp work([
         home,
         owner,
         executor,
         id,
         gen,
         route,
         dirty,
         device,
         client,
         epoch,
         rev,
         stamp,
         label,
         recall,
         pairing
       ]) do
    binding = %{
      home: home,
      owner: owner,
      executor_id: executor,
      device: device,
      client: if(client == "phone", do: :phone, else: :desktop),
      epoch: epoch,
      binding_revision: rev,
      pairing: pairing,
      generation: stamp
    }

    g = %{
      project_id: id,
      revision: gen,
      label: label,
      route_id: route,
      dirty: dirty == 1,
      recall: recall
    }

    {binding, g}
  end
end
