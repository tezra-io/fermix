defmodule FermixCore.Memory.Repo.CodingRunRenameSql do
  @moduledoc """
  Migration 90 (M135 Stage 1): one tool, `coding_run`, starts any coding harness, where
  each of two had its own. What the home stores by a tool's name for the owner names the
  one from then on, and the two names are gone. SQL over the caller's `conn`, run once
  inside the migration's transaction (`Memory.Repo`); run again, it changes nothing.

  - `scheduled_jobs.allowed_tools_json`, what a job may use: a watcher's task and its
    follow-up are jobs too. A list that named either holds the one where the first stood,
    once; any other list is not written. Such a job may start any harness there is (Decision
    9), and one that named neither still starts none.
  - `cue_watchers.follow_up_approval_digest`, the owner's Always allow, is a digest of what
    the follow-up runs, its tools among it. One that holds is bound to the renamed list; a
    stale one is left, and allows nothing as before.
  - `job_heals.tool_json`, the tool an open heal is about, which closes it once that tool
    works in a run.

  What happened before keeps the name it happened under: the snapshots, tool tallies and
  facts of past runs, closed heals and the conversation. Two stored digests of a job are
  left too, each of one question that ends by itself: a follow-up's waiting card (thirty
  minutes), whose Always allow then answers that it changed, and a waiting proposal to
  change a job (seven days), which then closes as superseded.
  """

  alias FermixCore.Memory.Repo.CuesFollowUpAllowSql
  alias FermixCore.Memory.Repo.CuesSql

  @name "coding_run"
  @old_names "('codex_run', 'claude_code_run')"

  # A list that is no JSON is no list of these, and its reader says so.
  @lists_old "EXISTS (SELECT 1 FROM json_each(CASE WHEN json_valid(allowed_tools_json) " <>
               "THEN allowed_tools_json ELSE '[]' END) WHERE value IN #{@old_names})"

  @rename_lists """
  UPDATE scheduled_jobs SET allowed_tools_json = (
    SELECT json_group_array(tool) FROM (
      SELECT CASE WHEN value IN #{@old_names} THEN '#{@name}' ELSE value END AS tool,
             MIN(key) AS place
      FROM json_each(allowed_tools_json) GROUP BY tool ORDER BY place))
  WHERE #{@lists_old}
  """

  @rename_heals """
  UPDATE job_heals SET tool_json = json_set(tool_json, '$.name', '#{@name}')
  WHERE state <> 'closed' AND
        CASE WHEN json_valid(tool_json) THEN json_extract(tool_json, '$.name') END IN #{@old_names}
  """

  @approvals """
  SELECT id, follow_up_approval_digest FROM cue_watchers
  WHERE follow_up_approval_digest IS NOT NULL
    AND follow_up_job_id IN (SELECT id FROM scheduled_jobs WHERE #{@lists_old})
  """

  @doc "Renames the two tools wherever the moduledoc lists them."
  @spec run(CuesSql.conn()) :: :ok | {:error, term()}
  def run(conn) do
    with {:ok, approvals} <- CuesSql.query_all(conn, @approvals, []),
         {:ok, held} <- held(conn, approvals, []),
         :ok <- CuesSql.execute(conn, @rename_lists, []),
         :ok <- CuesSql.execute(conn, @rename_heals, []),
         do: bind_again(conn, held)
  end

  # The watchers whose Always allow is in force: of what their follow-up runs now.
  defp held(_conn, [], held), do: {:ok, held}

  defp held(conn, [[watcher_id, approved] | rest], held) do
    case CuesFollowUpAllowSql.current_digest(conn, watcher_id) do
      {:ok, ^approved} -> held(conn, rest, [watcher_id | held])
      {:ok, _changed} -> held(conn, rest, held)
      {:error, {:corrupt, _column}} -> held(conn, rest, held)
      {:error, reason} -> {:error, reason}
    end
  end

  defp bind_again(_conn, []), do: :ok

  defp bind_again(conn, [watcher_id | rest]) do
    sql = "UPDATE cue_watchers SET follow_up_approval_digest = ? WHERE id = ?"

    with {:ok, digest} <- CuesFollowUpAllowSql.current_digest(conn, watcher_id),
         :ok <- CuesSql.execute(conn, sql, [digest, watcher_id]),
         do: bind_again(conn, rest)
  end
end
