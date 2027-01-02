defmodule FermixCore.Memory.Repo.HarnessRunsRebuildSql do
  @moduledoc """
  Migration 91 (M135 Stage 2): `harness_runs`, the home's table of the coding runs a chat
  or a job started, takes the name of any harness. Until now the table listed the names it
  took, those of the harnesses it was made for, so each one added since would have needed a
  migration before a run of it could be stored.

  - `vendor` is any text. Which names a run may start under is `FermixCore.Coding.Harnesses`'
    to say, and `FermixCore.Harness.Ledger.admit/2` asks it before a run claims anything. A
    row that is read is not asked: it keeps the name it was stored with.
  - `rail` is one of three, `local`, `cloud` and `code`. The last is for a run that is a
    session of Code. The rails are the engine's own, so the table still holds them.

  SQLite drops or widens a CHECK only by making the table again, so that is what this does:
  every column is as it was and in its place, those that later migrations appended too, and
  every row is copied as it stands. `Memory.Repo` runs it once inside the migration's
  transaction, and puts back the indexes and triggers the store held on the table. Nothing
  else in a home's store refers to the table, so nothing else is touched.
  """

  @columns ~w(
    id vendor rail status reason cwd worktree_root lock_roots_json artifacts_dir resumable
    vendor_session_id exit_code framing_errors artifact_truncated usage_json diagnostics_tail
    origin_kind origin_session_id parent_job_id delivery_mode platform destination thread
    send_opts_json delivery_status delivery_attempts next_delivery_at last_delivery_error
    task_id task_url next_poll_at poll_deadline created_at started_at first_event_at
    last_event_at completed_at delivered_at continuation_depth client_origin_json
    vendor_config_json vendor_config_changes_json vendor_config_cleared_at
  )
  @column_list Enum.join(@columns, ", ")

  # The rebuilt table's own rule, and how a table already rebuilt is known.
  @rails "CHECK (rail IN ('local', 'cloud', 'code'))"

  @sql """
  CREATE TABLE harness_runs_91 (
    id TEXT PRIMARY KEY,
    vendor TEXT NOT NULL,
    rail TEXT NOT NULL #{@rails},
    status TEXT NOT NULL CHECK (status IN (
      'starting', 'submitting', 'running', 'polling',
      'completed', 'failed', 'blocked', 'cancelled', 'interrupted'
    )),
    reason TEXT,
    cwd TEXT NOT NULL,
    worktree_root TEXT NOT NULL,
    lock_roots_json TEXT NOT NULL,
    artifacts_dir TEXT NOT NULL,
    resumable INTEGER NOT NULL DEFAULT 1,
    vendor_session_id TEXT,
    exit_code INTEGER,
    framing_errors INTEGER NOT NULL DEFAULT 0,
    artifact_truncated INTEGER NOT NULL DEFAULT 0,
    usage_json TEXT,
    diagnostics_tail TEXT,
    origin_kind TEXT NOT NULL CHECK (origin_kind IN ('chat', 'scheduled')),
    origin_session_id TEXT NOT NULL,
    parent_job_id TEXT,
    delivery_mode TEXT NOT NULL,
    platform TEXT,
    destination TEXT,
    thread TEXT,
    send_opts_json TEXT,
    delivery_status TEXT NOT NULL DEFAULT 'pending'
      CHECK (delivery_status IN ('pending', 'delivered', 'dead_letter')),
    delivery_attempts INTEGER NOT NULL DEFAULT 0,
    next_delivery_at TEXT,
    last_delivery_error TEXT,
    task_id TEXT,
    task_url TEXT,
    next_poll_at TEXT,
    poll_deadline TEXT,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    started_at TEXT,
    first_event_at TEXT,
    last_event_at TEXT,
    completed_at TEXT,
    delivered_at TEXT,
    continuation_depth INTEGER NOT NULL DEFAULT 0,
    client_origin_json TEXT,
    vendor_config_json TEXT,
    vendor_config_changes_json TEXT,
    vendor_config_cleared_at TEXT
  );
  INSERT INTO harness_runs_91 (#{@column_list}) SELECT #{@column_list} FROM harness_runs;
  DROP TABLE harness_runs;
  ALTER TABLE harness_runs_91 RENAME TO harness_runs;
  """

  @doc """
  The table's rebuild, as `Memory.Repo` takes one: the columns the table holds before and
  after, which are the same, the words its definition holds once rebuilt, and the SQL. A
  table that holds other columns is refused there, never cut.
  """
  @spec rebuild() :: %{
          table: String.t(),
          before: [String.t()],
          after: [String.t()],
          marker: String.t(),
          sql: String.t()
        }
  def rebuild,
    do: %{table: "harness_runs", before: @columns, after: @columns, marker: @rails, sql: @sql}
end
