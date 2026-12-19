defmodule FermixCore.Coding.Store.Spec do
  @moduledoc """
  The approved-specification records, run inside `Harness.MachineStore`:
  approve one file of an approved folder, and read an approval back while
  its source task still has the approved revision.
  """
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.StoreSql, as: DB

  @spec execute(term(), tuple()) :: {:ok, map()} | {:error, term()}
  def execute(conn, {:approve, s, req, rel, rev}) do
    id = Native.id()

    sql = """
    INSERT INTO coding_specs(spec_id,home,owner,project_id,folder_id,folder_revision,relative,
      source_task,source_revision,digest,actor,approved_at)
    SELECT ?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,unixepoch()
      WHERE EXISTS(SELECT 1 FROM coding_project_roots WHERE home=?2 AND owner=?3 AND folder_id=?5
      AND approved=1 AND revision=?6) AND (?8 IS NULL OR EXISTS(
      SELECT 1 FROM coding_tasks WHERE home=?2 AND owner=?3 AND task_id=?8 AND project_id=?4 AND revision=?9))
    """

    args = [
      id,
      s.home,
      s.owner,
      req["project_id"],
      req["folder_id"],
      rev,
      rel,
      req["task_id"],
      req["expected_rev"],
      req["sha256"],
      s.actor
    ]

    case DB.execute_changes(conn, sql, args) do
      {:ok, 1} ->
        {:ok, %{spec_id: id, spec_digest: req["sha256"], source_revision: req["expected_rev"]}}

      {:ok, 0} ->
        {:error, :stale_spec}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def execute(conn, {:get, s, id}) do
    sql = """
    SELECT a.project_id,a.folder_id,a.folder_revision,a.relative,a.source_task,a.source_revision,a.digest
    FROM coding_specs a LEFT JOIN coding_tasks t ON t.task_id=a.source_task
    WHERE a.home=? AND a.owner=? AND a.spec_id=?
      AND (a.source_task IS NULL OR (t.revision=a.source_revision AND t.project_id=a.project_id))
    """

    case DB.query_all(conn, sql, [s.home, s.owner, id]) do
      {:ok, [row]} ->
        {:ok,
         Map.new(
           Enum.zip(
             ~w(project_id folder_id folder_revision relative source_task source_revision digest)a,
             row
           )
         )}

      {:ok, []} ->
        {:error, :stale_spec}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
