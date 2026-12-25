defmodule FermixCore.Coding.Store.Projects do
  @moduledoc """
  A home owns project names and destination references. Each computer
  owns the corresponding folder grants. A reference never grants access.
  First Send reads the destination in the same transaction as its route.
  This module is the records, run inside `Memory.Repo`; the requests that
  reach them are `Coding.Home.Projects`.
  """
  alias FermixCore.Coding.Protocol
  alias FermixCore.StoreSql, as: DB

  @key "home=? AND owner=? AND project_id=?"
  @columns "project_id,label,revision,destinations,recaps,list_id"

  @spec execute(term(), tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:list, s, cursor, limit}) when limit in 1..50 do
    sql = """
    SELECT #{@columns} FROM coding_projects
    WHERE home=? AND owner=? AND project_id>? AND EXISTS (
      SELECT 1 FROM json_each(destinations) WHERE json_extract(value,'$.executor_id')=?
    ) ORDER BY project_id LIMIT ?
    """

    with {:ok, rows} <-
           DB.query_all(conn, sql, [s.home, s.owner, cursor || "", s.executor_id, limit + 1]),
         {:ok, projects} <- decode(Enum.take(rows, limit)),
         {:ok, rev} <- execute(conn, {:rev, s}) do
      projects = page(projects, s.executor_id)
      after_id = if length(rows) > length(projects), do: List.last(projects).project_id
      {:ok, %{projects: projects, next_cursor: after_id, projects_rev: rev}}
    end
  end

  # The same word exactly while every page above reads the same for this
  # computer: the digest of what those pages hold.
  def execute(conn, {:rev, s}) do
    sql = """
    SELECT #{@columns} FROM coding_projects
    WHERE home=? AND owner=? AND EXISTS (
      SELECT 1 FROM json_each(destinations) WHERE json_extract(value,'$.executor_id')=?
    ) ORDER BY project_id
    """

    with {:ok, rows} <- DB.query_all(conn, sql, [s.home, s.owner, s.executor_id]),
         {:ok, projects} <- decode(rows),
         do: {:ok, Protocol.digest(%{projects: Enum.map(projects, &item(&1, s.executor_id))})}
  end

  # Every project's name by its ID, for a search over the sessions in them.
  def execute(conn, {:labels, s}) do
    sql = "SELECT project_id,label FROM coding_projects WHERE home=? AND owner=?"

    with {:ok, rows} <- DB.query_all(conn, sql, [s.home, s.owner]),
         do: {:ok, Map.new(rows, &List.to_tuple/1)}
  end

  def execute(conn, {:get, s, id}) when is_binary(id), do: project(conn, s, id)

  def execute(_conn, {:discover, _, %{project_id: nil}}), do: {:ok, :ungrouped}

  def execute(conn, {:discover, s, %{project_id: id} = folder}) do
    DB.in_transaction(conn, fn ->
      case project(conn, s, id) do
        {:error, :project_unavailable} ->
          insert(conn, s, id, own_name(folder), folder)

        {:ok, p} ->
          attach(conn, s, p, folder, false)

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  def execute(conn, {:write, s, req, folder}),
    do: DB.in_transaction(conn, fn -> write(conn, s, req, folder) end)

  defp page(projects, id) do
    {rows, _} =
      Enum.reduce_while(projects, {[], 0}, fn p, {acc, n} ->
        item = item(p, id)
        size = byte_size(Jason.encode!(item))
        if n + size > 28_000, do: {:halt, {acc, n}}, else: {:cont, {[item | acc], n + size}}
      end)

    Enum.reverse(rows)
  end

  defp item(p, id),
    do: %{p | destinations: Enum.filter(p.destinations, &(&1["executor_id"] == id))}

  defp decode(rows) do
    projects =
      for [id, label, rev, data, recaps, list_id] <- rows,
          {:ok, destinations} when is_list(destinations) <- [Jason.decode(data)] do
        %{
          project_id: id,
          label: label,
          revision: rev,
          destinations: destinations,
          recaps: recaps == 1,
          list_id: list_id
        }
      end

    if length(projects) == length(rows), do: {:ok, projects}, else: {:error, :invalid_project}
  end

  defp project(conn, s, id) do
    sql = "SELECT #{@columns} FROM coding_projects WHERE #{@key}"

    with {:ok, rows} <- DB.query_all(conn, sql, [s.home, s.owner, id]),
         {:ok, [p]} <- decode(rows) do
      {:ok, p}
    else
      {:ok, []} -> {:error, :project_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  defp write(conn, s, %{"type" => "coding_project_create", "label" => label}, folder) do
    case unnamed(conn, s, folder) do
      {:ok, nil} -> insert(conn, s, Protocol.id(), label, folder)
      {:ok, own} -> update(conn, s, %{own | label: label})
      {:error, reason} -> {:error, reason}
    end
  end

  defp write(conn, s, req, folder) do
    with {:ok, p} <- project(conn, s, req["project_id"]),
         :ok <- current(p, req["expected_rev"]) do
      change(conn, s, p, req, folder)
    end
  end

  # The project a checkout got by itself as its folder was approved, while it
  # still has the checkout's own name and that folder alone. The owner has not
  # made it theirs, so a project they create there names it: approving a folder
  # and creating its project makes one, never two.
  defp unnamed(_conn, _s, %{project_id: nil}), do: {:ok, nil}

  defp unnamed(conn, s, folder) do
    case project(conn, s, folder.project_id) do
      {:ok, %{destinations: [only]} = p} -> {:ok, if(untouched?(p, only, s, folder), do: p)}
      {:ok, _changed} -> {:ok, nil}
      {:error, :project_unavailable} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp untouched?(p, only, s, folder) do
    p.label == own_name(folder) and same?(only, s.executor_id, folder.folder_id) and
      not only["default"]
  end

  defp own_name(folder), do: folder.worktree_name || folder.name

  defp change(conn, s, p, %{"type" => "coding_project_rename", "label" => label}, _),
    do: update(conn, s, %{p | label: label})

  # Off deletes what was kept (the trigger of `Schema.project_status/0`).
  defp change(conn, s, p, %{"type" => "coding_project_recaps", "on" => on}, _),
    do: update(conn, s, %{p | recaps: on})

  defp change(conn, s, p, %{"type" => "coding_project_list", "list_id" => list_id}, _),
    do: update(conn, s, %{p | list_id: list_id})

  defp change(conn, s, p, %{"type" => "coding_project_attach", "default" => preferred}, folder),
    do: attach(conn, s, p, folder, preferred)

  defp change(conn, s, p, %{"type" => "coding_project_detach", "folder_id" => id}, _) do
    remaining = Enum.reject(p.destinations, &same?(&1, s.executor_id, id))

    if length(remaining) < length(p.destinations),
      do: update(conn, s, %{p | destinations: remaining}),
      else: {:error, :wrong_project}
  end

  defp change(conn, s, p, %{"type" => "coding_project_remove"}, _) do
    with :ok <-
           DB.execute(conn, "DELETE FROM coding_projects WHERE #{@key}", [
             s.home,
             s.owner,
             p.project_id
           ]) do
      {:ok, %{project_id: p.project_id, revision: p.revision + 1}}
    end
  end

  defp insert(conn, s, id, label, folder) do
    data = Jason.encode!([destination(s, folder, false)])

    sql =
      "INSERT INTO coding_projects(home,owner,project_id,label,revision,destinations) VALUES(?,?,?,?,1,?)"

    with :ok <- DB.execute(conn, sql, [s.home, s.owner, id, label, data]),
         do: {:ok, %{project_id: id, revision: 1}}
  end

  defp update(conn, s, p) do
    sql = """
    UPDATE coding_projects SET label=?,revision=revision+1,destinations=?,recaps=?,list_id=?
    WHERE #{@key}
    """

    kept = [if(p.recaps, do: 1, else: 0), p.list_id]
    args = [p.label, Jason.encode!(p.destinations)] ++ kept ++ [s.home, s.owner, p.project_id]

    with :ok <- DB.execute(conn, sql, args),
         do: {:ok, %{project_id: p.project_id, revision: p.revision + 1}}
  end

  defp attach(conn, s, p, folder, preferred) do
    other = Enum.reject(p.destinations, &same?(&1, s.executor_id, folder.folder_id))
    others = if preferred, do: Enum.map(other, &Map.put(&1, "default", false)), else: other
    bindings = [destination(s, folder, preferred) | others]

    if length(bindings) <= 32,
      do: update(conn, s, %{p | destinations: bindings}),
      else: {:error, :project_full}
  end

  defp destination(s, folder, preferred) do
    %{
      "executor_id" => s.executor_id,
      "folder_id" => folder.folder_id,
      "folder_revision" => folder.folder_revision,
      "binding_revision" => s.binding_revision,
      "default" => preferred
    }
  end

  defp same?(row, id, folder), do: row["executor_id"] == id and row["folder_id"] == folder

  defp current(%{revision: n}, n), do: :ok
  defp current(p, _), do: {:error, {:stale_revision, p.revision}}

  @doc """
  The project's backlog is the list `list_id` now, made for its first item: the
  project as it stands then. Its revision stays, since nothing the owner may
  have on screen, such as a message for it, reads otherwise. Runs inside the
  caller's transaction.
  """
  @spec listed(term(), map(), map(), String.t()) :: {:ok, map()} | {:error, term()}
  def listed(conn, s, %{project_id: id} = p, list_id) when is_map(s) and is_binary(list_id) do
    sql = "UPDATE coding_projects SET list_id=? WHERE #{@key}"

    with :ok <- DB.execute(conn, sql, [list_id, s.home, s.owner, id]),
         do: {:ok, %{p | list_id: list_id}}
  end

  @doc "Executed in the primary's route claim transaction before any invocation."
  @spec check(term(), map()) :: {:ok, nil | map()} | {:error, term()}
  def check(conn, %{project: %{"project_id" => id} = req} = key) do
    with {:ok, p} <- project(conn, key, id),
         :ok <- current(p, req["project_revision"]) do
      assigned(p, key, req)
    end
  end

  def check(_, key) when is_map(key), do: {:ok, nil}

  defp assigned(_, %{operation: "coding_update"}, _), do: {:ok, nil}

  defp assigned(p, k, req) do
    case Enum.find(p.destinations, &same?(&1, k.executor, req["folder_id"])) do
      %{"binding_revision" => rev} = binding when rev == k.binding_revision ->
        {:ok, Map.put(binding, "project_id", p.project_id)}

      nil ->
        {:error, :wrong_project}

      _ ->
        {:error, :stale_binding}
    end
  end
end
