defmodule FermixCore.Coding.Store.Projects do
  @moduledoc """
  A home owns project names and destination references. Each computer
  owns the corresponding folder grants. A reference never grants access.
  First Send reads the destination in the same transaction as its route.
  """
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Memory.Repo
  alias FermixCore.StoreSql, as: DB

  @key "home=? AND owner=? AND project_id=?"

  @spec call(map(), map()) :: {:ok, map()} | {:error, term()}
  def call(s, %{"type" => "coding_projects"} = req) do
    home(s, {:list, s, req["cursor"], Map.get(req, "limit", 50)})
  end

  def call(s, %{"type" => "coding_grant"} = req) do
    with {:ok, approved} <- Route.call(s, req),
         {:ok, _} <- home(s, {:discover, s, normalize(approved)}) do
      {:ok, approved}
    end
  end

  def call(s, %{"type" => op} = req)
      when op in ["coding_project_create", "coding_project_attach"] do
    lookup =
      Map.take(req, ~w(coding_v request_id executor_id binding_revision folder_id))
      |> Map.put("type", "coding_destination")

    with {:ok, folder} <- Route.call(s, lookup) do
      home(s, {:write, s, req, normalize(folder)})
    end
  end

  def call(s, %{"type" => "coding_project_" <> _} = req), do: home(s, {:write, s, req, nil})

  defp home(s, op), do: Repo.coding({:projects, op}, server: s.repo)

  defp normalize(row) do
    for key <- ~w(project_id name worktree_name folder_revision folder_id)a,
        into: %{},
        do: {key, Map.get(row, key, row[Atom.to_string(key)])}
  end

  @spec execute(term(), tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:list, s, cursor, limit}) when limit in 1..50 do
    sql = """
    SELECT project_id,label,revision,destinations FROM coding_projects
    WHERE home=? AND owner=? AND project_id>? AND EXISTS (
      SELECT 1 FROM json_each(destinations) WHERE json_extract(value,'$.executor_id')=?
    ) ORDER BY project_id LIMIT ?
    """

    with {:ok, rows} <-
           DB.query_all(conn, sql, [s.home, s.owner, cursor || "", s.executor_id, limit + 1]),
         {:ok, projects} <- decode(Enum.take(rows, limit)) do
      projects = page(projects, s.executor_id)
      after_id = if length(rows) > length(projects), do: List.last(projects).project_id
      {:ok, %{projects: projects, next_cursor: after_id}}
    end
  end

  def execute(_conn, {:discover, _, %{project_id: nil}}), do: {:ok, :ungrouped}

  def execute(conn, {:discover, s, %{project_id: id} = folder}) do
    DB.in_transaction(conn, fn ->
      case project(conn, s, id) do
        {:error, :project_unavailable} ->
          insert(conn, s, id, folder.worktree_name || folder.name, folder)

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
        folders = Enum.filter(p.destinations, &(&1["executor_id"] == id))
        item = %{p | destinations: folders}
        size = byte_size(Jason.encode!(item))
        if n + size > 28_000, do: {:halt, {acc, n}}, else: {:cont, {[item | acc], n + size}}
      end)

    Enum.reverse(rows)
  end

  defp decode(rows) do
    projects =
      for [id, label, rev, data] <- rows,
          {:ok, destinations} when is_list(destinations) <- [Jason.decode(data)] do
        %{project_id: id, label: label, revision: rev, destinations: destinations}
      end

    if length(projects) == length(rows), do: {:ok, projects}, else: {:error, :invalid_project}
  end

  defp project(conn, s, id) do
    sql = "SELECT project_id,label,revision,destinations FROM coding_projects WHERE #{@key}"

    with {:ok, rows} <- DB.query_all(conn, sql, [s.home, s.owner, id]),
         {:ok, [p]} <- decode(rows) do
      {:ok, p}
    else
      {:ok, []} -> {:error, :project_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  defp write(conn, s, %{"type" => "coding_project_create", "label" => label}, folder),
    do: insert(conn, s, Native.id(), label, folder)

  defp write(conn, s, req, folder) do
    with {:ok, p} <- project(conn, s, req["project_id"]),
         :ok <- current(p, req["expected_rev"]) do
      change(conn, s, p, req, folder)
    end
  end

  defp change(conn, s, p, %{"type" => "coding_project_rename", "label" => label}, _),
    do: update(conn, s, %{p | label: label})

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
    sql = "UPDATE coding_projects SET label=?,revision=revision+1,destinations=? WHERE #{@key}"
    args = [p.label, Jason.encode!(p.destinations), s.home, s.owner, p.project_id]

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
