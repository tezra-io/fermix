defmodule FermixCore.Memory.Repo do
  @moduledoc """
  SQLite-backed durable memory owner for conversation history and stored facts.
  """

  use GenServer

  require Logger

  alias Exqlite.Sqlite3
  alias FermixCore.Agents.IterationLimits
  alias FermixCore.Coding.Store.Schema, as: CodingSchema
  alias FermixCore.ComputerHistory.Spool
  alias FermixCore.Home.Candidate
  alias FermixCore.Jobs.HealDecision
  alias FermixCore.Jobs.Retry
  alias FermixCore.Memory.Config
  alias FermixCore.Memory.Repo.ChecklistsSql
  alias FermixCore.Memory.Repo.CodingRunRenameSql
  alias FermixCore.Memory.Repo.CodingSql
  alias FermixCore.Memory.Repo.ComputerHistorySql
  alias FermixCore.Memory.Repo.CuesDeliveriesSql
  alias FermixCore.Memory.Repo.CuesFilterSql
  alias FermixCore.Memory.Repo.CuesFollowUpAllowSql
  alias FermixCore.Memory.Repo.CuesFollowUpSql
  alias FermixCore.Memory.Repo.CuesMandateSql
  alias FermixCore.Memory.Repo.CuesRunsSql
  alias FermixCore.Memory.Repo.CuesSql
  alias FermixCore.Memory.Repo.CuesWatchersSql
  alias FermixCore.Memory.Repo.FtsMatch
  alias FermixCore.Memory.Repo.HarnessRunsRebuildSql
  alias FermixCore.Memory.Repo.InboundEventsSql
  alias FermixCore.Memory.Repo.JobHealsSql
  alias FermixCore.Memory.Repo.JobRetriesSql
  alias FermixCore.Memory.Repo.KeptSql
  alias FermixCore.Memory.Repo.MeetingsSql
  alias FermixCore.Memory.Repo.MobileSql
  alias FermixCore.Memory.Repo.OpenLoopReactionsSql
  alias FermixCore.Memory.Repo.OpenLoopsSql
  alias FermixCore.Memory.Repo.PhoneCallsSql
  alias FermixCore.Memory.Repo.TemporalSql
  alias FermixCore.Memory.Repo.TripsSql
  alias FermixCore.Memory.Repo.VoiceCallsSql
  alias FermixCore.Memory.Scope
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.StoreFloor
  alias FermixCore.StoreSql
  alias FermixCore.StoreTemplate
  alias FermixCore.Timeouts

  @base_migration_version 1
  @fts_migration_version 2
  @resource_migration_version 3
  @jobs_migration_version 4
  @job_expiry_migration_version 5
  @job_creator_trust_migration_version 6
  @trust_rename_migration_version 7
  @fermix_md_rename_migration_version 8
  @memory_review_migration_version 9
  @taxonomy_migration_version 10
  @trust_check_migration_version 11
  @harness_runs_migration_version 12
  @harness_continuation_migration_version 13
  @harness_client_origin_migration_version 14
  @skill_usage_migration_version 15
  @skill_curation_migration_version 16
  @temporal_events_migration_version 17
  @reminder_snooze_migration_version 18
  @event_followup_migration_version 19
  @mobile_store_migration_version 20
  @mobile_client_message_migration_version 21
  @mobile_attempt_fence_migration_version 22
  @computer_history_events_migration_version 23
  @computer_history_memories_migration_version 24
  @computer_history_state_migration_version 25
  @meetings_migration_version 26
  @computer_history_access_migration_version 27
  @computer_history_sessions_migration_version 28
  @job_run_tool_failures_migration_version 29
  @job_runs_pending_delivery_migration_version 30
  @release_wedged_jobs_migration_version 31
  @computer_history_purges_migration_version 32
  @companion_migration_version 33
  @companion_cancel_migration_version 34
  @harness_vendor_config_migration_version 35
  @mobile_media_index_migration_version 36
  @voice_calls_migration_version 37
  @voice_call_gist_taint_migration_version 38
  @phone_joins_chat_migration_version 39
  @reply_blocks_migration_version 41
  @cues_migration_version 42
  @open_loops_migration_version 43
  # 44 is reserved.
  @cue_stop_reason_migration_version 45
  @harness_continued_from_migration_version 46
  @cue_live_intake_migration_version 47
  @cue_retention_index_migration_version 48
  @open_loop_outside_content_migration_version 49
  @mobile_icon_index_migration_version 50
  @open_loop_curiosity_migration_version 51
  @mobile_uncertain_request_migration_version 52
  @channel_event_ids_migration_version 53
  @watcher_follow_up_migration_version 54
  @cue_delivery_window_index_migration_version 55
  @checklists_migration_version 56
  @checklist_edits_migration_version 57
  @follow_up_always_allow_migration_version 58
  @computer_history_machines_migration_version 59
  @computer_history_reports_migration_version 60
  @computer_history_home_migration_version 61
  @checklist_edit_kinds_migration_version 62
  @trips_migration_version 63
  @trip_near_migration_version 64
  @trip_waits_migration_version 65
  @trip_towns_migration_version 66
  @phone_calls_migration_version 67
  @phone_call_ledger_migration_version 68
  @job_run_facts_migration_version 69
  @job_retries_migration_version 70
  @job_heals_migration_version 71
  @job_heal_diagnosis_migration_version 72
  @job_run_tally_migration_version 73
  @job_heal_answer_migration_version 74
  @owner_hours_index_migration_version 75
  @job_heal_card_migration_version 76
  @phone_call_finished_migration_version 77
  @mobile_push_cursor_migration_version 78
  @coding_home_migration_version 79
  @coding_routes_version 80
  @coding_sharing_version 81
  @coding_recall_version 82
  @coding_notifications_version 83
  @coding_stop_routes_version 84
  @coding_deferral_version 85
  @store_floor_migration_version 86
  @coding_inbox_version 87
  @coding_project_status_version 88
  @coding_settled_version 89
  @coding_run_rename_migration_version 90
  @harness_runs_rebuild_migration_version 91

  # Every migration's floor (`StoreFloor`): the migration an engine must know
  # to read this store once it ran, or 0 when an older engine reads past it.
  # A new migration adds its row here (`store_floor_test.exs` fails on one
  # recorded without it). 1-78 ran before stores had a floor, and every engine
  # that checks a floor knows them all, so a floor naming one would refuse no
  # engine. 79-85 (M61) add Code's home tables, with their own indexes and
  # triggers, and columns on those same tables; no engine from before them
  # reads a coding_ table, so it reads past them all. 86 makes the floor table
  # itself, which no older engine reads. 87 (M61, "Since you left") adds two
  # columns, indexes and triggers to 79's notices and a table of its own; it
  # first ships with 79, so no released engine writes a notice without them.
  # 88 (M125) drops the tables of the summaries a model wrote, which first
  # ship with it too, and adds the recaps and a project's own column with a
  # default: no released engine asks for what it drops.
  # 89 (M125) adds what came out of a session and how often recaps were dropped,
  # two tables with their triggers that an engine without them never reads, and
  # a column with a default.
  # 90 (M135) writes the one coding-run tool's name for the two it replaced in what
  # a job may use. An engine without it reads every row as ever: a run of such a job
  # fails there and says which tool it lacks, as it does for any tool that is gone.
  # 91 (M135) makes the table of coding runs again, its rows and columns as they were,
  # so that it takes any harness's name and a third rail. An engine without it writes
  # only what the table still takes. It lists, reads and delivers a run of a harness it
  # does not know under its stored name. When it starts it ends an active one on a rail
  # it knows, and leaves one on `code` as it is, with a line in its log, for a newer
  # engine to end.
  @migration_floors Map.new(Enum.to_list(1..39) ++ [41, 42, 43] ++ Enum.to_list(45..91), &{&1, 0})
  @known_migrations @migration_floors |> Map.keys() |> Enum.sort()
  @sqlite_open_intent :readwritecreate

  # Every read of a table names its columns, in the order its row reader takes
  # them, so a column a later migration adds is read past and never shifts the
  # fields after it. An engine that read a whole row by position broke on every
  # added column, which is what made each additive migration unsafe to roll back
  # (`FermixCore.Memory.NamedColumnsTest` holds that no read selects a star).
  @message_columns ~w(
    id agent_id owner_id channel chat_id thread_scope sender role kind content metadata_json
    created_at
  )
  @memory_columns ~w(
    id agent_id owner_id scope_type scope_id category key value confidence promote_target
    source_message_id created_at updated_at source_id source_type source_name
    source_description session_id run_id archived_at archived_by archive_reason
  )
  @memory_review_state_columns ~w(
    agent_id owner_id channel chat_id thread_scope last_reviewed_message_id last_reviewed_at
    last_review_started_at last_review_completed_at last_review_status last_review_failed_at
    failure_count updated_at
  )
  @skill_usage_columns ~w(skill_name views runs last_used_at)
  @skill_curation_state_columns ~w(
    id last_cycle_at retry_at claimed_at status last_status updated_at
  )
  @skill_curation_proposal_columns ~w(
    id token cycle_session_id kind skill_name task_signature summary outline_json
    evidence_json status deferred_cycles disposition_cleared_at origin_channel origin_chat_id
    created_at actioned_at
  )
  @skill_curation_ledger_columns ~w(
    id skill_name task_signature status created_proposal_id created_at last_updated_at
    archived_at archive_path
  )
  @resource_columns ~w(
    id agent_id resource_type scope_id resource_path current_revision created_at updated_at
  )
  @resource_revision_columns ~w(
    id agent_id resource_type scope_id revision parent_revision content_hash content byte_size
    mutation_source provenance_json created_at
  )
  @scheduled_job_columns ~w(
    id name description schedule_kind schedule_expr timezone next_run_at task_prompt
    skill_name session_mode provider model max_iterations timeout_seconds
    inactivity_timeout_seconds capability_policy_json allowed_tools_json memory_source_id
    memory_read_scopes_json memory_write_scope main_visible delivery_mode delivery_target_json
    silent_marker enabled state last_run_at last_status last_error created_by_agent_id
    created_by_session_id created_at updated_at expires_at created_by_channel created_by_trust
  )
  @job_run_columns ~w(
    id job_id session_id trigger status claimed_at started_at completed_at prompt_snapshot
    job_config_snapshot_json capability_policy_snapshot_json output_ref final_response error
    delivery_status delivery_error iterations token_usage_json latency_json created_at
    updated_at tool_failures tools_started_at cue_delivery_id
  )
  @harness_run_columns ~w(
    id vendor rail status reason cwd worktree_root lock_roots_json artifacts_dir resumable
    vendor_session_id exit_code framing_errors artifact_truncated usage_json diagnostics_tail
    origin_kind origin_session_id parent_job_id delivery_mode platform destination thread
    send_opts_json delivery_status delivery_attempts next_delivery_at last_delivery_error
    task_id task_url next_poll_at poll_deadline created_at started_at first_event_at
    last_event_at completed_at delivered_at continuation_depth client_origin_json
    vendor_config_json vendor_config_changes_json vendor_config_cleared_at
  )
  @memory_source_columns ~w(
    id source_type name description owner_agent_id visibility schedule_summary status
    last_run_at last_status memory_scope output_scope metadata_json created_at updated_at
  )

  @message_column_list Enum.join(@message_columns, ", ")
  @memory_column_list Enum.join(@memory_columns, ", ")
  @memory_review_state_column_list Enum.join(@memory_review_state_columns, ", ")
  @skill_usage_column_list Enum.join(@skill_usage_columns, ", ")
  @skill_curation_state_column_list Enum.join(@skill_curation_state_columns, ", ")
  @skill_curation_proposal_column_list Enum.join(@skill_curation_proposal_columns, ", ")
  @skill_curation_ledger_column_list Enum.join(@skill_curation_ledger_columns, ", ")
  @resource_column_list Enum.join(@resource_columns, ", ")
  @resource_revision_column_list Enum.join(@resource_revision_columns, ", ")
  @scheduled_job_column_list Enum.join(@scheduled_job_columns, ", ")
  @job_run_column_list Enum.join(@job_run_columns, ", ")
  @harness_run_column_list Enum.join(@harness_run_columns, ", ")
  @memory_source_column_list Enum.join(@memory_source_columns, ", ")
  @job_run_column_list_r Enum.map_join(@job_run_columns, ", ", &("r." <> &1))
  @job_run_column_list_runs Enum.map_join(@job_run_columns, ", ", &("runs." <> &1))
  @scheduled_job_column_list_j Enum.map_join(@scheduled_job_columns, ", ", &("j." <> &1))
  @memory_column_list_memories Enum.map_join(@memory_columns, ", ", &("memories." <> &1))
  @message_column_list_messages Enum.map_join(@message_columns, ", ", &("messages." <> &1))

  # The home's requests about notes from every machine (M97 §8), all served by
  # `computer_history_home/3`.
  @computer_history_home_ops [
    :insert_note,
    :noted,
    :reaching_intervals,
    :intervals_after,
    :record_submission,
    :record_delivered,
    :request_off,
    :clear_off,
    :record_report,
    :computer_rows,
    :notes_by_computer,
    :purge_notes,
    :pause_window,
    :prune_home_intervals,
    :home_token
  ]

  # The cue SQL modules (M60), one per lane, all served by `cues_call/3`.
  @cue_sql_modules [
    CuesSql,
    CuesWatchersSql,
    CuesFilterSql,
    CuesRunsSql,
    CuesDeliveriesSql,
    CuesMandateSql,
    CuesFollowUpSql,
    CuesFollowUpAllowSql
  ]

  @base_schema_sql """
  CREATE TABLE IF NOT EXISTS messages (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    agent_id TEXT NOT NULL DEFAULT 'main',
    owner_id TEXT NOT NULL DEFAULT 'default',
    channel TEXT NOT NULL,
    chat_id TEXT NOT NULL,
    thread_scope TEXT NOT NULL DEFAULT 'root',
    sender TEXT NOT NULL,
    role TEXT NOT NULL,
    kind TEXT NOT NULL DEFAULT 'chat_message',
    content TEXT NOT NULL,
    metadata_json TEXT,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
  );
  CREATE INDEX IF NOT EXISTS idx_messages_conversation
    ON messages(agent_id, channel, chat_id, thread_scope, created_at, id);

  CREATE TABLE IF NOT EXISTS memories (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    agent_id TEXT NOT NULL DEFAULT 'main',
    owner_id TEXT NOT NULL DEFAULT 'default',
    scope_type TEXT NOT NULL,
    scope_id TEXT NOT NULL,
    category TEXT NOT NULL,
    key TEXT NOT NULL,
    value TEXT NOT NULL,
    confidence REAL NOT NULL DEFAULT 1.0,
    promote_target TEXT NOT NULL DEFAULT 'none',
    source_message_id INTEGER REFERENCES messages(id),
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
  );
  CREATE UNIQUE INDEX IF NOT EXISTS idx_memories_scope_key
    ON memories(agent_id, owner_id, scope_type, scope_id, key);
  """

  @fts_schema_sql """
  CREATE VIRTUAL TABLE IF NOT EXISTS memories_fts
  USING fts5(category, key, value, content=memories, content_rowid=id);

  CREATE TRIGGER IF NOT EXISTS memories_ai AFTER INSERT ON memories BEGIN
    INSERT INTO memories_fts(rowid, category, key, value)
    VALUES (new.id, new.category, new.key, new.value);
  END;

  CREATE TRIGGER IF NOT EXISTS memories_ad AFTER DELETE ON memories BEGIN
    INSERT INTO memories_fts(memories_fts, rowid, category, key, value)
    VALUES('delete', old.id, old.category, old.key, old.value);
  END;

  CREATE TRIGGER IF NOT EXISTS memories_au AFTER UPDATE ON memories BEGIN
    INSERT INTO memories_fts(memories_fts, rowid, category, key, value)
    VALUES('delete', old.id, old.category, old.key, old.value);
    INSERT INTO memories_fts(rowid, category, key, value)
    VALUES (new.id, new.category, new.key, new.value);
  END;

  CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts
  USING fts5(role, kind, content, content=messages, content_rowid=id);

  CREATE TRIGGER IF NOT EXISTS messages_ai AFTER INSERT ON messages BEGIN
    INSERT INTO messages_fts(rowid, role, kind, content)
    VALUES (new.id, new.role, new.kind, new.content);
  END;

  CREATE TRIGGER IF NOT EXISTS messages_ad AFTER DELETE ON messages BEGIN
    INSERT INTO messages_fts(messages_fts, rowid, role, kind, content)
    VALUES('delete', old.id, old.role, old.kind, old.content);
  END;

  CREATE TRIGGER IF NOT EXISTS messages_au AFTER UPDATE ON messages BEGIN
    INSERT INTO messages_fts(messages_fts, rowid, role, kind, content)
    VALUES('delete', old.id, old.role, old.kind, old.content);
    INSERT INTO messages_fts(rowid, role, kind, content)
    VALUES (new.id, new.role, new.kind, new.content);
  END;
  """

  @resource_schema_sql """
  CREATE TABLE IF NOT EXISTS resources (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    agent_id TEXT NOT NULL DEFAULT 'main',
    resource_type TEXT NOT NULL,
    scope_id TEXT NOT NULL DEFAULT 'global',
    resource_path TEXT,
    current_revision INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
  );

  CREATE UNIQUE INDEX IF NOT EXISTS idx_resources_type_scope
    ON resources(agent_id, resource_type, scope_id);

  CREATE TABLE IF NOT EXISTS resource_revisions (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    agent_id TEXT NOT NULL DEFAULT 'main',
    resource_type TEXT NOT NULL,
    scope_id TEXT NOT NULL DEFAULT 'global',
    revision INTEGER NOT NULL,
    parent_revision INTEGER,
    content_hash TEXT NOT NULL,
    content TEXT NOT NULL,
    byte_size INTEGER NOT NULL,
    mutation_source TEXT NOT NULL,
    provenance_json TEXT,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
  );

  CREATE UNIQUE INDEX IF NOT EXISTS idx_revisions_resource_version
    ON resource_revisions(agent_id, resource_type, scope_id, revision);

  CREATE INDEX IF NOT EXISTS idx_revisions_latest
    ON resource_revisions(agent_id, resource_type, scope_id, created_at DESC);
  """

  @jobs_schema_sql_template """
  ALTER TABLE memories ADD COLUMN source_id TEXT;
  ALTER TABLE memories ADD COLUMN source_type TEXT;
  ALTER TABLE memories ADD COLUMN source_name TEXT;
  ALTER TABLE memories ADD COLUMN source_description TEXT;
  ALTER TABLE memories ADD COLUMN session_id TEXT;
  ALTER TABLE memories ADD COLUMN run_id TEXT;

  CREATE TABLE IF NOT EXISTS scheduled_jobs (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    description TEXT,
    schedule_kind TEXT NOT NULL,
    schedule_expr TEXT NOT NULL,
    timezone TEXT NOT NULL,
    next_run_at TEXT,
    task_prompt TEXT NOT NULL,
    skill_name TEXT,
    session_mode TEXT NOT NULL DEFAULT 'isolated',
    provider TEXT,
    model TEXT,
    max_iterations INTEGER NOT NULL DEFAULT {{max_iterations_default}},
    timeout_seconds INTEGER,
    inactivity_timeout_seconds INTEGER,
    capability_policy_json TEXT,
    allowed_tools_json TEXT,
    memory_source_id TEXT NOT NULL REFERENCES memory_sources(id) ON DELETE RESTRICT,
    memory_read_scopes_json TEXT,
    memory_write_scope TEXT,
    main_visible INTEGER NOT NULL DEFAULT 1,
    delivery_mode TEXT NOT NULL DEFAULT 'none',
    delivery_target_json TEXT,
    silent_marker TEXT NOT NULL DEFAULT '[SILENT]',
    enabled INTEGER NOT NULL DEFAULT 1,
    state TEXT NOT NULL DEFAULT 'scheduled',
    last_run_at TEXT,
    last_status TEXT,
    last_error TEXT,
    created_by_agent_id TEXT NOT NULL DEFAULT 'main',
    created_by_session_id TEXT,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
  );

  CREATE INDEX IF NOT EXISTS idx_scheduled_jobs_state_next_run
    ON scheduled_jobs(enabled, state, next_run_at);
  CREATE INDEX IF NOT EXISTS idx_scheduled_jobs_creator_state
    ON scheduled_jobs(created_by_agent_id, state);

  CREATE TABLE IF NOT EXISTS job_runs (
    id TEXT PRIMARY KEY,
    job_id TEXT NOT NULL REFERENCES scheduled_jobs(id) ON DELETE CASCADE,
    session_id TEXT NOT NULL,
    trigger TEXT NOT NULL,
    status TEXT NOT NULL,
    claimed_at TEXT,
    started_at TEXT,
    completed_at TEXT,
    prompt_snapshot TEXT,
    job_config_snapshot_json TEXT,
    capability_policy_snapshot_json TEXT,
    output_ref TEXT,
    final_response TEXT,
    error TEXT,
    delivery_status TEXT NOT NULL DEFAULT 'none',
    delivery_error TEXT,
    iterations INTEGER,
    token_usage_json TEXT,
    latency_json TEXT,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
  );

  CREATE INDEX IF NOT EXISTS idx_job_runs_job_created
    ON job_runs(job_id, created_at DESC);
  CREATE INDEX IF NOT EXISTS idx_job_runs_status_created
    ON job_runs(status, created_at DESC);

  CREATE TABLE IF NOT EXISTS memory_sources (
    id TEXT PRIMARY KEY,
    source_type TEXT NOT NULL,
    name TEXT NOT NULL,
    description TEXT,
    owner_agent_id TEXT NOT NULL DEFAULT 'main',
    visibility TEXT NOT NULL DEFAULT 'main_visible',
    schedule_summary TEXT,
    status TEXT NOT NULL DEFAULT 'enabled',
    last_run_at TEXT,
    last_status TEXT,
    memory_scope TEXT NOT NULL,
    output_scope TEXT,
    metadata_json TEXT,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
  );

  CREATE INDEX IF NOT EXISTS idx_memory_sources_owner_visibility
    ON memory_sources(owner_agent_id, visibility, status);
  """

  @job_expiry_schema_sql """
  ALTER TABLE scheduled_jobs ADD COLUMN expires_at TEXT;
  CREATE INDEX IF NOT EXISTS idx_scheduled_jobs_expires_at
    ON scheduled_jobs(enabled, state, expires_at);
  """

  # Audit F-08: capture the channel + trust the job was created from so the
  # runner can intersect any stored capability_policy with the creator's
  # ceiling at run time. Existing rows get NULL channel and "core" trust —
  # legacy jobs run with full main-agent surface (their original semantics)
  # until they are recreated; new jobs created from remote channels are
  # scoped at creation.
  @job_creator_trust_schema_sql """
  ALTER TABLE scheduled_jobs ADD COLUMN created_by_channel TEXT;
  ALTER TABLE scheduled_jobs ADD COLUMN created_by_trust TEXT NOT NULL DEFAULT 'core';
  """

  # Trust vocabulary collapse: `:owner_remote`, `:local`, and `:core`
  # all merge into `:operator` (the human owner's surface);
  # `:third_party` is renamed to `:guest`. Existing scheduled job rows
  # are rewritten in place so the runner's `effective_trust/1` only
  # needs to recognise the new strings.
  @trust_rename_schema_sql """
  UPDATE scheduled_jobs SET created_by_trust = 'operator'
    WHERE created_by_trust IN ('owner_remote', 'local', 'core');
  UPDATE scheduled_jobs SET created_by_trust = 'guest'
    WHERE created_by_trust = 'third_party';
  """

  # A completed run's `status` says the loop finished, not that its tools
  # worked. The count of tool calls that returned an error rides beside it, so a
  # run that reported itself blocked is visible without failing every run that
  # met a recoverable tool error. NULL on rows written before the column existed.
  @job_run_tool_failures_schema_sql """
  ALTER TABLE job_runs ADD COLUMN tool_failures INTEGER;
  """

  # M106 §5.1: a failed run's kind (`Jobs.Failure`) and its tool timeline (each
  # call's name, plugin, duration and outcome, as JSON), one row per run that
  # has either. A table of its own and not columns on `job_runs`: an engine at
  # the current home format reads `job_runs` with `SELECT *` into a fixed
  # number of fields, so the run row keeps its width. A row goes with its run
  # by cascade.
  @job_run_facts_schema_sql """
  CREATE TABLE IF NOT EXISTS job_run_facts (
    run_id TEXT PRIMARY KEY REFERENCES job_runs(id) ON DELETE CASCADE,
    failure_kind TEXT,
    tool_timeline_json TEXT
  );
  """

  # M106 §6: a run's tool tally (each tool it called, its calls that succeeded,
  # failed or never finished, its plugin and its last error's words, as JSON),
  # a whole-run fact the trigger for a run that ended ok without working reads,
  # added to `job_run_facts` after 72. NULL on a run written before it.
  @job_run_tally_columns %{
    before: ~w(run_id failure_kind tool_timeline_json),
    after: ~w(run_id failure_kind tool_timeline_json tool_tally_json),
    sql: "ALTER TABLE job_run_facts ADD COLUMN tool_tally_json TEXT;"
  }

  # The earliest of a job's next run, expiry and retry (M106 §5.3), for the due
  # scan's and the timer's order; `~` sorts after every timestamp.
  @earliest_wakeup_sql "min(coalesce(j.next_run_at, '~'), coalesce(j.expires_at, '~'), " <>
                         "coalesce(r.retry_at, '~'))"

  # A run row and its facts: `job_runs` by its own columns, in the order
  # `job_run_row/1` reads them, then the facts by name, so a column a later
  # migration adds to `job_run_facts` is read past.
  @job_run_select """
  SELECT #{@job_run_column_list_r}, f.failure_kind, f.tool_timeline_json, f.tool_tally_json
  FROM job_runs r
  LEFT JOIN job_run_facts f ON f.run_id = r.id
  """

  # The Scheduler's reconcile pass reads every run whose delivery is still
  # pending, at boot and every 60 s, and job_runs is never pruned. A partial
  # index keeps that read to the pending rows instead of the whole run history.
  @job_runs_pending_delivery_schema_sql """
  CREATE INDEX IF NOT EXISTS idx_job_runs_pending_delivery
    ON job_runs(created_at) WHERE delivery_status = 'pending';
  """

  # One-time repair of the wedge `settle_job_run/3` closes. Before it, a run's
  # final write and its job's release were separate writes, and a crash between
  # them left the job `running` with no active run: no due scan, timer or
  # reconcile pass ever touched it again. Each is released as its settle would:
  # a one-off its claim consumed (next_run_at cleared) is `completed` and
  # disabled, any other job goes back to `scheduled`. A job whose run is still
  # queued/running keeps its claim; the boot reconcile settles that run.
  @release_wedged_jobs_sql """
  UPDATE scheduled_jobs
  SET state = CASE WHEN schedule_kind = 'once' AND next_run_at IS NULL THEN 'completed'
                   ELSE 'scheduled' END,
      enabled = CASE WHEN schedule_kind = 'once' AND next_run_at IS NULL THEN 0 ELSE enabled END,
      updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
  WHERE state = 'running'
    AND NOT EXISTS (
      SELECT 1 FROM job_runs
      WHERE job_runs.job_id = scheduled_jobs.id
        AND job_runs.status IN ('queued', 'running')
    );
  """

  # One-time move of the phone's agent history into the Mac's chat (M56 D9):
  # from this release the phone's turns run in `{"companion", "main", :root}`,
  # so every row it kept under `{"mobile", "main", :root}` joins that
  # conversation. A row keeps its id and its time, and a history is read in
  # time order (`created_at`, then `id`), so the two transports' rows
  # interleave as they were said; the review reads by id, which grows with
  # time, so it sees them in the same order. The conversation's review state
  # is one cursor: where both exist, the one further ahead is kept, so the
  # review never re-reads the other's history from where it lagged (at its
  # 40 messages a run that would hold it back as long as the lag), and a
  # phone that lagged has its messages between the two cursors left
  # unreviewed. Checkpoint resources stay under their old scope: they are
  # audit records nothing reads back, and the summaries they record are rows
  # of the history that moves. Core names both conversations here as the
  # stored data it rewrites, once; routing never spells either.
  @phone_joins_chat_sql """
  DELETE FROM memory_review_state
  WHERE channel = 'companion' AND chat_id = 'main' AND thread_scope = 'root'
    AND EXISTS (
      SELECT 1 FROM memory_review_state AS phone
      WHERE phone.agent_id = memory_review_state.agent_id
        AND phone.owner_id = memory_review_state.owner_id
        AND phone.channel = 'mobile' AND phone.chat_id = 'main'
        AND phone.thread_scope = 'root'
        AND COALESCE(phone.last_reviewed_message_id, 0) >
            COALESCE(memory_review_state.last_reviewed_message_id, 0)
    );
  DELETE FROM memory_review_state
  WHERE channel = 'mobile' AND chat_id = 'main' AND thread_scope = 'root'
    AND EXISTS (
      SELECT 1 FROM memory_review_state AS chat
      WHERE chat.agent_id = memory_review_state.agent_id
        AND chat.owner_id = memory_review_state.owner_id
        AND chat.channel = 'companion' AND chat.chat_id = 'main'
        AND chat.thread_scope = 'root'
    );
  UPDATE memory_review_state SET channel = 'companion'
  WHERE channel = 'mobile' AND chat_id = 'main' AND thread_scope = 'root';
  UPDATE messages SET channel = 'companion'
  WHERE channel = 'mobile' AND chat_id = 'main' AND thread_scope = 'root';
  """

  # Prompt-resource rename: the agent operating-rules file moved from
  # `AGENTS.md` to `FERMIX.md` to avoid collision with the workspace
  # `AGENTS.md` convention. Existing resource rows and revision history are
  # rewritten in place so versioning continues unbroken. The stored
  # `resource_path` basename is rewritten too (both basenames are 9 chars):
  # `BootstrapRename` renames the file with identical content, so the loader's
  # next commit returns `:unchanged` and skips the resource upsert — leaving a
  # stale `AGENTS.md` path that `Registry.rollback/5` would resolve and recreate
  # on disk. The on-disk file rename is handled separately by `BootstrapRename`.
  @fermix_md_rename_schema_sql """
  UPDATE resources SET resource_type = 'fermix_md' WHERE resource_type = 'agents_md';
  UPDATE resource_revisions SET resource_type = 'fermix_md' WHERE resource_type = 'agents_md';
  UPDATE resources
    SET resource_path = substr(resource_path, 1, length(resource_path) - 9) || 'FERMIX.md'
    WHERE resource_type = 'fermix_md' AND resource_path LIKE '%/AGENTS.md';
  """

  # Memory taxonomy redesign: the category vocabulary moved to a general-assistant
  # spine. Existing rows are rewritten in place — `project`/`environment` fold
  # into `context`, `instruction`/`correction` fold into `directive` — preserving
  # each row's promote_target (both predecessor and successor resolve to the same
  # prompt file). `episode` is retired: those rows are tombstoned rather than
  # deleted, so a misclassification can still be restored. The UPDATE triggers
  # keep the FTS mirror consistent; `key`/scope are untouched, so the
  # scope-key UNIQUE index is never violated. Conversation-cache `fact` rows are
  # a separate namespace and intentionally left alone.
  @taxonomy_schema_sql """
  UPDATE memories SET category = 'context'
    WHERE category IN ('project', 'environment');
  UPDATE memories SET category = 'directive'
    WHERE category IN ('instruction', 'correction');
  UPDATE memories
    SET archived_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
        archived_by = 'taxonomy_migration',
        archive_reason = 'retired_category:episode',
        updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
    WHERE category = 'episode' AND archived_at IS NULL;
  """

  # Trust vocabulary is now enforced by the schema. The `created_by_trust`
  # column still carried `NOT NULL DEFAULT 'core'` with no CHECK, so a
  # rolled-back binary (or any stray writer) could mint an out-of-vocabulary
  # row that the runner's raising `effective_trust/1` would brick at run time.
  # The standard SQLite 12-step rebuild drops the column default and adds a
  # CHECK constraint, rewriting the last `'core'` rows (minted since the v7
  # rename) to `'operator'` in the copy. Foreign keys are disabled around the
  # rebuild so dropping the parent `scheduled_jobs` does not cascade-delete
  # `job_runs`; the copy preserves every id, so integrity holds. The column
  # order matches the pre-rebuild table exactly, keeping `SELECT *` reads
  # (`scheduled_job_row/1`) unaffected.
  @trust_check_schema_sql_template """
  CREATE TABLE scheduled_jobs_new (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    description TEXT,
    schedule_kind TEXT NOT NULL,
    schedule_expr TEXT NOT NULL,
    timezone TEXT NOT NULL,
    next_run_at TEXT,
    task_prompt TEXT NOT NULL,
    skill_name TEXT,
    session_mode TEXT NOT NULL DEFAULT 'isolated',
    provider TEXT,
    model TEXT,
    max_iterations INTEGER NOT NULL DEFAULT {{max_iterations_default}},
    timeout_seconds INTEGER,
    inactivity_timeout_seconds INTEGER,
    capability_policy_json TEXT,
    allowed_tools_json TEXT,
    memory_source_id TEXT NOT NULL REFERENCES memory_sources(id) ON DELETE RESTRICT,
    memory_read_scopes_json TEXT,
    memory_write_scope TEXT,
    main_visible INTEGER NOT NULL DEFAULT 1,
    delivery_mode TEXT NOT NULL DEFAULT 'none',
    delivery_target_json TEXT,
    silent_marker TEXT NOT NULL DEFAULT '[SILENT]',
    enabled INTEGER NOT NULL DEFAULT 1,
    state TEXT NOT NULL DEFAULT 'scheduled',
    last_run_at TEXT,
    last_status TEXT,
    last_error TEXT,
    created_by_agent_id TEXT NOT NULL DEFAULT 'main',
    created_by_session_id TEXT,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    expires_at TEXT,
    created_by_channel TEXT,
    created_by_trust TEXT NOT NULL CHECK (created_by_trust IN ('operator', 'guest'))
  );

  INSERT INTO scheduled_jobs_new
  SELECT
    id, name, description, schedule_kind, schedule_expr, timezone, next_run_at,
    task_prompt, skill_name, session_mode, provider, model, max_iterations,
    timeout_seconds, inactivity_timeout_seconds, capability_policy_json,
    allowed_tools_json, memory_source_id, memory_read_scopes_json,
    memory_write_scope, main_visible, delivery_mode, delivery_target_json,
    silent_marker, enabled, state, last_run_at, last_status, last_error,
    created_by_agent_id, created_by_session_id, created_at, updated_at,
    expires_at, created_by_channel,
    CASE WHEN created_by_trust = 'core' THEN 'operator' ELSE created_by_trust END
  FROM scheduled_jobs;

  DROP TABLE scheduled_jobs;
  ALTER TABLE scheduled_jobs_new RENAME TO scheduled_jobs;

  CREATE INDEX IF NOT EXISTS idx_scheduled_jobs_state_next_run
    ON scheduled_jobs(enabled, state, next_run_at);
  CREATE INDEX IF NOT EXISTS idx_scheduled_jobs_creator_state
    ON scheduled_jobs(created_by_agent_id, state);
  CREATE INDEX IF NOT EXISTS idx_scheduled_jobs_expires_at
    ON scheduled_jobs(enabled, state, expires_at);
  """

  @memory_review_schema_sql """
  ALTER TABLE memories ADD COLUMN archived_at TEXT;
  ALTER TABLE memories ADD COLUMN archived_by TEXT;
  ALTER TABLE memories ADD COLUMN archive_reason TEXT;

  CREATE TABLE IF NOT EXISTS memory_review_state (
    agent_id TEXT NOT NULL,
    owner_id TEXT NOT NULL,
    channel TEXT NOT NULL,
    chat_id TEXT NOT NULL,
    thread_scope TEXT NOT NULL,
    last_reviewed_message_id INTEGER,
    last_reviewed_at TEXT,
    last_review_started_at TEXT,
    last_review_completed_at TEXT,
    last_review_status TEXT,
    last_review_failed_at TEXT,
    failure_count INTEGER NOT NULL DEFAULT 0,
    updated_at TEXT NOT NULL,
    PRIMARY KEY (agent_id, owner_id, channel, chat_id, thread_scope)
  );

  CREATE INDEX IF NOT EXISTS idx_messages_review_tail
    ON messages(agent_id, owner_id, channel, chat_id, thread_scope, role, id);
  """

  @harness_runs_schema_sql """
  CREATE TABLE IF NOT EXISTS harness_runs (
    id TEXT PRIMARY KEY,
    vendor TEXT NOT NULL CHECK (vendor IN ('codex', 'claude', 'codex_cloud')),
    rail TEXT NOT NULL CHECK (rail IN ('local', 'cloud')),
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
    delivered_at TEXT
  );

  CREATE INDEX IF NOT EXISTS idx_harness_runs_status
    ON harness_runs(status, created_at DESC);
  CREATE INDEX IF NOT EXISTS idx_harness_runs_delivery_status
    ON harness_runs(delivery_status, created_at DESC);
  """

  # Completion-continuation chain depth (CODING_HARNESS_ORCHESTRATION §23.2): the
  # depth of the turn that launched the run (0 for an owner-typed request), read
  # at terminalization to bound the chain. Appended by ALTER so a migrated and a
  # freshly created database share one column order (`SELECT *` is positional).
  @harness_continuation_schema_sql """
  ALTER TABLE harness_runs ADD COLUMN continuation_depth INTEGER NOT NULL DEFAULT 0;
  """

  # The launching client's origin snapshot for a client-owned surface
  # (MILESTONE_29_ACP_AGENT_SURFACE §17.4): `{identity, cwd, reply_context}`,
  # frozen at launch so a continuation minutes later rebuilds the turn env from
  # the durable identity record instead of a session that no longer exists.
  # Appended by ALTER for the same reason `continuation_depth` was: a migrated and
  # a freshly created database must share one column order (`SELECT *` is
  # positional), and these are exactly the rows a continuation reads.
  @harness_client_origin_schema_sql """
  ALTER TABLE harness_runs ADD COLUMN client_origin_json TEXT;
  """

  # The repo-local vendor config a coding CLI runs at launch (GAP3-1,
  # `Harness.VendorConfig`): the fingerprint admission takes before the child
  # spawns, what the terminal pass found changed, and when that change was
  # resolved (acknowledged, reverted or committed). Appended by ALTER for the
  # positional-read reason `client_origin_json` was.
  @harness_vendor_config_schema_sql """
  ALTER TABLE harness_runs ADD COLUMN vendor_config_json TEXT;
  ALTER TABLE harness_runs ADD COLUMN vendor_config_changes_json TEXT;
  ALTER TABLE harness_runs ADD COLUMN vendor_config_cleared_at TEXT;
  """

  # The finished run whose follow-up turn started a run (a coding-run chain,
  # `Capabilities.AccessGate`): the gate continues each finished run as one run
  # at most, which only a durable link from the child can say across resumes
  # and restarts. A table beside `harness_runs`, as migration 41 put a reply's
  # blocks beside the timeline: `harness_runs` rows are read positionally
  # (`SELECT *`), so a new column there would break every row for an engine
  # rolled back to before this one. One row per child; the parent is indexed,
  # since the gate asks for a run's children. Not unique: a blocked row may
  # name the same parent.
  @harness_continued_from_schema_sql """
  CREATE TABLE IF NOT EXISTS harness_run_continuations (
    run_id TEXT PRIMARY KEY,
    continued_from_run_id TEXT NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_harness_run_continuations_parent
    ON harness_run_continuations(continued_from_run_id);
  """

  # Durable counts-only skill-usage counters (MILESTONE_26_SKILL_CURATION §6.9):
  # one row per skill, upserted on skill_view/skill_run, bounded by the skill
  # inventory by construction. No content is stored — staleness is a counter
  # question, never a content question.
  @skill_usage_schema_sql """
  CREATE TABLE IF NOT EXISTS skill_usage (
    skill_name TEXT PRIMARY KEY,
    views INTEGER NOT NULL DEFAULT 0,
    runs INTEGER NOT NULL DEFAULT 0,
    last_used_at TEXT
  );
  """

  # Skill-curation durable state (MILESTONE_26_SKILL_CURATION §7): a singleton
  # scheduler-state row, tokenized proposals whose rows are the only signature
  # state (dispositions are derived, never stored twice), and the authoritative
  # ledger of curation-created skills. Status vocabularies are enforced in the
  # schema (harness_runs precedent).
  @skill_curation_schema_sql """
  CREATE TABLE IF NOT EXISTS skill_curation_state (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    last_cycle_at TEXT,
    retry_at TEXT,
    claimed_at TEXT,
    status TEXT NOT NULL DEFAULT 'idle' CHECK (status IN ('idle', 'running')),
    last_status TEXT,
    updated_at TEXT NOT NULL
  );

  CREATE TABLE IF NOT EXISTS skill_curation_proposals (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    token TEXT NOT NULL UNIQUE,
    cycle_session_id TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('new_skill', 'update_skill', 'archive_skill')),
    skill_name TEXT NOT NULL,
    task_signature TEXT NOT NULL,
    summary TEXT NOT NULL,
    outline_json TEXT,
    evidence_json TEXT,
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN (
      'pending', 'deferred', 'approved', 'declined', 'expired', 'failed'
    )),
    deferred_cycles INTEGER NOT NULL DEFAULT 0,
    disposition_cleared_at TEXT,
    origin_channel TEXT,
    origin_chat_id TEXT,
    created_at TEXT NOT NULL,
    actioned_at TEXT
  );
  CREATE INDEX IF NOT EXISTS idx_scp_signature ON skill_curation_proposals(task_signature);
  CREATE INDEX IF NOT EXISTS idx_scp_status ON skill_curation_proposals(status);

  CREATE TABLE IF NOT EXISTS skill_curation_ledger (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    skill_name TEXT NOT NULL UNIQUE,
    task_signature TEXT NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('creating', 'active', 'archived')),
    created_proposal_id INTEGER NOT NULL,
    created_at TEXT NOT NULL,
    last_updated_at TEXT,
    archived_at TEXT,
    archive_path TEXT
  );
  """

  # Settable-column allowlists for the skill-curation partial updates; an
  # unknown key raises in the CALLER (public function), never inside the
  # single-writer server.
  @skill_curation_state_timestamp_cols [:last_cycle_at, :retry_at, :claimed_at]
  @skill_curation_state_plain_cols [:status, :last_status]
  @skill_curation_ledger_timestamp_cols [:last_updated_at, :archived_at, :created_at]
  @skill_curation_ledger_plain_cols [:status, :archive_path, :task_signature]

  # Active statuses hold workspace locks and count against `max_active`. The
  # literal is inlined into WHERE clauses only (never interpolated with data),
  # so it is safe as a SQL fragment. `submitting` and `polling` are those of a row
  # an earlier engine wrote for a Codex Cloud task.
  @harness_active_status_sql "'starting', 'submitting', 'running', 'polling'"

  # Column classes for the dynamic UPDATE set-clause builder. Every settable
  # column is allowlisted here by type; an unknown key raises (no silent drop).
  @harness_run_timestamp_cols [
    :started_at,
    :first_event_at,
    :last_event_at,
    :completed_at,
    :delivered_at,
    :next_delivery_at,
    :vendor_config_cleared_at
  ]
  @harness_run_bool_cols [:resumable, :artifact_truncated]
  # `:status` is deliberately absent: the only legitimate status writer is
  # `terminalize_harness_run_row/4`, which prepends the status assignment itself
  # under an active-status guard. The generic UPDATE path rejects `:status` up
  # front (`update_harness_run_row/3`), so record_progress/record_session/
  # mark_delivery can never resurrect a terminal row to an active status.
  @harness_run_plain_cols [
    :reason,
    :vendor_session_id,
    :exit_code,
    :framing_errors,
    :diagnostics_tail,
    :delivery_status,
    :delivery_attempts,
    :last_delivery_error
  ]

  @type message_attrs :: %{
          required(:agent_id) => String.t(),
          required(:owner_id) => String.t(),
          required(:channel) => String.t(),
          required(:chat_id) => String.t(),
          required(:thread_scope) => String.t() | atom() | integer(),
          required(:sender) => String.t(),
          required(:role) => String.t(),
          required(:kind) => String.t(),
          required(:content) => String.t(),
          optional(:metadata) => map() | nil,
          optional(:created_at) => DateTime.t()
        }

  @type message_selector :: %{
          required(:agent_id) => String.t(),
          required(:channel) => String.t(),
          required(:chat_id) => String.t(),
          required(:thread_scope) => String.t() | atom() | integer(),
          optional(:owner_id) => String.t(),
          optional(:role) => String.t(),
          optional(:kind) => String.t()
        }

  # A compaction's checkpoint as data: its `checkpoint_summary` row and the
  # resource revision `Resource.Registry.revision_attrs/5` made of it.
  @type message_checkpoint :: %{
          required(:message) => message_attrs(),
          required(:revision) => map()
        }

  @type mobile_profile_selector :: %{
          required(:agent_id) => String.t(),
          required(:owner_id) => String.t(),
          required(:profile_id) => String.t()
        }

  @type mobile_transport_selector :: %{
          required(:agent_id) => String.t(),
          required(:owner_id) => String.t(),
          required(:transport) => String.t()
        }

  @type mobile_search_page :: %{
          hits: [
            %{
              server_seq: pos_integer(),
              role: String.t(),
              created_at: DateTime.t(),
              excerpt: String.t(),
              ranges: [%{start: non_neg_integer(), length: non_neg_integer()}]
            }
          ],
          next_before_seq: pos_integer() | nil
        }

  @type mobile_timeline_attrs :: %{
          required(:agent_id) => String.t(),
          required(:owner_id) => String.t(),
          required(:profile_id) => String.t(),
          required(:role) => String.t(),
          required(:content) => String.t(),
          optional(:kind) => String.t(),
          optional(:client_msg_id) => String.t() | nil,
          optional(:in_reply_to) => String.t() | nil,
          optional(:media_refs) => [map()],
          optional(:blocks) => [map()],
          optional(:metadata) => map() | nil,
          optional(:proactive_key) => String.t() | nil,
          optional(:created_at) => DateTime.t()
        }

  @type mobile_timeline_row :: %{
          agent_id: String.t(),
          owner_id: String.t(),
          profile_id: String.t(),
          server_seq: pos_integer(),
          kind: String.t(),
          role: String.t(),
          content: String.t(),
          client_msg_id: String.t() | nil,
          in_reply_to: String.t() | nil,
          media_refs: [map()],
          metadata: map() | nil,
          proactive_key: String.t() | nil,
          request_client_msg_id: String.t() | nil,
          request_attempt: non_neg_integer() | nil,
          output_key: String.t() | nil,
          link_previews: [map()],
          blocks: [map()],
          created_at: DateTime.t()
        }

  @type mobile_media_descriptor :: %{
          server_seq: pos_integer(),
          media: map()
        }

  @typedoc """
  A timeline row a scheduled job's or a cue's run sent, with no origin yet,
  beside what its run's record names; nil for what is not on record.
  """
  @type mobile_origin_candidate :: %{
          rowid: pos_integer(),
          agent_id: String.t(),
          owner_id: String.t(),
          profile_id: String.t(),
          server_seq: pos_integer(),
          metadata_json: String.t() | nil,
          trigger: String.t() | nil,
          recorded_job_name: term(),
          job_name: String.t() | nil,
          watcher_name: String.t() | nil
        }

  @typedoc "A row's metadata to write, `origin` added, and the metadata it was read with."
  @type mobile_origin_fill :: %{
          agent_id: String.t(),
          owner_id: String.t(),
          profile_id: String.t(),
          server_seq: pos_integer(),
          metadata_json: String.t() | nil,
          metadata: %{required(String.t()) => term()}
        }

  @type mobile_client_request_row :: %{
          agent_id: String.t(),
          owner_id: String.t(),
          profile_id: String.t(),
          client_msg_id: String.t(),
          request_type: String.t(),
          status: String.t(),
          payload_digest: String.t(),
          payload: term(),
          turn_id: String.t() | nil,
          result_server_seq: pos_integer() | nil,
          error: term() | nil,
          authenticated_device_id: String.t() | nil,
          runner_epoch: String.t() | nil,
          attempt: non_neg_integer(),
          transport: String.t(),
          cancelled_at: DateTime.t() | nil,
          claimed_at: DateTime.t(),
          expires_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @type memory_attrs :: %{
          required(:agent_id) => String.t(),
          required(:owner_id) => String.t(),
          required(:scope_type) => String.t(),
          required(:scope_id) => String.t(),
          required(:category) => String.t(),
          required(:key) => String.t(),
          required(:value) => String.t(),
          optional(:confidence) => float(),
          optional(:promote_target) => String.t(),
          optional(:source_message_id) => integer() | nil,
          optional(:source_id) => String.t() | nil,
          optional(:source_type) => String.t() | nil,
          optional(:source_name) => String.t() | nil,
          optional(:source_description) => String.t() | nil,
          optional(:session_id) => String.t() | nil,
          optional(:run_id) => String.t() | nil,
          optional(:created_at) => DateTime.t(),
          optional(:updated_at) => DateTime.t()
        }

  @type memory_selector :: %{
          required(:agent_id) => String.t(),
          required(:owner_id) => String.t(),
          optional(:scope_type) => String.t(),
          optional(:scope_id) => String.t(),
          optional(:category) => String.t(),
          optional(:source_id) => String.t(),
          optional(:source_type) => String.t(),
          optional(:session_id) => String.t(),
          optional(:run_id) => String.t(),
          optional(:key) => String.t(),
          optional(:id) => pos_integer(),
          optional(:archived?) => boolean()
        }

  @type memory_review_selector :: %{
          required(:agent_id) => String.t(),
          required(:owner_id) => String.t(),
          required(:channel) => String.t(),
          required(:chat_id) => String.t(),
          required(:thread_scope) => String.t() | atom() | integer()
        }

  @type memory_review_state_row :: %{
          agent_id: String.t(),
          owner_id: String.t(),
          channel: String.t(),
          chat_id: String.t(),
          thread_scope: String.t(),
          last_reviewed_message_id: integer() | nil,
          last_reviewed_at: DateTime.t() | nil,
          last_review_started_at: DateTime.t() | nil,
          last_review_completed_at: DateTime.t() | nil,
          last_review_status: String.t() | nil,
          last_review_failed_at: DateTime.t() | nil,
          failure_count: non_neg_integer(),
          updated_at: DateTime.t()
        }

  @type memory_key_selector :: %{
          required(:agent_id) => String.t(),
          required(:owner_id) => String.t(),
          optional(:scope_type) => String.t(),
          optional(:scope_id) => String.t(),
          optional(:category) => String.t(),
          optional(:source_id) => String.t(),
          optional(:source_type) => String.t(),
          optional(:session_id) => String.t(),
          optional(:run_id) => String.t(),
          required(:key) => String.t()
        }

  @type skill_usage_row :: %{
          skill_name: String.t(),
          views: non_neg_integer(),
          runs: non_neg_integer(),
          last_used_at: DateTime.t() | nil
        }

  @type skill_curation_state_row :: %{
          last_cycle_at: DateTime.t() | nil,
          retry_at: DateTime.t() | nil,
          claimed_at: DateTime.t() | nil,
          status: String.t(),
          last_status: String.t() | nil,
          updated_at: DateTime.t()
        }

  @type skill_curation_proposal_attrs :: %{
          required(:token) => String.t(),
          required(:cycle_session_id) => String.t(),
          required(:kind) => String.t(),
          required(:skill_name) => String.t(),
          required(:task_signature) => String.t(),
          required(:summary) => String.t(),
          optional(:outline_json) => String.t() | nil,
          optional(:evidence_json) => String.t() | nil,
          required(:status) => String.t(),
          required(:created_at) => DateTime.t()
        }

  @type skill_curation_proposal_row :: %{
          id: integer(),
          token: String.t(),
          cycle_session_id: String.t(),
          kind: String.t(),
          skill_name: String.t(),
          task_signature: String.t(),
          summary: String.t(),
          outline_json: String.t() | nil,
          evidence_json: String.t() | nil,
          status: String.t(),
          deferred_cycles: non_neg_integer(),
          disposition_cleared_at: DateTime.t() | nil,
          origin_channel: String.t() | nil,
          origin_chat_id: String.t() | nil,
          created_at: DateTime.t(),
          actioned_at: DateTime.t() | nil
        }

  @type skill_curation_ledger_row :: %{
          id: integer(),
          skill_name: String.t(),
          task_signature: String.t(),
          status: String.t(),
          created_proposal_id: integer(),
          created_at: DateTime.t(),
          last_updated_at: DateTime.t() | nil,
          archived_at: DateTime.t() | nil,
          archive_path: String.t() | nil
        }

  @type resource_attrs :: %{
          required(:agent_id) => String.t(),
          required(:resource_type) => String.t(),
          required(:scope_id) => String.t(),
          required(:current_revision) => non_neg_integer(),
          optional(:resource_path) => String.t() | nil
        }

  @type temporal_event_row :: %{
          id: String.t(),
          agent_id: String.t(),
          owner_id: String.t(),
          dedupe_key: String.t(),
          title: String.t(),
          description: String.t() | nil,
          kind: String.t(),
          time_kind: String.t(),
          local_date: Date.t() | nil,
          local_time: Time.t() | nil,
          timezone: String.t(),
          occurrence_at: DateTime.t() | nil,
          recurrence_kind: String.t(),
          recurrence_month: pos_integer() | nil,
          recurrence_day: pos_integer() | nil,
          leap_day_policy: String.t() | nil,
          reminder_plan: [map()],
          next_occurrence_on: Date.t() | nil,
          materialized_through_on: Date.t() | nil,
          delivery_platform: String.t(),
          delivery_destination: String.t(),
          delivery_thread_scope: String.t(),
          revision: pos_integer(),
          status: String.t(),
          source_channel: String.t(),
          source_chat_id: String.t(),
          source_thread_scope: String.t(),
          source_session_id: String.t() | nil,
          created_by_trust: String.t(),
          created_by_origin: String.t(),
          created_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @type reminder_occurrence_row :: %{
          id: String.t(),
          event_id: String.t(),
          event_revision: pos_integer(),
          occurrence_key: String.t(),
          reminder_rule_id: String.t(),
          event_occurrence_at: DateTime.t(),
          scheduled_for: DateTime.t(),
          ready_at: DateTime.t(),
          valid_until: DateTime.t(),
          payload: map(),
          delivery_platform: String.t(),
          delivery_destination: String.t(),
          delivery_thread_scope: String.t(),
          status: String.t(),
          attempt_count: non_neg_integer(),
          sent_at: DateTime.t() | nil,
          failed_at: DateTime.t() | nil,
          last_error: String.t() | nil,
          created_at: DateTime.t(),
          updated_at: DateTime.t(),
          source_reminder_id: String.t() | nil
        }

  @type temporal_cursor :: {String.t(), String.t()}

  @type open_loop_row :: %{
          id: String.t(),
          agent_id: String.t(),
          owner_id: String.t(),
          dedupe_key: String.t(),
          intention: String.t(),
          noted_after_outside_content: boolean(),
          why_it_matters: String.t() | nil,
          matters_by_kind: String.t(),
          matters_by_date: Date.t(),
          matters_by_time: Time.t() | nil,
          matters_by_at: DateTime.t(),
          anchor_kind: String.t(),
          matters_by_source: String.t() | nil,
          reach: String.t(),
          timezone: String.t(),
          horizon_class: String.t(),
          said_at: DateTime.t(),
          source_channel: String.t(),
          source_chat_id: String.t(),
          source_thread_scope: String.t(),
          state: String.t(),
          touches: 0..3,
          next_touch_at: DateTime.t() | nil,
          rung1_until: DateTime.t() | nil,
          claimed_at: DateTime.t() | nil,
          last_touch_at: DateTime.t() | nil,
          last_touch_rung: 1 | 2 | nil,
          last_rung2_at: DateTime.t() | nil,
          last_answer: String.t() | nil,
          plan_at: DateTime.t() | nil,
          last_outcome: String.t() | nil,
          last_outcome_at: DateTime.t() | nil,
          last_message: String.t() | nil,
          last_message_after_outside_content: boolean(),
          delivery_platform: String.t(),
          delivery_destination: String.t(),
          delivery_thread_scope: String.t(),
          closed_at: DateTime.t() | nil,
          close_reason: String.t() | nil,
          revision: pos_integer(),
          created_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @type open_loop_reaction_row :: %{
          required(:id) => String.t(),
          required(:owner_id) => String.t(),
          required(:agent_id) => String.t(),
          required(:open_loop_id) => String.t(),
          required(:rung) => 1 | 2,
          required(:raised_at) => DateTime.t(),
          required(:session_id) => String.t() | nil,
          required(:source_channel) => String.t(),
          required(:source_chat_id) => String.t(),
          required(:source_thread_scope) => String.t(),
          required(:raised_with) => String.t() | nil,
          required(:reply_text) => String.t() | nil,
          required(:reply_at) => DateTime.t() | nil,
          required(:outcome) => String.t() | nil,
          required(:answer) => String.t() | nil,
          required(:created_at) => DateTime.t(),
          required(:updated_at) => DateTime.t(),
          required(:raised_after_outside_content) => boolean(),
          required(:raised_history_tainted) => boolean(),
          optional(:intention) => String.t(),
          optional(:noted_after_outside_content) => boolean()
        }

  @type resource_selector :: %{
          required(:agent_id) => String.t(),
          required(:resource_type) => String.t(),
          required(:scope_id) => String.t()
        }

  @type revision_attrs :: %{
          required(:agent_id) => String.t(),
          required(:resource_type) => String.t(),
          required(:scope_id) => String.t(),
          required(:revision) => pos_integer(),
          required(:parent_revision) => pos_integer() | nil,
          required(:content_hash) => String.t(),
          required(:content) => String.t(),
          required(:byte_size) => non_neg_integer(),
          required(:mutation_source) => String.t(),
          optional(:provenance) => map() | nil
        }

  @type scheduled_job_attrs :: map()
  @type job_run_attrs :: map()
  @type memory_source_attrs :: map()

  @type message_row :: %{
          id: integer(),
          agent_id: String.t(),
          owner_id: String.t(),
          channel: String.t(),
          chat_id: String.t(),
          thread_scope: String.t(),
          sender: String.t(),
          role: String.t(),
          kind: String.t(),
          content: String.t(),
          metadata: map() | nil,
          created_at: DateTime.t()
        }

  @type message_search_row :: %{
          id: integer(),
          agent_id: String.t(),
          owner_id: String.t(),
          channel: String.t(),
          chat_id: String.t(),
          thread_scope: String.t(),
          sender: String.t(),
          role: String.t(),
          kind: String.t(),
          content: String.t(),
          metadata: map() | nil,
          created_at: DateTime.t(),
          rank: float()
        }

  @type message_search_selector :: %{
          required(:agent_id) => String.t(),
          optional(:owner_id) => String.t(),
          optional(:channel) => String.t(),
          optional(:chat_id) => String.t(),
          optional(:thread_scope) => String.t() | atom() | integer(),
          optional(:role) => String.t(),
          optional(:kind) => String.t()
        }

  @type memory_row :: %{
          id: integer(),
          agent_id: String.t(),
          owner_id: String.t(),
          scope_type: String.t(),
          scope_id: String.t(),
          category: String.t(),
          key: String.t(),
          value: String.t(),
          confidence: float(),
          promote_target: String.t(),
          source_message_id: integer() | nil,
          source_id: String.t() | nil,
          source_type: String.t() | nil,
          source_name: String.t() | nil,
          source_description: String.t() | nil,
          session_id: String.t() | nil,
          run_id: String.t() | nil,
          archived_at: DateTime.t() | nil,
          archived_by: String.t() | nil,
          archive_reason: String.t() | nil,
          created_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @type memory_search_row :: %{
          id: integer(),
          agent_id: String.t(),
          owner_id: String.t(),
          scope_type: String.t(),
          scope_id: String.t(),
          category: String.t(),
          key: String.t(),
          value: String.t(),
          confidence: float(),
          promote_target: String.t(),
          source_message_id: integer() | nil,
          source_id: String.t() | nil,
          source_type: String.t() | nil,
          source_name: String.t() | nil,
          source_description: String.t() | nil,
          session_id: String.t() | nil,
          run_id: String.t() | nil,
          archived_at: DateTime.t() | nil,
          archived_by: String.t() | nil,
          archive_reason: String.t() | nil,
          created_at: DateTime.t(),
          updated_at: DateTime.t(),
          rank: float()
        }

  @type resource_row :: %{
          id: integer(),
          agent_id: String.t(),
          resource_type: String.t(),
          scope_id: String.t(),
          resource_path: String.t() | nil,
          current_revision: non_neg_integer(),
          created_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @type resource_revision_row :: %{
          id: integer(),
          agent_id: String.t(),
          resource_type: String.t(),
          scope_id: String.t(),
          revision: pos_integer(),
          parent_revision: pos_integer() | nil,
          content_hash: String.t(),
          content: String.t(),
          byte_size: non_neg_integer(),
          mutation_source: String.t(),
          provenance: map() | nil,
          created_at: DateTime.t()
        }

  @type scheduled_job_row :: map()
  @type job_run_row :: map()
  @type meeting_row :: map()
  @type voice_call_row :: map()
  @type memory_source_row :: map()
  @type harness_run_attrs :: map()
  @type harness_run_row :: map()

  @type state :: %{
          enabled: boolean(),
          conn: reference() | nil,
          database_path: String.t()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  The options a long-lived worker passes on every Repo call it makes from its
  own process: a request that does not answer within `timeout_ms` comes back as
  `{:error, :repo_timeout}` instead of exiting the worker. Every such worker
  already logs an `{:error, reason}` and retries on its next tick; exiting
  instead restarted it and, for the jobs and reminder schedulers, every later
  child of the root supervisor, the daemon socket included.

  A request that timed out still runs when the Repo reaches it, after the
  worker has its error. A worker adds `skip_when_late: true` to a request that
  is safe to skip, a claim of new work or a read its next tick redoes, and the
  Repo then turns that one away unrun once `timeout_ms` has passed; one it
  started before then still finishes, and can commit late.
  """
  @spec periodic_opts(GenServer.server(), pos_integer()) :: keyword()
  def periodic_opts(server, timeout_ms) when is_integer(timeout_ms) and timeout_ms > 0 do
    [server: server, on_timeout: :error, timeout: timeout_ms]
  end

  @doc """
  Whether this Repo keeps a store. With `on_timeout: :error` a Repo that does
  not answer within `opts[:timeout]` answers `{:error, :repo_timeout}`, as
  every other bounded call does; otherwise the caller exits.
  """
  @spec enabled?(keyword()) :: boolean() | {:error, :repo_timeout}
  def enabled?(opts \\ []) do
    case Keyword.get(opts, :on_timeout, :exit) do
      :exit -> GenServer.call(Keyword.get(opts, :server, __MODULE__), :enabled?)
      :error -> call(:enabled?, opts)
    end
  end

  @spec enabled_server(pid() | atom()) :: pid() | atom() | nil
  def enabled_server(server) when is_pid(server), do: server

  def enabled_server(server) when is_atom(server) do
    if safely_enabled?(server) do
      server
    end
  end

  defp safely_enabled?(server) do
    enabled?(server: server)
  catch
    :exit, {:noproc, _call} -> false
    :exit, {:normal, _call} -> false
    :exit, {:shutdown, _call} -> false
  end

  @spec insert_message(message_attrs(), keyword()) :: {:ok, message_row()} | {:error, term()}
  def insert_message(attrs, opts \\ []) when is_map(attrs) do
    call({:insert_message, attrs}, opts)
  end

  @doc """
  The selector's newest `limit:` rows (50 by default), or every row with
  `limit: :infinity`, oldest first.
  """
  @spec get_messages(message_selector(), keyword()) :: {:ok, [message_row()]} | {:error, term()}
  def get_messages(selector, opts \\ []) when is_map(selector) do
    call({:get_messages, selector, Keyword.get(opts, :limit, 50)}, opts)
  end

  @spec message_count(message_selector(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def message_count(selector, opts \\ []) when is_map(selector) do
    call({:message_count, selector}, opts)
  end

  @doc """
  Deletes every row of the selector's conversation whatever its kind: a
  `kind` in the selector is not read. A cleared conversation keeps no
  checkpoint for the next one to inherit.
  """
  @spec delete_messages(message_selector(), keyword()) :: :ok | {:error, term()}
  def delete_messages(selector, opts \\ []) when is_map(selector) do
    call({:delete_messages, selector}, opts)
  end

  @doc """
  Replaces the conversation's rows of the selector's `kind`, which a replace
  requires, with `rows` in order, and writes the `checkpoint` that commits with
  them (a compaction's `checkpoint_summary` row and its resource revision, or
  `nil` for none), in one `BEGIN IMMEDIATE` transaction: any failure rolls it
  back and leaves the stored rows, and the checkpoint's, exactly as they were.
  Rows of other kinds, such as an earlier compaction's checkpoint, are kept.
  """
  @spec replace_messages(
          message_selector(),
          [message_attrs()],
          message_checkpoint() | nil,
          keyword()
        ) :: :ok | {:error, term()}
  def replace_messages(%{kind: kind} = selector, rows, checkpoint, opts \\ [])
      when is_binary(kind) and is_list(rows) and
             (is_nil(checkpoint) or
                (is_map_key(checkpoint, :message) and is_map_key(checkpoint, :revision))) do
    call({:replace_messages, selector, rows, checkpoint}, opts)
  end

  # SQLite integers are signed 64-bit, and Exqlite raises on a wider bind
  # inside this process, which takes every child after it down with it. Each
  # mobile integer is checked here, in the caller, so a bad value fails there.
  @max_sqlite_integer 9_223_372_036_854_775_807

  defguardp is_sqlite_seq(value)
            when is_integer(value) and value >= 0 and value <= @max_sqlite_integer

  @doc """
  Raises, in the calling process, for a checkpoint `replace_messages/4` could
  not write: it runs the normalizing the write runs on the row and the
  revision, encodes what the write encodes (the row's metadata, the
  revision's provenance), and checks what it binds, so no checkpoint a caller
  passes raises inside the Repo's process. Stamps, when given, are
  `DateTime`s: a stamp the write stores as text is read back as one.
  """
  @spec check_message_checkpoint!(message_checkpoint()) :: :ok
  def check_message_checkpoint!(%{message: message, revision: revision} = checkpoint)
      when is_map(message) and is_map(revision) do
    Enum.each([message, revision], &check_stamp!/1)
    %{message: row, revision: commit} = normalize_message_checkpoint(checkpoint)
    _metadata = encode_metadata(row.metadata)
    _provenance = encode_metadata(commit.provenance)

    unless is_sqlite_seq(commit.byte_size) do
      raise ArgumentError, "a checkpoint revision's byte_size is past SQLite's integers"
    end

    :ok
  end

  defp check_stamp!(%{created_at: %DateTime{}}), do: :ok

  defp check_stamp!(%{created_at: stamp}),
    do:
      raise(ArgumentError, "a checkpoint's created_at must be a DateTime, got: #{inspect(stamp)}")

  defp check_stamp!(_attrs), do: :ok

  @doc """
  Raises, in the calling process, for a message row's metadata the Repo's
  write could not store: it encodes it as the write does.
  """
  @spec check_message_metadata!(term()) :: :ok
  def check_message_metadata!(metadata) do
    _encoded = encode_metadata(metadata)
    :ok
  end

  @spec append_mobile_timeline(mobile_timeline_attrs(), keyword()) ::
          {:ok, mobile_timeline_row()} | {:error, term()}
  def append_mobile_timeline(attrs, opts \\ []) when is_map(attrs) do
    call({:append_mobile_timeline, attrs}, opts)
  end

  @spec append_mobile_client_message(mobile_timeline_attrs(), keyword()) ::
          {:ok, {:created | :existing, mobile_timeline_row()}} | {:error, term()}
  def append_mobile_client_message(attrs, opts \\ []) when is_map(attrs) do
    call({:append_mobile_client_message, attrs}, opts)
  end

  @spec append_mobile_proactive(mobile_timeline_attrs(), keyword()) ::
          {:ok, {:created | :existing, mobile_timeline_row()}} | {:error, term()}
  def append_mobile_proactive(attrs, opts \\ []) when is_map(attrs) do
    call({:append_mobile_proactive, attrs}, opts)
  end

  @spec get_mobile_history(
          mobile_profile_selector(),
          non_neg_integer(),
          1..200,
          keyword()
        ) :: {:ok, map()} | {:error, term()}
  def get_mobile_history(selector, after_seq, limit, opts \\ [])
      when is_map(selector) and is_sqlite_seq(after_seq) and
             is_integer(limit) and limit > 0 and limit <= 200 do
    call({:get_mobile_history, selector, after_seq, limit}, opts)
  end

  @spec get_mobile_history_before(mobile_profile_selector(), pos_integer(), 1..200, keyword()) ::
          {:ok, map()} | {:error, term()}
  def get_mobile_history_before(selector, before_seq, limit, opts \\ [])
      when is_map(selector) and is_sqlite_seq(before_seq) and before_seq > 0 and
             is_integer(limit) and limit > 0 and limit <= 200 do
    call({:get_mobile_history_before, selector, before_seq, limit}, opts)
  end

  @spec search_mobile_timeline(
          mobile_profile_selector(),
          String.t(),
          pos_integer() | nil,
          pos_integer(),
          keyword()
        ) :: {:ok, mobile_search_page()} | {:error, term()}
  def search_mobile_timeline(selector, query, before_seq, limit, opts \\ [])
      when is_map(selector) and is_binary(query) and
             (is_nil(before_seq) or (is_sqlite_seq(before_seq) and before_seq > 0)) and
             is_integer(limit) and limit > 0 do
    call({:search_mobile_timeline, selector, query, before_seq, limit}, opts)
  end

  @spec mobile_history_head(mobile_profile_selector(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def mobile_history_head(selector, opts \\ []) when is_map(selector) do
    call({:mobile_history_head, selector}, opts)
  end

  @spec get_mobile_media_descriptor(mobile_profile_selector(), String.t(), keyword()) ::
          {:ok, mobile_media_descriptor()}
          | {:error, :not_found | {:malformed_media_descriptor, term()} | term()}
  def get_mobile_media_descriptor(selector, ref, opts \\ [])
      when is_map(selector) and is_binary(ref) do
    call({:get_mobile_media_descriptor, selector, ref}, opts)
  end

  @spec attach_mobile_link_preview(
          mobile_profile_selector(),
          pos_integer(),
          map(),
          keyword()
        ) :: {:ok, mobile_timeline_row()} | {:error, term()}
  def attach_mobile_link_preview(selector, server_seq, preview, opts \\ [])
      when is_map(selector) and is_sqlite_seq(server_seq) and server_seq > 0 and
             is_map(preview) do
    call({:attach_mobile_link_preview, selector, server_seq, preview}, opts)
  end

  @doc """
  Keep the approval card the user's row answered, and how it ended, on that
  row (`MobileSql.record_answered_approval/4`).
  """
  @spec record_mobile_answered_approval(
          mobile_profile_selector(),
          pos_integer(),
          map(),
          keyword()
        ) :: {:ok, mobile_timeline_row()} | {:error, term()}
  def record_mobile_answered_approval(selector, server_seq, answer, opts \\ [])
      when is_map(selector) and is_sqlite_seq(server_seq) and server_seq > 0 and
             is_map(answer) do
    call({:record_mobile_answered_approval, selector, server_seq, answer}, opts)
  end

  @doc """
  At most `limit` (1 to 1,000) of the user's timeline rows that answered a
  skill proposal's card and do not keep it yet, each with its proposal's
  token, summary and status (`MobileSql.unrecorded_skill_answers/2`). Only
  `FermixChannels.Companion.ApprovalBackfill` reads it.
  """
  @spec mobile_unrecorded_skill_answers(pos_integer(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def mobile_unrecorded_skill_answers(limit, opts \\ []) when limit in 1..1_000 do
    call({:mobile_unrecorded_skill_answers, limit}, opts)
  end

  @doc """
  At most `limit` (1 to 1,000) timeline rows a scheduled job's or a cue's
  run sent that carry no `metadata.origin` yet, after rowid `after_rowid`,
  oldest first, each beside what its run's record names
  (`MobileSql.origin_candidates/3`). Only `Companion.OriginBackfill` reads it.
  """
  @spec mobile_origin_candidates(non_neg_integer(), pos_integer(), keyword()) ::
          {:ok, [mobile_origin_candidate()]} | {:error, term()}
  def mobile_origin_candidates(after_rowid, limit, opts \\ [])
      when is_sqlite_seq(after_rowid) and is_integer(limit) and limit > 0 and limit <= 1_000 do
    call({:mobile_origin_candidates, after_rowid, limit}, opts)
  end

  @doc """
  Writes each row's `metadata`, its own with `origin` added, in one
  transaction, only where the row's stored metadata is still the
  `metadata_json` it was read with (`MobileSql.fill_origins/2`); answers how
  many rows it wrote. Each row is checked here, in the caller, so a bad one
  fails there and never inside the Repo.
  """
  @spec fill_mobile_origins([mobile_origin_fill()], keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def fill_mobile_origins(rows, opts \\ []) when is_list(rows) do
    Enum.each(rows, &check_origin_fill!/1)
    call({:fill_mobile_origins, rows}, opts)
  end

  defp check_origin_fill!(
         %{
           agent_id: agent_id,
           owner_id: owner_id,
           profile_id: profile_id,
           server_seq: server_seq,
           metadata_json: metadata_json,
           metadata: %{"origin" => %{}}
         } = row
       )
       when is_binary(agent_id) and is_binary(owner_id) and is_binary(profile_id) and
              is_sqlite_seq(server_seq) and (is_binary(metadata_json) or is_nil(metadata_json)) do
    {:ok, _json} = Jason.encode(row.metadata)
    :ok
  end

  defp check_origin_fill!(row),
    do: raise(ArgumentError, "not a timeline origin to write: #{inspect(row)}")

  @spec advance_mobile_read_frontier(
          mobile_profile_selector(),
          non_neg_integer(),
          DateTime.t(),
          keyword()
        ) :: {:ok, non_neg_integer()} | {:error, term()}
  def advance_mobile_read_frontier(selector, reported_seq, %DateTime{} = now, opts \\ [])
      when is_map(selector) and is_sqlite_seq(reported_seq) do
    call({:advance_mobile_read_frontier, selector, reported_seq, now}, opts)
  end

  @spec get_mobile_read_frontier(mobile_profile_selector(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def get_mobile_read_frontier(selector, opts \\ []) when is_map(selector) do
    call({:get_mobile_read_frontier, selector}, opts)
  end

  @spec advance_mobile_push_cursor(
          mobile_profile_selector(),
          pos_integer(),
          DateTime.t(),
          keyword()
        ) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def advance_mobile_push_cursor(selector, server_seq, %DateTime{} = now, opts \\ [])
      when is_map(selector) and is_sqlite_seq(server_seq) and server_seq > 0 do
    call({:advance_mobile_push_cursor, selector, server_seq, now}, opts)
  end

  @spec get_mobile_push_cursor(mobile_profile_selector(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def get_mobile_push_cursor(selector, opts \\ []) when is_map(selector) do
    call({:get_mobile_push_cursor, selector}, opts)
  end

  @spec mobile_profiles(%{agent_id: String.t(), owner_id: String.t()}, pos_integer(), keyword()) ::
          {:ok, [String.t()]} | {:error, term()}
  def mobile_profiles(selector, limit, opts \\ [])
      when is_map(selector) and is_integer(limit) and limit > 0 do
    call({:mobile_profiles, selector, limit}, opts)
  end

  @spec mobile_push_resume_row(mobile_profile_selector(), DateTime.t(), keyword()) ::
          {:ok, pos_integer() | nil} | {:error, term()}
  def mobile_push_resume_row(selector, %DateTime{} = since, opts \\ []) when is_map(selector) do
    call({:mobile_push_resume_row, selector, since}, opts)
  end

  @spec claim_mobile_client_request(mobile_profile_selector(), map(), keyword()) ::
          {:ok, {:claimed | :duplicate | :conflict, mobile_client_request_row()}}
          | {:error, term()}
  def claim_mobile_client_request(selector, attrs, opts \\ [])
      when is_map(selector) and is_map(attrs) do
    call({:claim_mobile_client_request, selector, attrs}, opts)
  end

  @spec get_mobile_client_request(mobile_profile_selector(), String.t(), keyword()) ::
          {:ok, mobile_client_request_row()} | {:error, :not_found | term()}
  def get_mobile_client_request(selector, client_msg_id, opts \\ [])
      when is_map(selector) and is_binary(client_msg_id) do
    call({:get_mobile_client_request, selector, client_msg_id}, opts)
  end

  @doc """
  Record a cancel on an unsettled request (`MobileSql.cancel_request/4`):
  `:marked` when the mark is on it now, `:settled` when it already ended.
  """
  @spec cancel_mobile_client_request(
          mobile_profile_selector(),
          String.t(),
          DateTime.t(),
          keyword()
        ) ::
          {:ok, {:marked | :settled, mobile_client_request_row()}}
          | {:error, :not_found | term()}
  def cancel_mobile_client_request(selector, client_msg_id, %DateTime{} = now, opts \\ [])
      when is_map(selector) and is_binary(client_msg_id) do
    call({:cancel_mobile_client_request, selector, client_msg_id, now}, opts)
  end

  @doc """
  Record a cancel on every unsettled request one device claimed
  (`MobileSql.cancel_device_requests/4`), answering the requests it marked.
  """
  @spec cancel_mobile_device_requests(map(), String.t(), DateTime.t(), keyword()) ::
          {:ok, [mobile_client_request_row()]} | {:error, term()}
  def cancel_mobile_device_requests(selector, device_id, %DateTime{} = now, opts \\ [])
      when is_map(selector) and is_binary(device_id) and device_id != "" do
    call({:cancel_mobile_device_requests, selector, device_id, now}, opts)
  end

  @spec start_mobile_client_request(
          mobile_profile_selector(),
          String.t(),
          String.t(),
          DateTime.t(),
          keyword()
        ) ::
          {:ok,
           {:started
            | :active
            | :completed
            | :failed
            | :uncertain
            | :settled_uncertain
            | :settled_cancelled, mobile_client_request_row()}}
          | {:error, term()}
  def start_mobile_client_request(
        selector,
        client_msg_id,
        runner_epoch,
        %DateTime{} = now,
        opts \\ []
      )
      when is_map(selector) and is_binary(client_msg_id) and is_binary(runner_epoch) do
    call({:start_mobile_client_request, selector, client_msg_id, runner_epoch, now}, opts)
  end

  @spec get_recoverable_mobile_client_requests(
          mobile_transport_selector(),
          String.t(),
          1..200,
          DateTime.t(),
          keyword()
        ) :: {:ok, [mobile_client_request_row()]} | {:error, term()}
  def get_recoverable_mobile_client_requests(
        selector,
        runner_epoch,
        limit,
        %DateTime{} = now,
        opts \\ []
      )
      when is_map(selector) and is_binary(runner_epoch) and is_integer(limit) and limit > 0 and
             limit <= 200 do
    call({:get_recoverable_mobile_client_requests, selector, runner_epoch, limit, now}, opts)
  end

  @doc """
  Record the primary epoch one transport's requests boot at
  (`MobileSql.record_boot_primary_epoch/4`): `{:moved, previous, released}`
  when it differs from the last boot's, every unfinished request released.
  """
  @spec record_mobile_boot_primary_epoch(
          mobile_transport_selector(),
          pos_integer(),
          DateTime.t(),
          keyword()
        ) ::
          {:ok, :recorded | :unchanged | {:moved, pos_integer(), non_neg_integer()}}
          | {:error, term()}
  def record_mobile_boot_primary_epoch(selector, primary_epoch, %DateTime{} = now, opts \\ [])
      when is_map(selector) and is_integer(primary_epoch) and primary_epoch > 0 do
    call({:record_mobile_boot_primary_epoch, selector, primary_epoch, now}, opts)
  end

  @spec settle_mobile_client_request(
          mobile_profile_selector(),
          String.t(),
          String.t(),
          map(),
          DateTime.t(),
          keyword()
        ) :: {:ok, mobile_client_request_row()} | {:error, term()}
  def settle_mobile_client_request(
        selector,
        client_msg_id,
        status,
        fields,
        %DateTime{} = now,
        opts \\ []
      )
      when is_map(selector) and is_binary(client_msg_id) and is_binary(status) and is_map(fields) do
    call({:settle_mobile_client_request, selector, client_msg_id, status, fields, now}, opts)
  end

  @spec abandon_mobile_client_request(
          mobile_profile_selector(),
          String.t(),
          non_neg_integer(),
          DateTime.t(),
          keyword()
        ) :: {:ok, mobile_client_request_row()} | {:error, term()}
  def abandon_mobile_client_request(
        selector,
        client_msg_id,
        attempt,
        %DateTime{} = now,
        opts \\ []
      )
      when is_map(selector) and is_binary(client_msg_id) and is_sqlite_seq(attempt) do
    call({:abandon_mobile_client_request, selector, client_msg_id, attempt, now}, opts)
  end

  @spec append_mobile_client_output(
          mobile_profile_selector(),
          String.t(),
          non_neg_integer(),
          String.t(),
          map(),
          DateTime.t(),
          keyword()
        ) :: {:ok, {:created | :existing, mobile_timeline_row()}} | {:error, term()}
  def append_mobile_client_output(
        selector,
        client_msg_id,
        attempt,
        output_key,
        attrs,
        %DateTime{} = now,
        opts \\ []
      )
      when is_map(selector) and is_binary(client_msg_id) and is_sqlite_seq(attempt) and
             is_binary(output_key) and is_map(attrs) do
    call(
      {:append_mobile_client_output, selector, client_msg_id, attempt, output_key, attrs, now},
      opts
    )
  end

  @spec complete_mobile_client_request(
          mobile_profile_selector(),
          String.t(),
          non_neg_integer(),
          map(),
          DateTime.t(),
          keyword()
        ) :: {:ok, mobile_client_request_row()} | {:error, term()}
  def complete_mobile_client_request(
        selector,
        client_msg_id,
        attempt,
        fields,
        %DateTime{} = now,
        opts \\ []
      )
      when is_map(selector) and is_binary(client_msg_id) and is_sqlite_seq(attempt) and
             is_map(fields) do
    call({:complete_mobile_client_request, selector, client_msg_id, attempt, fields, now}, opts)
  end

  @spec append_mobile_client_response(
          mobile_profile_selector(),
          String.t(),
          non_neg_integer(),
          map(),
          DateTime.t(),
          keyword()
        ) :: {:ok, {:created | :existing, mobile_timeline_row()}} | {:error, term()}
  def append_mobile_client_response(
        selector,
        client_msg_id,
        attempt,
        attrs,
        %DateTime{} = now,
        opts \\ []
      )
      when is_map(selector) and is_binary(client_msg_id) and is_sqlite_seq(attempt) and
             is_map(attrs) do
    call({:append_mobile_client_response, selector, client_msg_id, attempt, attrs, now}, opts)
  end

  @spec update_mobile_client_message(
          mobile_profile_selector(),
          String.t(),
          non_neg_integer(),
          map(),
          keyword()
        ) :: {:ok, mobile_timeline_row()} | {:error, term()}
  def update_mobile_client_message(selector, client_msg_id, attempt, attrs, opts \\ [])
      when is_map(selector) and is_binary(client_msg_id) and is_sqlite_seq(attempt) and
             is_map(attrs) do
    call({:update_mobile_client_message, selector, client_msg_id, attempt, attrs}, opts)
  end

  @spec upsert_memory(memory_attrs(), keyword()) :: {:ok, memory_row()} | {:error, term()}
  def upsert_memory(attrs, opts \\ []) when is_map(attrs) do
    call({:upsert_memory, attrs}, opts)
  end

  @spec get_memory(memory_selector(), keyword()) ::
          {:ok, memory_row()} | {:error, :not_found | term()}
  def get_memory(selector, opts \\ []) when is_map(selector) do
    call({:get_memory, selector}, opts)
  end

  @spec get_memories(memory_selector(), keyword()) :: {:ok, [memory_row()]} | {:error, term()}
  def get_memories(selector, opts \\ []) when is_map(selector) do
    call({:get_memories, selector}, opts)
  end

  @doc """
  Deletes one memory selected by key and scope.

  Use `delete_memories/2` for bulk deletes by scope or category.
  """
  @spec delete_memory(memory_key_selector(), keyword()) :: :ok | {:error, term()}
  def delete_memory(selector, opts \\ []) when is_map(selector) do
    with {:ok, selector} <- require_memory_key(selector) do
      call({:delete_memory, selector}, opts)
    end
  end

  @doc """
  Deletes all memories matching the selector.
  """
  @spec delete_memories(memory_selector(), keyword()) :: :ok | {:error, term()}
  def delete_memories(selector, opts \\ []) when is_map(selector) do
    call({:delete_memories, selector}, opts)
  end

  @spec update_memory_value(memory_selector(), String.t(), keyword()) ::
          {:ok, memory_row()} | {:error, :not_found | term()}
  def update_memory_value(selector, value, opts \\ [])
      when is_map(selector) and is_binary(value) do
    call({:update_memory_value, selector, value}, opts)
  end

  @spec archive_memory(memory_selector(), String.t(), String.t(), DateTime.t(), keyword()) ::
          {:ok, memory_row()} | {:error, :not_found | term()}
  def archive_memory(selector, archived_by, reason, %DateTime{} = now, opts \\ [])
      when is_map(selector) and is_binary(archived_by) and is_binary(reason) do
    call({:archive_memory, selector, archived_by, reason, now}, opts)
  end

  @spec restore_memory(pos_integer(), keyword()) ::
          {:ok, memory_row()} | {:error, :not_found | term()}
  def restore_memory(id, opts \\ []) when is_integer(id) and id > 0 do
    call({:restore_memory, id}, opts)
  end

  @spec search_memories(String.t(), keyword()) :: {:ok, [memory_search_row()]} | {:error, term()}
  def search_memories(query, opts \\ []) when is_binary(query) do
    call(
      {:search_memories, query, Keyword.get(opts, :selector, %{}), Keyword.get(opts, :limit, 10)},
      opts
    )
  end

  @spec search_messages(String.t(), keyword()) :: {:ok, [message_search_row()]} | {:error, term()}
  def search_messages(query, opts \\ []) when is_binary(query) do
    call(
      {:search_messages, query, Keyword.get(opts, :selector, %{}), Keyword.get(opts, :limit, 10)},
      opts
    )
  end

  # What the memory review reads as the owner's own words, and the check-in as
  # what they said lately: a user message that is not a guest's, asked aloud on
  # a call, a coding run's notice or forwarded from someone else.
  @owner_words_sql """
  AND COALESCE(
        CASE WHEN json_valid(metadata_json)
             THEN json_extract(metadata_json, '$.guest') END,
        0
      ) != 1
  AND COALESCE(
        CASE WHEN json_valid(metadata_json)
             THEN json_extract(metadata_json, '$.spoken') END,
        0
      ) != 1
  AND COALESCE(
        CASE WHEN json_valid(metadata_json)
             THEN json_extract(metadata_json, '$.harness_continuation') END,
        0
      ) != 1
  AND COALESCE(
        CASE WHEN json_valid(metadata_json)
             THEN json_extract(metadata_json, '$.forwarded') END,
        0
      ) != 1
  """

  @spec get_user_messages_after(
          memory_review_selector(),
          non_neg_integer() | nil,
          pos_integer(),
          keyword()
        ) ::
          {:ok, [message_row()]} | {:error, term()}
  def get_user_messages_after(selector, last_id, limit, opts \\ [])
      when is_map(selector) and (is_nil(last_id) or (is_integer(last_id) and last_id >= 0)) and
             is_integer(limit) and limit > 0 do
    call({:get_user_messages_after, selector, last_id || 0, limit}, opts)
  end

  @doc """
  The owner's own newest messages in one conversation since `since`, oldest
  first, at most `limit`: read with the memory review's filter, so no guest's,
  forwarded, spoken or coding run's message is among them.
  """
  @spec recent_owner_messages(memory_review_selector(), DateTime.t(), pos_integer(), keyword()) ::
          {:ok, [message_row()]} | {:error, term()}
  def recent_owner_messages(selector, %DateTime{} = since, limit, opts \\ [])
      when is_map(selector) and is_integer(limit) and limit > 0 do
    call({:recent_owner_messages, selector, since, limit}, opts)
  end

  @spec list_review_conversations(map(), keyword()) ::
          {:ok, [memory_review_selector()]} | {:error, term()}
  def list_review_conversations(selector \\ %{}, opts \\ []) when is_map(selector) do
    call({:list_review_conversations, selector}, opts)
  end

  @spec get_memory_review_state(memory_review_selector(), keyword()) ::
          {:ok, memory_review_state_row()} | {:error, :not_found | term()}
  def get_memory_review_state(selector, opts \\ []) when is_map(selector) do
    call({:get_memory_review_state, selector}, opts)
  end

  @spec claim_memory_review(memory_review_selector(), DateTime.t(), non_neg_integer(), keyword()) ::
          {:ok, memory_review_state_row()} | {:error, :concurrent_run | term()}
  def claim_memory_review(selector, %DateTime{} = now, stale_after_ms, opts \\ [])
      when is_map(selector) and is_integer(stale_after_ms) and stale_after_ms >= 0 do
    call({:claim_memory_review, selector, now, stale_after_ms}, opts)
  end

  @spec complete_memory_review(
          memory_review_selector(),
          :ok | :nothing_to_save,
          non_neg_integer(),
          DateTime.t(),
          keyword()
        ) ::
          {:ok, memory_review_state_row()} | {:error, term()}
  def complete_memory_review(
        selector,
        status,
        last_reviewed_message_id,
        %DateTime{} = now,
        opts \\ []
      )
      when is_map(selector) and status in [:ok, :nothing_to_save] and
             is_integer(last_reviewed_message_id) and last_reviewed_message_id >= 0 do
    call({:complete_memory_review, selector, status, last_reviewed_message_id, now}, opts)
  end

  @spec fail_memory_review(memory_review_selector(), DateTime.t(), keyword()) ::
          {:ok, memory_review_state_row()} | {:error, term()}
  def fail_memory_review(selector, %DateTime{} = now, opts \\ []) when is_map(selector) do
    call({:fail_memory_review, selector, now}, opts)
  end

  @doc """
  Created_at-range read across ALL conversations of one agent/owner
  (MILESTONE_26_SKILL_CURATION §6.3). Selector requires `:agent_id`,
  `:owner_id`, and `:kind`; `:role` is optional. Rows come back in
  chronological order; the newest `limit` rows win when the window holds more
  (the limit is a bounded-read backstop, not a paging cursor).
  """
  @spec get_messages_in_range(map(), DateTime.t(), DateTime.t(), pos_integer(), keyword()) ::
          {:ok, [message_row()]} | {:error, term()}
  def get_messages_in_range(selector, %DateTime{} = from, %DateTime{} = until, limit, opts \\ [])
      when is_map(selector) and is_map_key(selector, :agent_id) and
             is_map_key(selector, :owner_id) and is_map_key(selector, :kind) and
             is_integer(limit) and limit > 0 do
    call({:get_messages_in_range, selector, from, until, limit}, opts)
  end

  @doc """
  The SQL behind `get_messages_in_range/5` and the values it binds. Public so a
  test can `EXPLAIN QUERY PLAN` it with those values: SQLite reads the bound
  `role` and `kind` to decide whether a partial index serves the read. Asked
  for the owner's chat messages (`role: "user"`, `kind: "chat_message"`), it
  reads `idx_messages_owner_hours` backwards, in its own order, with no sort.
  """
  @spec messages_in_range_query(map(), DateTime.t(), DateTime.t(), pos_integer()) ::
          {String.t(), list()}
  def messages_in_range_query(selector, %DateTime{} = from, %DateTime{} = until, limit)
      when is_map(selector) and is_integer(limit) and limit > 0 do
    {role_sql, role_params} =
      case Map.get(selector, :role) do
        nil -> {"", []}
        role -> {" AND role = ?", [role]}
      end

    sql = """
    SELECT #{@message_column_list} FROM messages
    WHERE agent_id = ? AND owner_id = ? AND kind = ?#{role_sql}
      AND created_at >= ? AND created_at < ?
    ORDER BY created_at DESC, id DESC
    LIMIT ?
    """

    params =
      [
        Map.fetch!(selector, :agent_id),
        Map.fetch!(selector, :owner_id),
        Map.fetch!(selector, :kind)
      ] ++ role_params ++ [timestamp_string(from), timestamp_string(until), limit]

    {sql, params}
  end

  @spec record_skill_usage(String.t(), :view | :run, DateTime.t(), keyword()) ::
          :ok | {:error, term()}
  def record_skill_usage(skill_name, kind, %DateTime{} = now, opts \\ [])
      when is_binary(skill_name) and skill_name != "" and kind in [:view, :run] do
    call({:record_skill_usage, skill_name, kind, now}, opts)
  end

  @spec get_skill_usage(String.t(), keyword()) ::
          {:ok, skill_usage_row()} | {:error, :not_found | term()}
  def get_skill_usage(skill_name, opts \\ []) when is_binary(skill_name) and skill_name != "" do
    call({:get_skill_usage, skill_name}, opts)
  end

  @spec list_skill_usage(keyword()) :: {:ok, [skill_usage_row()]} | {:error, term()}
  def list_skill_usage(opts \\ []) do
    call(:list_skill_usage, opts)
  end

  @doc """
  Fetch the singleton skill-curation state row, creating it (idle, cadence
  clock initialized to `now`) when absent — the first cycle fires one full
  cadence period after first boot, never at install (§6.2).
  """
  @spec ensure_skill_curation_state(DateTime.t(), keyword()) ::
          {:ok, skill_curation_state_row()} | {:error, term()}
  def ensure_skill_curation_state(%DateTime{} = now, opts \\ []) do
    call({:ensure_skill_curation_state, now}, opts)
  end

  @doc """
  Claim the curation cycle: `idle -> running`. A `running` claim older than
  `stale_after_ms` (daemon killed mid-cycle) is reclaimed, recording
  `last_status: "error:stale_claim"` for the abandoned attempt.
  """
  @spec claim_skill_curation_cycle(DateTime.t(), non_neg_integer(), keyword()) ::
          {:ok, skill_curation_state_row()} | {:error, :concurrent_run | term()}
  def claim_skill_curation_cycle(%DateTime{} = now, stale_after_ms, opts \\ [])
      when is_integer(stale_after_ms) and stale_after_ms >= 0 do
    call({:claim_skill_curation_cycle, now, stale_after_ms}, opts)
  end

  # --- computer history (MILESTONE_32 §7) ---------------------------------

  @doc "Record one agent read of history (metadata only — sink, window, count)."
  @spec computer_history_record_access(map(), keyword()) :: :ok | {:error, term()}
  def computer_history_record_access(access, opts \\ []) when is_map(access) do
    call({:computer_history_record_access, access}, opts)
  end

  @doc "Access-audit stats: `{count, last_read_ts | nil}`."
  @spec computer_history_access_stats(keyword()) ::
          {:ok, {non_neg_integer(), integer() | nil}} | {:error, term()}
  def computer_history_access_stats(opts \\ []) do
    call(:computer_history_access_stats, opts)
  end

  @doc "Keep the newest `max_rows` access rows, delete the rest. Returns the deleted count."
  @spec computer_history_cap_access_rows(pos_integer(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def computer_history_cap_access_rows(max_rows, opts \\ [])
      when is_integer(max_rows) and max_rows > 0 do
    call({:computer_history_cap_access_rows, max_rows}, opts)
  end

  @doc """
  Count of durable activity memories. `:kind` is `:all` (the default — both
  layers), `:session` or `:thread`; `:scope` is `:active` (the default) or `:all`,
  which counts retired thread rows too.
  """
  @spec computer_history_count_memories(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def computer_history_count_memories(opts \\ []) do
    call({:computer_history_count_memories, memory_kind(opts, :all), memory_scope(opts)}, opts)
  end

  defp memory_scope(opts) do
    scope = Keyword.get(opts, :scope, :active)

    if scope in [:active, :all] do
      scope
    else
      raise ArgumentError, "computer_history: unknown memory scope #{inspect(scope)}"
    end
  end

  # One place decides which layer a read means, and it refuses anything else
  # rather than silently reading both (§24.1).
  defp memory_kind(opts, default) do
    kind = Keyword.get(opts, :kind, default)

    if kind in [:all, :session, :thread] do
      kind
    else
      raise ArgumentError, "computer_history: unknown memory kind #{inspect(kind)}"
    end
  end

  # Whose notes a read takes (M97 §8.4): `:computer` is `:all` (the default), or
  # one machine's id, `""` for the home's own.
  defp memory_computer(opts) do
    case Keyword.get(opts, :computer, :all) do
      :all -> :all
      computer when is_binary(computer) -> computer
      other -> raise ArgumentError, "computer_history: unknown computer #{inspect(other)}"
    end
  end

  @doc "Insert one durable activity memory. Returns the new row id."
  @spec computer_history_insert_memory(map(), keyword()) :: {:ok, integer()} | {:error, term()}
  def computer_history_insert_memory(memory, opts \\ []) when is_map(memory) do
    call({:computer_history_insert_memory, memory}, opts)
  end

  @doc """
  The newest non-superseded memories ending at/after `since_ts` (Recent Activity
  source). `:kind` defaults to `:session` — the journal.
  """
  @spec computer_history_recent_memories(integer(), pos_integer(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def computer_history_recent_memories(since_ts, limit, opts \\ [])
      when is_integer(since_ts) and is_integer(limit) and limit > 0 do
    call(
      {:computer_history_recent_memories, since_ts, limit, memory_kind(opts, :session),
       memory_computer(opts)},
      opts
    )
  end

  @doc """
  Non-superseded activity memories intersecting [from_ts, to_ts] (recall_activity
  query). `:kind` defaults to `:session`.
  """
  @spec computer_history_memories_in_window(integer(), integer(), pos_integer(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def computer_history_memories_in_window(from_ts, to_ts, limit, opts \\ [])
      when is_integer(from_ts) and is_integer(to_ts) and is_integer(limit) and limit > 0 do
    call(
      {:computer_history_memories_in_window, from_ts, to_ts, limit, memory_kind(opts, :session),
       memory_computer(opts)},
      opts
    )
  end

  @doc "How many non-superseded memories of `:kind` (default `:session`) intersect the window."
  @spec computer_history_count_memories_in_window(integer(), integer(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def computer_history_count_memories_in_window(from_ts, to_ts, opts \\ [])
      when is_integer(from_ts) and is_integer(to_ts) do
    call(
      {:computer_history_count_memories_in_window, from_ts, to_ts, memory_kind(opts, :session),
       memory_computer(opts)},
      opts
    )
  end

  @doc "The active thread set (§24.3): non-superseded threads, most recently touched first."
  @spec computer_history_active_threads(pos_integer(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def computer_history_active_threads(limit, opts \\ [])
      when is_integer(limit) and limit > 0 do
    call({:computer_history_active_threads, limit}, opts)
  end

  @doc """
  Activity memories of `:kind` (default `:session`) with these ids, in the order
  given, regardless of supersession — the roll-up's citation lookup (§24.3).
  """
  @spec computer_history_memories_by_ids([integer()], keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def computer_history_memories_by_ids(ids, opts \\ []) when is_list(ids) do
    call({:computer_history_memories_by_ids, ids, memory_kind(opts, :session)}, opts)
  end

  @doc """
  Session notes written after `since_ts` (the roll-up's input), newest first;
  `machines:` (`:all`, the default, or the machine ids to read) narrows them.
  """
  @spec computer_history_session_notes_since(integer(), pos_integer(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def computer_history_session_notes_since(since_ts, limit, opts \\ [])
      when is_integer(since_ts) and is_integer(limit) and limit > 0 do
    call(
      {:computer_history_session_notes_since, since_ts, limit,
       Keyword.get(opts, :machines, :all)},
      opts
    )
  end

  @doc "How many session notes exist after `since_ts` (the roll-up's denominator), as above."
  @spec computer_history_count_session_notes_since(integer(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def computer_history_count_session_notes_since(since_ts, opts \\ [])
      when is_integer(since_ts) do
    call(
      {:computer_history_count_session_notes_since, since_ts, Keyword.get(opts, :machines, :all)},
      opts
    )
  end

  @doc """
  How many activity memories match `query` — the honest total behind
  `computer_history_search_memories/3`'s bounded page.
  """
  @spec computer_history_count_search_memories(String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, :empty_query | term()}
  def computer_history_count_search_memories(query, opts \\ []) when is_binary(query) do
    call({:computer_history_count_search_memories, query, memory_computer(opts)}, opts)
  end

  @doc """
  Topic search over activity memories of both kinds (§24.1). `query` is user
  text, quoted token by token — never FTS syntax. Returns `{:error, :empty_query}`
  when nothing searchable remains.
  """
  @spec computer_history_search_memories(String.t(), pos_integer(), keyword()) ::
          {:ok, [map()]} | {:error, :empty_query | term()}
  def computer_history_search_memories(query, limit, opts \\ [])
      when is_binary(query) and is_integer(limit) and limit > 0 do
    call({:computer_history_search_memories, query, limit, memory_computer(opts)}, opts)
  end

  @doc """
  Write one roll-up: supersede the current threads, insert the new set, stamp the
  mark — or write nothing when a purge issued after `read.purge_mark` reaches the
  `read.from_ts..read.to_ts` window the roll-up read (§24.3, §12).
  """
  @spec computer_history_write_rollup(
          [map()],
          integer(),
          %{purge_mark: non_neg_integer(), from_ts: integer(), to_ts: integer()},
          keyword()
        ) ::
          {:ok,
           %{
             written: non_neg_integer(),
             retired: non_neg_integer(),
             purged: non_neg_integer(),
             subjects: [String.t()]
           }}
          | {:error, term()}
  def computer_history_write_rollup(
        threads,
        now_ts,
        %{purge_mark: mark, from_ts: from_ts, to_ts: to_ts} = read,
        opts \\ []
      )
      when is_list(threads) and is_integer(now_ts) and is_integer(mark) and mark >= 0 and
             is_integer(from_ts) and is_integer(to_ts) do
    call({:computer_history_write_rollup, threads, now_ts, read}, opts)
  end

  @doc "Record that a roll-up call was made at `ts`, whatever it returned (the daily bound)."
  @spec computer_history_stamp_rollup_attempt(integer(), keyword()) :: :ok | {:error, term()}
  def computer_history_stamp_rollup_attempt(ts, opts \\ []) when is_integer(ts) do
    call({:computer_history_stamp_rollup_attempt, ts}, opts)
  end

  @doc """
  The purge mark: the id of the latest recorded purge (0 if none). Taken before a
  batch is read and handed to its write (§12).
  """
  @spec computer_history_purge_mark(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def computer_history_purge_mark(opts \\ []) when is_list(opts) do
    call(:computer_history_purge_mark, opts)
  end

  @doc "Ensure the summarizer singleton state row exists, then return it."
  @spec computer_history_ensure_state(keyword()) :: {:ok, map()} | {:error, term()}
  def computer_history_ensure_state(opts \\ []) do
    call(:computer_history_ensure_state, opts)
  end

  @doc "Read the summarizer singleton state row."
  @spec computer_history_fetch_state(keyword()) :: {:ok, map()} | {:error, :not_found | term()}
  def computer_history_fetch_state(opts \\ []) do
    call(:computer_history_fetch_state, opts)
  end

  @doc """
  One request about the home's notes from every machine (M97 §8.4, §8.5), served
  by the `Memory.Repo.ComputerHistorySql` function `op` names on this store's
  connection, its arguments `args` after the connection: `insert_note`, `noted`,
  `reaching_intervals`, `intervals_after`, `record_submission`,
  `record_delivered`, `request_off`, `clear_off`, `record_report`,
  `computer_rows`, `notes_by_computer`, `purge_notes`,
  `pause_window` or `prune_home_intervals`. Only `ComputerHistory`'s home half
  calls it.
  """
  @spec computer_history_home(atom(), list(), keyword()) :: term()
  def computer_history_home(op, args, opts \\ [])
      when op in @computer_history_home_ops and is_list(args) and is_list(opts),
      do: call({:computer_history_home, op, args}, opts)

  @doc """
  Allowlisted partial update of the singleton state row. Keys present in
  `attrs` are written (nil writes NULL); unknown keys raise. The retry/cadence
  policy lives in the Scheduler — this is storage only.
  """
  @spec update_skill_curation_state(map(), DateTime.t(), keyword()) ::
          {:ok, skill_curation_state_row()} | {:error, term()}
  def update_skill_curation_state(attrs, %DateTime{} = now, opts \\ [])
      when is_map(attrs) and map_size(attrs) > 0 do
    validate_settable_keys!(
      attrs,
      @skill_curation_state_timestamp_cols ++ @skill_curation_state_plain_cols,
      "skill_curation_state"
    )

    call({:update_skill_curation_state, attrs, now}, opts)
  end

  @spec insert_skill_curation_proposal(skill_curation_proposal_attrs(), keyword()) ::
          {:ok, skill_curation_proposal_row()} | {:error, term()}
  def insert_skill_curation_proposal(attrs, opts \\ []) when is_map(attrs) do
    call({:insert_skill_curation_proposal, attrs}, opts)
  end

  @spec get_skill_curation_proposal(String.t(), keyword()) ::
          {:ok, skill_curation_proposal_row()} | {:error, :not_found | term()}
  def get_skill_curation_proposal(token, opts \\ []) when is_binary(token) and token != "" do
    call({:get_skill_curation_proposal, token}, opts)
  end

  @doc """
  List proposal rows, optionally filtered by `:statuses` (list of status
  strings), `:kind`, `:skill_name`, or `:task_signature`. Rows cleared by
  unpark (`disposition_cleared_at` set) are excluded unless
  `include_cleared: true` — cleared rows keep their status for audit but leave
  the disposition derivation.
  """
  @spec list_skill_curation_proposals(map(), keyword()) ::
          {:ok, [skill_curation_proposal_row()]} | {:error, term()}
  def list_skill_curation_proposals(filter \\ %{}, opts \\ []) when is_map(filter) do
    call({:list_skill_curation_proposals, filter}, opts)
  end

  @doc """
  Single-use guarded transition: the row moves to `to_status` only while it
  still holds one of `expected_statuses` (peek/validate/take in the single
  writer, atomic per call). `attrs` may set `origin_channel`/`origin_chat_id`.
  """
  @spec transition_skill_curation_proposal(
          String.t(),
          String.t() | [String.t()],
          String.t(),
          map(),
          DateTime.t(),
          keyword()
        ) ::
          {:ok, skill_curation_proposal_row()}
          | {:error, :not_found | {:invalid_status, String.t()} | term()}
  def transition_skill_curation_proposal(
        token,
        expected_statuses,
        to_status,
        attrs,
        now,
        opts \\ []
      )
      when is_binary(token) and (is_binary(expected_statuses) or is_list(expected_statuses)) and
             is_binary(to_status) and is_map(attrs) do
    call(
      {:transition_skill_curation_proposal, token, List.wrap(expected_statuses), to_status, attrs,
       now},
      opts
    )
  end

  @doc """
  Cycle-start proposal sweep (§6.5), three bounded UPDATEs in one call:
  pending rows older than `supersession_days` expire (superseded — an age
  gate, so a manual re-review minutes later never nukes a fresh batch);
  deferred rows age by one cycle; deferred rows aged past
  `deferred_max_cycles` expire. Returns counts per action.
  """
  @spec sweep_skill_curation_proposals(DateTime.t(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, %{expired_pending: non_neg_integer(), expired_deferred: non_neg_integer()}}
          | {:error, term()}
  def sweep_skill_curation_proposals(
        %DateTime{} = now,
        supersession_days,
        deferred_max_cycles,
        opts \\ []
      )
      when is_integer(supersession_days) and supersession_days > 0 and
             is_integer(deferred_max_cycles) and deferred_max_cycles > 0 do
    call({:sweep_skill_curation_proposals, now, supersession_days, deferred_max_cycles}, opts)
  end

  @doc """
  Unpark (§6.5/§6.7): stamp `disposition_cleared_at` on the declined/expired
  rows selected by token or exact task signature, removing them from the
  disposition derivation while preserving their status for audit. Returns the
  number of rows cleared.
  """
  @spec clear_skill_curation_dispositions(
          %{token: String.t()} | %{task_signature: String.t()},
          DateTime.t(),
          keyword()
        ) :: {:ok, non_neg_integer()} | {:error, term()}
  def clear_skill_curation_dispositions(selector, %DateTime{} = now, opts \\ [])
      when is_map(selector) do
    call({:clear_skill_curation_dispositions, selector, now}, opts)
  end

  @spec insert_skill_curation_ledger(map(), keyword()) ::
          {:ok, skill_curation_ledger_row()} | {:error, term()}
  def insert_skill_curation_ledger(attrs, opts \\ []) when is_map(attrs) do
    call({:insert_skill_curation_ledger, attrs}, opts)
  end

  @spec get_skill_curation_ledger(String.t(), keyword()) ::
          {:ok, skill_curation_ledger_row()} | {:error, :not_found | term()}
  def get_skill_curation_ledger(skill_name, opts \\ [])
      when is_binary(skill_name) and skill_name != "" do
    call({:get_skill_curation_ledger, skill_name}, opts)
  end

  @spec list_skill_curation_ledger(map(), keyword()) ::
          {:ok, [skill_curation_ledger_row()]} | {:error, term()}
  def list_skill_curation_ledger(filter \\ %{}, opts \\ []) when is_map(filter) do
    call({:list_skill_curation_ledger, filter}, opts)
  end

  @spec update_skill_curation_ledger(String.t(), map(), keyword()) ::
          {:ok, skill_curation_ledger_row()} | {:error, :not_found | term()}
  def update_skill_curation_ledger(skill_name, attrs, opts \\ [])
      when is_binary(skill_name) and is_map(attrs) and map_size(attrs) > 0 do
    validate_settable_keys!(
      attrs,
      @skill_curation_ledger_timestamp_cols ++ @skill_curation_ledger_plain_cols,
      "skill_curation_ledger"
    )

    call({:update_skill_curation_ledger, skill_name, attrs}, opts)
  end

  defp validate_settable_keys!(attrs, allowed, table) do
    case Enum.reject(Map.keys(attrs), &(&1 in allowed)) do
      [] -> :ok
      unknown -> raise ArgumentError, "unknown #{table} column(s) #{inspect(unknown)}"
    end
  end

  @spec delete_skill_curation_ledger(String.t(), keyword()) :: :ok | {:error, term()}
  def delete_skill_curation_ledger(skill_name, opts \\ [])
      when is_binary(skill_name) and skill_name != "" do
    call({:delete_skill_curation_ledger, skill_name}, opts)
  end

  @spec upsert_resource(resource_attrs(), keyword()) :: {:ok, resource_row()} | {:error, term()}
  def upsert_resource(attrs, opts \\ []) when is_map(attrs) do
    call({:upsert_resource, attrs}, opts)
  end

  @spec get_resource(resource_selector(), keyword()) ::
          {:ok, resource_row()} | {:error, :not_found | term()}
  def get_resource(selector, opts \\ []) when is_map(selector) do
    call({:get_resource, selector}, opts)
  end

  @spec list_resources(map(), keyword()) :: {:ok, [resource_row()]} | {:error, term()}
  def list_resources(selector \\ %{}, opts \\ []) when is_map(selector) do
    call({:list_resources, selector}, opts)
  end

  @spec insert_revision(revision_attrs(), keyword()) ::
          {:ok, resource_revision_row()} | {:error, term()}
  def insert_revision(attrs, opts \\ []) when is_map(attrs) do
    call({:insert_revision, attrs}, opts)
  end

  @spec commit_resource_revision(map(), keyword()) ::
          {:ok, resource_revision_row() | :unchanged} | {:error, term()}
  def commit_resource_revision(attrs, opts \\ []) when is_map(attrs) do
    call({:commit_resource_revision, attrs}, opts)
  end

  @spec get_revision(map(), keyword()) ::
          {:ok, resource_revision_row()} | {:error, :not_found | term()}
  def get_revision(selector, opts \\ []) when is_map(selector) do
    call({:get_revision, selector}, opts)
  end

  @spec get_latest_revision(resource_selector(), keyword()) ::
          {:ok, resource_revision_row()} | {:error, :not_found | term()}
  def get_latest_revision(selector, opts \\ []) when is_map(selector) do
    call({:get_latest_revision, selector}, opts)
  end

  @spec list_revisions(resource_selector(), keyword()) ::
          {:ok, [resource_revision_row()]} | {:error, term()}
  def list_revisions(selector, opts \\ []) when is_map(selector) do
    call(
      {:list_revisions, selector, Keyword.get(opts, :limit, 20), Keyword.get(opts, :offset, 0)},
      opts
    )
  end

  @spec revision_count(resource_selector(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def revision_count(selector, opts \\ []) when is_map(selector) do
    call({:revision_count, selector}, opts)
  end

  @spec create_job_with_source(scheduled_job_attrs(), memory_source_attrs(), keyword()) ::
          {:ok, scheduled_job_row()} | {:error, term()}
  def create_job_with_source(job_attrs, source_attrs, opts \\ [])
      when is_map(job_attrs) and is_map(source_attrs) do
    call({:create_job_with_source, job_attrs, source_attrs}, opts)
  end

  @spec due_scheduled_jobs(DateTime.t(), keyword()) ::
          {:ok, [scheduled_job_row()]} | {:error, term()}
  def due_scheduled_jobs(%DateTime{} = now, opts \\ []) do
    call({:due_scheduled_jobs, now, Keyword.get(opts, :limit, 20)}, opts)
  end

  @spec next_scheduled_job(keyword()) :: {:ok, scheduled_job_row() | nil} | {:error, term()}
  def next_scheduled_job(opts \\ []) do
    call(:next_scheduled_job, opts)
  end

  @spec claim_due_job(String.t(), scheduled_job_attrs(), job_run_attrs(), DateTime.t(), keyword()) ::
          {:ok, {scheduled_job_row(), job_run_row()}} | {:error, term()}
  def claim_due_job(id, job_attrs, run_attrs, %DateTime{} = now, opts \\ [])
      when is_binary(id) and is_map(job_attrs) and is_map(run_attrs) do
    call({:claim_due_job, id, job_attrs, run_attrs, now}, opts)
  end

  @spec claim_job_now(String.t(), scheduled_job_attrs(), job_run_attrs(), keyword()) ::
          {:ok, {scheduled_job_row(), job_run_row()}} | {:error, term()}
  def claim_job_now(id, job_attrs, run_attrs, opts \\ [])
      when is_binary(id) and is_map(job_attrs) and is_map(run_attrs) do
    call({:claim_job_now, id, job_attrs, run_attrs}, opts)
  end

  @doc """
  Claims one cue run of the task job `job_id` (M60 §9.2): in one
  `BEGIN IMMEDIATE`, the task's oldest eligible `passed` delivery
  (`CuesRunsSql.eligible_delivery/3`), the job taken with `state: "running"`
  for every schedule kind, the run inserted with `trigger: "cue"` and
  `cue_delivery_id`, and the delivery moved `passed → claimed` with
  `claimed_run_id`. `{:error, :nothing_due}` when the task has no eligible
  delivery (nothing written); `{:error, :busy}` when the write lock is held.
  """
  @spec claim_cue_run(String.t(), job_run_attrs(), DateTime.t(), keyword()) ::
          {:ok, %{job: scheduled_job_row(), run: job_run_row(), delivery: map()}}
          | {:error, :nothing_due | :busy | term()}
  def claim_cue_run(job_id, run_attrs, %DateTime{} = now, opts \\ [])
      when is_binary(job_id) and is_map(run_attrs) do
    call({:claim_cue_run, job_id, run_attrs, now}, opts)
  end

  @doc """
  Claims the run of a watcher's follow-up for its `starting` trigger
  `trigger_id` (M60_WATCHER_CODING_RUNS.md §4.2): in one `BEGIN IMMEDIATE`,
  the trigger read while `starting`, its job taken with `state: "running"`,
  the run inserted with `trigger: "watcher"`, and the trigger moved to
  `started` with the run's id. A job that cannot take a run (one still
  running, paused, or gone) refuses the trigger in that transaction with
  Fermix's sentence, and the answer is `{:ok, {:refused, trigger}}`.
  `{:error, :nothing_due}` when the trigger is not `starting`.
  """
  @spec claim_follow_up_run(String.t(), job_run_attrs(), DateTime.t(), keyword()) ::
          {:ok, {:started, %{job: scheduled_job_row(), run: job_run_row(), trigger: map()}}}
          | {:ok, {:refused, map()}}
          | {:error, :nothing_due | :busy | term()}
  def claim_follow_up_run(trigger_id, run_attrs, %DateTime{} = now, opts \\ [])
      when is_binary(trigger_id) and is_map(run_attrs) do
    call({:claim_follow_up_run, trigger_id, run_attrs, now}, opts)
  end

  @spec upsert_scheduled_job(scheduled_job_attrs(), keyword()) ::
          {:ok, scheduled_job_row()} | {:error, term()}
  def upsert_scheduled_job(attrs, opts \\ []) when is_map(attrs) do
    call({:upsert_scheduled_job, attrs}, opts)
  end

  @doc """
  Writes only the given columns of one scheduled job, in place, and returns
  the row and the heals its write superseded.

  The owner's pause, resume and edits go through it, so an owner write never
  carries back a stale copy of a column it does not own: a run's release
  (`state` from `running`, `last_*`) can land between the owner's read and its
  write. Only owner-editable fields are accepted; any other key raises in the
  caller. A write that moves the job's definition
  (`Jobs.HealDecision.job_version/1`) closes the job's waiting heal proposal
  superseded in the same transaction (M106 §5.7). A pause and a resume move
  it too (`enabled?` is part of the definition), so they supersede a waiting
  proposal as an edit does; a run's claim and settle write elsewhere and move
  none. Every write here, whatever value it leaves, also marks the job's
  `diagnosing` heal written-under (JOB-12), so that heal run's move is not
  made.
  """
  @spec update_scheduled_job_fields(String.t(), map(), keyword()) ::
          {:ok, scheduled_job_row(), [String.t()]} | {:error, :not_found | term()}
  def update_scheduled_job_fields(id, fields, opts \\ [])
      when is_binary(id) and is_map(fields) and map_size(fields) > 0 do
    call({:update_scheduled_job_fields, id, scheduled_job_field_assignments!(fields)}, opts)
  end

  @doc """
  A job write that belongs to a heal (M106 §5.6, §5.7, D5): ONE `BEGIN
  IMMEDIATE` that checks the caller's right to the heal and that the job is
  still the version the write was drawn for (`Jobs.HealDecision.job_version/1`
  against the version `claim` names), then writes the given columns as
  `update_scheduled_job_fields/3` writes an owner's edit, pause or resume (the
  follow-up approval and the retry cleared with it) and writes the heal, and
  commits both or neither.

  `claim` is whose write it is:

    * `{:heal_run, lease_token, record, now}`: a heal run's move (a raised
      limit, a pause). The heal must be `diagnosing` under `lease_token`
      (`{:error, :lease_lost}` otherwise), the version is
      `record.change_job_digest`, and the heal's write is the decision's
      record (`record`, as `{:decided, ...}` writes it), under the lease. A
      heal an owner's write marked since its claim (`owner_wrote_at`, JOB-12)
      is treated as a moved version, whatever the job's value.
    * `{:answer, answer}`: the owner's answer applying a waiting proposal
      (`Jobs.HealAnswer`), `answer` its time and `decided_from`. The heal
      must be the job's waiting proposal on its first conclusion, unanswered
      (`{:error, :not_waiting}` otherwise), the version is the heal's
      `change_job_digest`, and the heal's write is the move to watching with
      the answer.

  `{:ok, {:written, job, heal}}` after both writes. A job whose version moved
  gets nothing written: for a heal run nothing at all is written
  (`{:ok, {:moved_on, heal}}`, the heal as it stands, for the caller to record
  its plan refused), and for the owner's answer the heal closes superseded
  with the answer recorded (`{:ok, {:moved_on, heal}}`).
  """
  @spec heal_job_write(String.t(), String.t(), map(), JobHealsSql.claim(), keyword()) ::
          {:ok, {:written, scheduled_job_row(), map()} | {:moved_on, map()}}
          | {:error, :lease_lost | :not_waiting | term()}
  def heal_job_write(heal_id, job_id, fields, claim, opts \\ [])
      when is_binary(heal_id) and is_binary(job_id) and is_map(fields) and map_size(fields) > 0 and
             is_tuple(claim) do
    true = JobHealsSql.claim?(claim)

    call(
      {:heal_job_write, heal_id, job_id, scheduled_job_field_assignments!(fields), claim},
      opts
    )
  end

  @doc """
  The Scheduler's stale skip of `job`, the job as its due scan read it: the
  next run moves from the stale instant read (`job.next_run_at`) to
  `next_run_at`, and `updated_at` to `now`, in one guarded `UPDATE` of those
  two columns, only while the job is still enabled, `scheduled` and due at
  that instant. `last_run_at` and `last_status` are left as they are, since
  no run happened.

  This, `expire_scheduled_job/3` and `disable_scheduled_job/4` are the
  Scheduler's own writes of a job: none is a whole row from an earlier read,
  and none inserts a job. A write that landed since the scan (an owner's
  pause, edit or removal, a heal's write, a run's claim or settle) keeps what
  it wrote: one that moved what the guard reads leaves this write changing
  no row, `{:ok, :unchanged}`, and any other keeps the columns this write
  does not set. They are the engine's moves, not the owner's: none marks a
  diagnosing heal written-under or supersedes a waiting proposal
  (`update_scheduled_job_fields/3`). `{:ok, job}` is the row as written.
  """
  @spec advance_stale_scheduled_job(scheduled_job_row(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, scheduled_job_row() | :unchanged} | {:error, term()}
  def advance_stale_scheduled_job(
        %{id: id, next_run_at: %DateTime{} = stale_at},
        %DateTime{} = next_run_at,
        %DateTime{} = now,
        opts \\ []
      )
      when is_binary(id) do
    call({:advance_stale_scheduled_job, id, stale_at, next_run_at, now}, opts)
  end

  @doc """
  The Scheduler's expiry of job `id`: it is left disabled and `completed`,
  with no next run, `last_status` `"expired"`, no `last_error` and
  `updated_at` `now`, in one guarded `UPDATE` of those columns, only while
  the job is still enabled and `scheduled` and its `expires_at` has passed as
  of `now`. One of the Scheduler's own writes of a job, with the outcomes
  `advance_stale_scheduled_job/4` gives.
  """
  @spec expire_scheduled_job(String.t(), DateTime.t(), keyword()) ::
          {:ok, scheduled_job_row() | :unchanged} | {:error, term()}
  def expire_scheduled_job(id, %DateTime{} = now, opts \\ []) when is_binary(id) do
    call({:expire_scheduled_job, id, now}, opts)
  end

  @doc """
  The Scheduler's disable of `job`, the job as its due scan read it, whose
  schedule no longer parses: it is left `disabled` and not enabled, with
  `last_error` and `updated_at` `now`, in one guarded `UPDATE` of those
  columns, only while the job is still enabled and `scheduled` and still
  carries the `schedule_expr` and `timezone` read, so an owner who fixed the
  schedule since keeps the fix. One of the Scheduler's own writes of a job,
  with the outcomes `advance_stale_scheduled_job/4` gives.
  """
  @spec disable_scheduled_job(scheduled_job_row(), String.t(), DateTime.t(), keyword()) ::
          {:ok, scheduled_job_row() | :unchanged} | {:error, term()}
  def disable_scheduled_job(
        %{id: id, schedule_expr: schedule_expr, timezone: timezone},
        last_error,
        %DateTime{} = now,
        opts \\ []
      )
      when is_binary(id) and is_binary(schedule_expr) and is_binary(timezone) and
             is_binary(last_error) do
    call({:disable_scheduled_job, id, schedule_expr, timezone, last_error, now}, opts)
  end

  @spec get_scheduled_job(String.t(), keyword()) ::
          {:ok, scheduled_job_row()} | {:error, :not_found | term()}
  def get_scheduled_job(id, opts \\ []) when is_binary(id) do
    call({:get_scheduled_job, id}, opts)
  end

  @spec list_scheduled_jobs(map(), keyword()) :: {:ok, [scheduled_job_row()]} | {:error, term()}
  def list_scheduled_jobs(selector \\ %{}, opts \\ []) when is_map(selector) do
    call({:list_scheduled_jobs, selector}, opts)
  end

  @spec delete_scheduled_job(String.t(), keyword()) :: :ok | {:error, term()}
  def delete_scheduled_job(id, opts \\ []) when is_binary(id) do
    call({:delete_scheduled_job, id}, opts)
  end

  @spec delete_scheduled_job_if_idle(String.t(), keyword()) :: :ok | {:error, term()}
  def delete_scheduled_job_if_idle(id, opts \\ []) when is_binary(id) do
    call({:delete_scheduled_job_if_idle, id}, opts)
  end

  @spec upsert_job_run(job_run_attrs(), keyword()) :: {:ok, job_run_row()} | {:error, term()}
  def upsert_job_run(attrs, opts \\ []) when is_map(attrs) do
    call({:upsert_job_run, attrs}, opts)
  end

  @doc """
  Stamps `job_runs.tools_started_at` with `at`, the moment the run's first tool
  starts, before that tool runs (`Jobs.Runner`'s gate), unless it is already
  set: the compare-and-set a cue run's mandate gate uses
  (`CuesMandateSql.mark_tools_started/3`), so a second stamp, the gate and the
  run's own settle keep whichever came first. `:ok` whether or not it wrote; a
  run id with no row writes nothing.
  """
  @spec mark_job_run_tools_started(String.t(), DateTime.t(), keyword()) :: :ok | {:error, term()}
  def mark_job_run_tools_started(run_id, %DateTime{} = at, opts \\ [])
      when is_binary(run_id) and is_list(opts) do
    call({:mark_job_run_tools_started, run_id, at}, opts)
  end

  @spec get_job_run(String.t(), keyword()) :: {:ok, job_run_row()} | {:error, :not_found | term()}
  def get_job_run(id, opts \\ []) when is_binary(id) do
    call({:get_job_run, id}, opts)
  end

  @spec list_job_runs(map(), keyword()) :: {:ok, [job_run_row()]} | {:error, term()}
  def list_job_runs(selector \\ %{}, opts \\ []) when is_map(selector) do
    call({:list_job_runs, selector, Keyword.get(opts, :limit, 20)}, opts)
  end

  @final_job_run_statuses ["ok", "error", "timeout"]

  @doc """
  Settles a claimed run: writes its final row and releases its job in one
  `BEGIN IMMEDIATE` transaction, the mirror of the claim that took the job.

  Refuses with `{:error, :run_not_active}` unless the run row is still
  `queued`/`running`, so only the run that holds the job can release it. The
  release is one column-targeted `UPDATE`: `running` becomes `scheduled`, any
  other state (a pause or resume that landed mid-run) is kept, and a `once` job
  becomes `completed` and disabled with no next run. The job's `last_run_at`,
  `last_status` and `last_error` are the run's `completed_at`, `status` and
  `error`.

  `settle_by` is how the run ended, the cue settle's vocabulary for a
  scheduled run: `:ok` for an ok run, the runner's `{:failed, :provider}` or
  `{:failed, :other}`, or `:scheduler` for a reap or a monitored crash. In the
  same transaction the run's retry is decided and stored (M106 §5.3,
  `JobRetriesSql.settle/4`), and then what the heals make of it (M106 §5.4,
  `JobHealsSql.settle/5`). The settlement says what became of the run:
  `disposition` `:none`, `:retry` or `:exhausted`, with `attempts` and
  `retry_at`; `heal`, for a failure, `:none` (retried), `{:opened, id}`,
  `{:joined, id}`, `{:verdict, id}`, `:quiet` or `:out_of_scope`, with the
  `failure_kind`, `subject_kind` and `subject_id` it took; and `healed`, the
  heals an ok run closed. An ok run whose tool never once succeeded, as in
  the job's two runs before it (M106 §6, `Jobs.Degraded`), keeps its own row
  ok and gives its heal the kind `tool_never_succeeded`.

  A failed run carries its `failure_kind` and its `heal_facts`: the
  owner-facing `failure_text`, the provider's own `failure_words` when it gave
  any, and the `provider` the failure names, or nil. An ok run may carry
  `heal_facts` with the `provider` it ran on. Any run may carry its
  `tool_tally` (M106 §6), stored with its facts.
  """
  @spec settle_job_run(job_run_attrs(), Retry.settle_by(), keyword()) ::
          {:ok, {job_run_row(), scheduled_job_row(), map()}}
          | {:error, :run_not_active | term()}
  def settle_job_run(
        %{id: id, status: status, completed_at: %DateTime{}} = attrs,
        settle_by,
        opts \\ []
      )
      when is_binary(id) and status in @final_job_run_statuses and
             ((status == "ok" and settle_by == :ok) or
                (status != "ok" and
                   settle_by in [{:failed, :provider}, {:failed, :other}, :scheduler] and
                   is_binary(attrs.failure_kind) and is_binary(attrs.heal_facts.failure_text))) do
    :ok = validate_heal_facts!(Map.get(attrs, :heal_facts, %{}))
    call({:settle_job_run, attrs, settle_by}, opts)
  end

  defp validate_heal_facts!(facts) when is_map(facts) do
    for key <- [:provider, :failure_words],
        value = Map.get(facts, key),
        not is_nil(value) and not is_binary(value) do
      raise ArgumentError, "heal fact #{key} must be a string or nil, got: #{inspect(value)}"
    end

    :ok
  end

  @doc """
  Serves one request about the heals (M106 §5.4) with `Memory.Repo.JobHealsSql`,
  a `handle(conn, request)` with one head per request tuple. The settle opens
  and closes heals; `Jobs.Scheduler`, `Jobs.HealRun` and `list_jobs` read and
  move them here.
  """
  @spec job_heals_call(tuple() | atom(), keyword()) :: term()
  def job_heals_call(request, opts \\ []) when is_list(opts),
    do: call({:job_heals, request}, opts)

  @doc """
  The retry `job_id` holds (M106 §5.3): its count of retried failures in a row
  and the time of its pending retry (nil when its next run is the retry or a
  claim took it), or nil when it holds none.
  """
  @spec get_job_retry(String.t(), keyword()) ::
          {:ok, JobRetriesSql.retry() | nil} | {:error, term()}
  def get_job_retry(job_id, opts \\ []) when is_binary(job_id) do
    call({:get_job_retry, job_id}, opts)
  end

  @doc """
  Claims the run of a job whose retry time has passed (M106 §5.3), through the
  claim every run takes: in one `BEGIN IMMEDIATE`, the job read while enabled,
  `scheduled` and holding a retry due at or before `now`, taken with
  `job_attrs` (which leaves `next_run_at` as it is), the run inserted, and the
  retry's time cleared with its count kept. `{:error, :not_due}` when it holds
  no such retry.
  """
  @spec claim_retry_job(
          String.t(),
          scheduled_job_attrs(),
          job_run_attrs(),
          DateTime.t(),
          keyword()
        ) :: {:ok, {scheduled_job_row(), job_run_row()}} | {:error, term()}
  def claim_retry_job(id, job_attrs, run_attrs, %DateTime{} = now, opts \\ [])
      when is_binary(id) and is_map(job_attrs) and is_map(run_attrs) do
    call({:claim_retry_job, id, job_attrs, run_attrs, now}, opts)
  end

  @doc """
  Drops `job_id`'s retry when it was due at or before `cutoff` (the
  Scheduler's freshness window): its time is cleared and its count kept, so
  the job's next run is the retry. A later retry is left as it is.
  """
  @spec drop_stale_job_retry(String.t(), DateTime.t(), keyword()) :: :ok | {:error, term()}
  def drop_stale_job_retry(job_id, %DateTime{} = cutoff, opts \\ []) when is_binary(job_id) do
    call({:drop_stale_job_retry, job_id, cutoff}, opts)
  end

  @cue_settles [:ignored, :acted, {:failed, :provider}, {:failed, :other}, :scheduler]

  @doc """
  Settles a cue run (M60 §9.4): its final row, its job's release and its
  delivery's move, in one `BEGIN IMMEDIATE`. `settle_job_run/3` refuses a cue
  run (`{:error, :cue_run}`), so no path releases one without moving its
  delivery.

  `settle_by` is the runner's outcome (`:ignored`, `:acted`,
  `{:failed, :provider}`, `{:failed, :other}`) or `:scheduler` for a reap or a
  monitored crash, which reads the run row instead
  (`CuesRunsSql.settle_delivery/4` has the mapping). The release moves the job
  from `running` back to `scheduled` and leaves `last_run_at`, `last_status`
  and `last_error` as they were. `{:error, :run_not_active}` when the run
  already settled: nothing is written, the delivery included. The settlement
  says what became of the delivery (`disposition` `:acked`, `:retry`,
  `:exhausted` or `:untouched`).
  """
  @spec settle_cue_run(job_run_attrs(), CuesRunsSql.settle_by(), keyword()) ::
          {:ok, {job_run_row(), scheduled_job_row(), CuesRunsSql.settlement()}}
          | {:error, :run_not_active | :not_a_cue_run | term()}
  def settle_cue_run(
        %{id: id, status: status, completed_at: %DateTime{}} = attrs,
        settle_by,
        opts \\ []
      )
      when is_binary(id) and status in @final_job_run_statuses and settle_by in @cue_settles do
    call({:settle_cue_run, attrs, settle_by}, opts)
  end

  # Two index reads, each bounded by the limit: the active rows through
  # idx_job_runs_status_created, the pending deliveries through the partial
  # idx_job_runs_pending_delivery. The outer sort orders at most twice the
  # limit, active rows first, so a pass never reads the run history. Each
  # row's facts are read by name (`@job_run_select`).
  @unsettled_job_runs_sql """
  SELECT #{@job_run_column_list_runs}, f.failure_kind, f.tool_timeline_json, f.tool_tally_json
  FROM (
    SELECT #{@job_run_column_list} FROM (
      SELECT #{@job_run_column_list} FROM job_runs
      WHERE status IN ('queued', 'running')
      ORDER BY created_at ASC, id ASC
      LIMIT ?
    )
    UNION ALL
    SELECT #{@job_run_column_list} FROM (
      SELECT #{@job_run_column_list} FROM job_runs
      WHERE delivery_status = 'pending'
      ORDER BY created_at ASC, id ASC
      LIMIT ?
    )
  ) AS runs
  LEFT JOIN job_run_facts f ON f.run_id = runs.id
  ORDER BY CASE WHEN runs.status IN ('queued', 'running') THEN 0 ELSE 1 END,
    runs.created_at ASC, runs.id ASC
  LIMIT ?
  """

  @doc """
  Job runs whose runner still owes a write, oldest first within each group:
  every `queued`/`running` row (it still holds its job), then every row whose
  delivery is still `pending`. An active row carries delivery `none`, so the
  groups never overlap. The Scheduler's reconciliation reads it to adopt the
  runs a live runner still holds and to settle the rest.

  The claim guard (`ensure_no_active_job_run`) keeps to the active group: a
  slow send never blocks the job's next run.
  """
  @spec unsettled_job_runs(keyword()) :: {:ok, [job_run_row()]} | {:error, term()}
  def unsettled_job_runs(opts \\ []) when is_list(opts) do
    call({:unsettled_job_runs, Keyword.get(opts, :limit, 50)}, opts)
  end

  @doc """
  The SQL behind `unsettled_job_runs/1`; its three `?` all take the limit.
  Public so a test can `EXPLAIN QUERY PLAN` it: the pass runs every 60 s over a
  table that is never pruned, so it must stay an index read.
  """
  @spec unsettled_job_runs_sql() :: String.t()
  def unsettled_job_runs_sql, do: @unsettled_job_runs_sql

  @doc "A home-side coding operation. Machine admission belongs to Harness.MachineStore."
  @spec coding(atom() | tuple(), keyword()) :: {:ok, term()} | {:error, term()}
  def coding(operation, opts \\ [])
      when (is_atom(operation) or is_tuple(operation)) and is_list(opts) do
    call({:coding, operation}, Keyword.put(opts, :on_timeout, :error))
  end

  @doc "Queue withdrawal in the same writer as Continue. Never block the device registry on SQLite."
  @spec revoke_coding_device(GenServer.server(), String.t()) :: :ok
  def revoke_coding_device(server, device) when is_binary(device) and device != "" do
    case GenServer.whereis(server) do
      nil -> Logger.error("The home writer is unavailable for Code device withdrawal")
      pid -> GenServer.cast(pid, {:revoke_coding_device, device})
    end
  end

  @doc "Publish a reserved one-shot run to the home delivery projection."
  @spec admit_harness_run(harness_run_attrs(), String.t(), keyword()) ::
          {:ok, harness_run_row()} | {:error, term()}
  def admit_harness_run(attrs, executor_id, opts \\ [])
      when is_map(attrs) and is_binary(executor_id) and is_list(opts) do
    call({:admit_harness_run, attrs, executor_id}, opts)
  end

  @doc """
  Transitions an active run to a terminal `status`, setting `completed_at` and
  releasing its workspace locks (only active rows hold locks).

  Guarded on the current status still being active: a second terminalize of the
  same run returns `{:error, :already_terminal}`; an unknown id returns
  `{:error, :not_found}`.
  """
  @spec terminalize_harness_run(String.t(), String.t(), map(), keyword()) ::
          {:ok, harness_run_row()} | {:error, :already_terminal | :not_found | term()}
  def terminalize_harness_run(id, status, fields, opts \\ [])
      when is_binary(id) and is_binary(status) and is_map(fields) do
    call({:terminalize_harness_run, id, status, fields}, opts)
  end

  @spec update_harness_run(String.t(), map(), keyword()) ::
          {:ok, harness_run_row()} | {:error, :not_found | term()}
  def update_harness_run(id, fields, opts \\ [])
      when is_binary(id) and is_map(fields) and map_size(fields) > 0 do
    call({:update_harness_run, id, fields}, opts)
  end

  @doc """
  Transitions a local run `starting` → `running` on its first stream event via a
  single guarded UPDATE. A terminal or already-`running` row is left untouched
  (the current row is returned); an unknown id is `{:error, :not_found}`.
  """
  @spec mark_harness_run_running(String.t(), keyword()) ::
          {:ok, harness_run_row()} | {:error, :not_found | term()}
  def mark_harness_run_running(id, opts \\ []) when is_binary(id) do
    call({:mark_harness_run_running, id}, opts)
  end

  @spec get_harness_run(String.t(), keyword()) ::
          {:ok, harness_run_row()} | {:error, :not_found | term()}
  def get_harness_run(id, opts \\ []) when is_binary(id) do
    call({:get_harness_run, id}, opts)
  end

  @doc """
  The runs that name `parent_id` as the finished run they continued (a coding
  run's follow-up turn launched them), from `harness_run_continuations`.
  """
  @spec harness_run_children(String.t(), keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def harness_run_children(parent_id, opts \\ []) when is_binary(parent_id) do
    call({:harness_run_children, parent_id}, opts)
  end

  @spec list_harness_runs(map(), keyword()) :: {:ok, [harness_run_row()]} | {:error, term()}
  def list_harness_runs(selector \\ %{}, opts \\ []) when is_map(selector) do
    call({:list_harness_runs, selector, Keyword.get(opts, :limit, 50)}, opts)
  end

  @spec active_harness_runs(keyword()) :: {:ok, [harness_run_row()]} | {:error, term()}
  def active_harness_runs(opts \\ []) do
    call(:active_harness_runs, opts)
  end

  @spec pending_harness_deliveries(DateTime.t(), keyword()) ::
          {:ok, [harness_run_row()]} | {:error, term()}
  def pending_harness_deliveries(%DateTime{} = now, opts \\ []) do
    call({:pending_harness_deliveries, now}, opts)
  end

  @doc """
  Runs whose vendor-config change (GAP3-1) is recorded and not yet resolved,
  oldest first.
  """
  @spec unresolved_harness_vendor_config(keyword()) ::
          {:ok, [harness_run_row()]} | {:error, term()}
  def unresolved_harness_vendor_config(opts \\ []) do
    call(:unresolved_harness_vendor_config, opts)
  end

  @spec upsert_memory_source(memory_source_attrs(), keyword()) ::
          {:ok, memory_source_row()} | {:error, term()}
  def upsert_memory_source(attrs, opts \\ []) when is_map(attrs) do
    call({:upsert_memory_source, attrs}, opts)
  end

  @spec get_memory_source(String.t(), keyword()) ::
          {:ok, memory_source_row()} | {:error, :not_found | term()}
  def get_memory_source(id, opts \\ []) when is_binary(id) do
    call({:get_memory_source, id}, opts)
  end

  @spec list_memory_sources(map(), keyword()) :: {:ok, [memory_source_row()]} | {:error, term()}
  def list_memory_sources(selector \\ %{}, opts \\ []) when is_map(selector) do
    call({:list_memory_sources, selector}, opts)
  end

  @doc """
  Creates a temporal event and its planner-produced reminder occurrences in one
  transaction (MILESTONE_30 §7.1).

  An identical repeat create resolves to the existing active event
  (`{:existing, ...}`) instead of a duplicate; a same-identity create with a
  different date, plan, or target is
  `{:error, {:identity_conflict, existing_event_row}}` — the twin it collided
  with comes back so the caller can quote the stored date rather than describe
  the collision in the abstract — and belongs in `update_temporal_event/5`.
  Cancelled and completed rows never block a new active event. Byte caps and
  the fixed-width UTC timestamp form are enforced here, in the caller, so
  invalid input never reaches the single writer.
  """
  @spec create_temporal_event(map(), map(), DateTime.t(), keyword()) ::
          {:ok, {:created | :existing, temporal_event_row(), [reminder_occurrence_row()]}}
          | {:error, {:identity_conflict, temporal_event_row()} | term()}
  def create_temporal_event(attrs, plan, %DateTime{} = now, opts \\ [])
      when is_map(attrs) and is_map(plan) do
    with {:ok, event} <- TemporalSql.normalize_event_attrs(attrs, now),
         {:ok, rows} <- TemporalSql.normalize_plan(plan, now) do
      call({:create_temporal_event, event, rows}, opts)
    end
  end

  @doc """
  Applies an event edit in one transaction (§7.3): refuse while a reminder of
  this event is `delivering`, validate the merged event, bump `revision`,
  cancel pending rows of older revisions, keep delivered/failed history
  immutable, and materialize the new plan.
  """
  @spec update_temporal_event(String.t(), map(), map(), DateTime.t(), keyword()) ::
          {:ok, {temporal_event_row(), [reminder_occurrence_row()]}}
          | {:error, :not_found | :not_active | :delivery_in_progress | term()}
  def update_temporal_event(id, fields, plan, %DateTime{} = now, opts \\ [])
      when is_binary(id) and is_map(fields) and is_map(plan) do
    {:ok, stamp} = TemporalSql.timestamp(now)

    with {:ok, columns} <- TemporalSql.normalize_event_fields(fields),
         {:ok, rows} <- TemporalSql.normalize_plan(plan, now) do
      call({:update_temporal_event, id, columns, rows, stamp}, opts)
    end
  end

  @doc "Soft-cancels an event and its unsent reminders; sent history stays queryable."
  @spec cancel_temporal_event(String.t(), DateTime.t(), keyword()) ::
          {:ok, temporal_event_row()}
          | {:error, :not_found | :delivery_in_progress | term()}
  def cancel_temporal_event(id, %DateTime{} = now, opts \\ []) when is_binary(id) do
    {:ok, stamp} = TemporalSql.timestamp(now)
    call({:cancel_temporal_event, id, stamp}, opts)
  end

  @doc """
  Idempotent materialization for the annual horizon (§9.2): re-reads the event
  under `expected_revision`, inserts the plan's rows with conflict-ignore
  semantics, and advances `next_occurrence_on`/`materialized_through_on`.
  Returns `{:error, :stale_event_revision}` without writes when an edit won the
  race.
  """
  @spec materialize_temporal_occurrences(
          String.t(),
          pos_integer(),
          map(),
          DateTime.t(),
          keyword()
        ) ::
          {:ok, %{inserted: non_neg_integer(), event: temporal_event_row()}}
          | {:error, :not_found | :stale_event_revision | term()}
  def materialize_temporal_occurrences(id, expected_revision, plan, %DateTime{} = now, opts \\ [])
      when is_binary(id) and is_integer(expected_revision) and expected_revision > 0 and
             is_map(plan) do
    {:ok, stamp} = TemporalSql.timestamp(now)

    with {:ok, rows} <- TemporalSql.normalize_plan(plan, now) do
      call({:materialize_temporal_occurrences, id, expected_revision, rows, stamp}, opts)
    end
  end

  @doc """
  Defers one reminder into a source-linked ad-hoc row, in one transaction (§20).

  `attrs` carries the caller-assigned `:id`, the `:source_reminder_id`, the new
  `:scheduled_for`, the `:valid_until` the Registry computed, the `:owner_id`
  asking, and `:selection` — `:explicit` when the owner named the reminder,
  `:resolved` when it came from the outbox lookup.

  Returns `{:existing, row}` when a LIVE row (pending or mid-send) already holds
  that instant — no writes at all — otherwise `{:created, row,
  superseded_ids}` where the ids are the other active snoozes of the same source
  this call retired. A terminal row at that instant is revived in place rather
  than duplicated, because the source/instant pair is unique regardless of
  status. A completed one-time parent is reactivated in the same transaction; if
  its identity is already held by a live event the whole call fails
  `:dedupe_conflict` and no snooze row exists. While any sibling snooze of the
  same source is mid-send the whole call fails `:snooze_delivery_in_progress`.
  """
  @spec snooze_temporal_reminder(map(), DateTime.t(), keyword()) ::
          {:ok, {:created, reminder_occurrence_row(), [String.t()]}}
          | {:ok, {:existing, reminder_occurrence_row()}}
          | {:error,
             :not_found
             | :parent_cancelled
             | :source_terminal
             | :source_delivering
             | :snooze_delivery_in_progress
             | :dedupe_conflict
             | term()}
  def snooze_temporal_reminder(attrs, %DateTime{} = now, opts \\ []) when is_map(attrs) do
    with {:ok, normalized} <- TemporalSql.normalize_snooze_attrs(attrs, now) do
      call({:snooze_temporal_reminder, normalized}, opts)
    end
  end

  @doc """
  The most recently delivered reminder in one exact delivery target, or `nil`.

  `target` needs `:platform`, `:destination`, `:thread_scope`, `:owner_id`, and
  a `:since` lookback floor. This is the only lookup behind "snooze that"; it
  never widens any of those predicates.
  """
  @spec latest_delivered_reminder(map(), keyword()) ::
          {:ok, reminder_occurrence_row() | nil} | {:error, term()}
  def latest_delivered_reminder(target, opts \\ []) when is_map(target) do
    with {:ok, normalized} <- TemporalSql.normalize_snooze_target(target) do
      call({:latest_delivered_reminder, normalized}, opts)
    end
  end

  @doc """
  Claims at most `limit` due reminders (§10.2). Each row is re-read inside its
  own `BEGIN IMMEDIATE` and must still be pending, under the attempt cap, due,
  unexpired, and matching its event's active revision; the claim consumes one
  logical attempt before any external I/O.
  """
  @spec claim_due_reminders(DateTime.t(), pos_integer(), keyword()) ::
          {:ok, [reminder_occurrence_row()]} | {:error, term()}
  def claim_due_reminders(%DateTime{} = now, limit, opts \\ [])
      when is_integer(limit) and limit > 0 do
    {:ok, stamp} = TemporalSql.timestamp(now)
    call({:claim_due_reminders, stamp, limit}, opts)
  end

  @doc "Settles a claimed reminder as delivered. Guarded on `delivering`."
  @spec temporal_reminder_delivered(String.t(), DateTime.t(), keyword()) ::
          {:ok, reminder_occurrence_row()}
          | {:error, :not_found | :not_delivering | term()}
  def temporal_reminder_delivered(id, %DateTime{} = sent_at, opts \\ []) when is_binary(id) do
    {:ok, stamp} = TemporalSql.timestamp(sent_at)
    call({:temporal_reminder_delivered, id, stamp}, opts)
  end

  @doc """
  Settles a failed attempt (§11.4): `pending` at `next_ready_at`, `expired`
  when that time is not strictly inside the validity boundary, or `failed` at
  the attempt cap. Guarded on `delivering`.
  """
  @spec temporal_reminder_retry(
          String.t(),
          DateTime.t(),
          String.t() | nil,
          DateTime.t(),
          keyword()
        ) ::
          {:ok, {:pending | :expired | :failed, reminder_occurrence_row()}}
          | {:error, :not_found | :not_delivering | term()}
  def temporal_reminder_retry(
        id,
        %DateTime{} = next_ready_at,
        last_error,
        %DateTime{} = now,
        opts \\ []
      )
      when is_binary(id) do
    {:ok, ready_stamp} = TemporalSql.timestamp(next_ready_at)
    {:ok, stamp} = TemporalSql.timestamp(now)

    with {:ok, reason} <- TemporalSql.normalize_error_text(last_error) do
      call({:temporal_reminder_retry, id, ready_stamp, reason, stamp}, opts)
    end
  end

  @doc "Terminally fails a claimed reminder. Guarded on `delivering`."
  @spec temporal_reminder_failed(String.t(), String.t() | nil, DateTime.t(), keyword()) ::
          {:ok, reminder_occurrence_row()}
          | {:error, :not_found | :not_delivering | term()}
  def temporal_reminder_failed(id, last_error, %DateTime{} = now, opts \\ [])
      when is_binary(id) do
    {:ok, stamp} = TemporalSql.timestamp(now)

    with {:ok, reason} <- TemporalSql.normalize_error_text(last_error) do
      call({:temporal_reminder_failed, id, reason, stamp}, opts)
    end
  end

  @doc """
  Settles a row whose delivery worker died — or never started — without
  settling it (§10.2). A row that is no longer `delivering` is left untouched
  and reported `:settled`, because a `:DOWN` after settlement changes nothing.
  """
  @spec recover_delivering_reminder(
          String.t(),
          DateTime.t(),
          String.t() | nil,
          DateTime.t(),
          keyword()
        ) ::
          {:ok, {:pending | :expired | :failed | :settled, reminder_occurrence_row()}}
          | {:error, :not_found | term()}
  def recover_delivering_reminder(
        id,
        %DateTime{} = next_ready_at,
        last_error,
        %DateTime{} = now,
        opts \\ []
      )
      when is_binary(id) do
    {:ok, ready_stamp} = TemporalSql.timestamp(next_ready_at)
    {:ok, stamp} = TemporalSql.timestamp(now)

    with {:ok, reason} <- TemporalSql.normalize_error_text(last_error) do
      call({:recover_delivering_reminder, id, ready_stamp, reason, stamp}, opts)
    end
  end

  @doc """
  Boot sweep (§10.2). Every row still `delivering` at scheduler init is
  stranded: it returns to `pending` while valid and under the attempt cap,
  becomes `failed` at the cap, or `expired` past its validity boundary.
  Returns the row ids per outcome.
  """
  @spec sweep_delivering_reminders(DateTime.t(), keyword()) ::
          {:ok, %{pending: [String.t()], failed: [String.t()], expired: [String.t()]}}
          | {:error, term()}
  def sweep_delivering_reminders(%DateTime{} = now, opts \\ []) do
    {:ok, stamp} = TemporalSql.timestamp(now)
    call({:sweep_delivering_reminders, stamp}, opts)
  end

  @doc """
  One bounded validity-boundary page (§8.3, §9.4): passed pending rows become
  `superseded` when a later rule of the same occurrence is due and `expired`
  otherwise, then passed one-time events whose reminders are all terminal are
  completed and lose `next_occurrence_on`. The keyset cursor is `nil` when the
  page wrapped.
  """
  @spec reconcile_temporal_boundaries(
          DateTime.t(),
          temporal_cursor() | nil,
          pos_integer(),
          keyword()
        ) ::
          {:ok,
           %{
             expired: [String.t()],
             superseded: [String.t()],
             completed_events: [String.t()],
             cursor: temporal_cursor() | nil
           }}
          | {:error, term()}
  def reconcile_temporal_boundaries(%DateTime{} = now, cursor, limit, opts \\ [])
      when is_integer(limit) and limit > 0 do
    {:ok, stamp} = TemporalSql.timestamp(now)

    with {:ok, keyset} <- TemporalSql.normalize_cursor(cursor) do
      call({:reconcile_temporal_boundaries, stamp, keyset, limit}, opts)
    end
  end

  @doc """
  One bounded annual-horizon page (§9.1): active yearly events materialized
  only through a date before `threshold_on`, ordered by
  `(materialized_through_on, id)`.
  """
  @spec annual_horizon_events(Date.t(), temporal_cursor() | nil, pos_integer(), keyword()) ::
          {:ok, %{events: [temporal_event_row()], cursor: temporal_cursor() | nil}}
          | {:error, term()}
  def annual_horizon_events(%Date{} = threshold_on, cursor, limit, opts \\ [])
      when is_integer(limit) and limit > 0 do
    with {:ok, keyset} <- TemporalSql.normalize_cursor(cursor) do
      call({:annual_horizon_events, Date.to_iso8601(threshold_on), keyset, limit}, opts)
    end
  end

  @doc """
  The earliest claimable reminder `ready_at`, or `nil` when none is claimable.

  `now` is required because claimability includes the validity boundary: a
  pending row past `valid_until` is never claimable, so returning it would arm a
  due timer that can only spin.
  """
  @spec next_pending_reminder_ready_at(DateTime.t(), keyword()) ::
          {:ok, DateTime.t() | nil} | {:error, term()}
  def next_pending_reminder_ready_at(%DateTime{} = now, opts \\ []) do
    {:ok, stamp} = TemporalSql.timestamp(now)
    call({:next_pending_reminder_ready_at, stamp}, opts)
  end

  @spec get_temporal_event(String.t(), keyword()) ::
          {:ok, temporal_event_row()} | {:error, :not_found | term()}
  def get_temporal_event(id, opts \\ []) when is_binary(id) do
    call({:get_temporal_event, id}, opts)
  end

  @spec get_temporal_reminder(String.t(), keyword()) ::
          {:ok, reminder_occurrence_row()} | {:error, :not_found | term()}
  def get_temporal_reminder(id, opts \\ []) when is_binary(id) do
    call({:get_temporal_reminder, id}, opts)
  end

  @doc """
  Lists events for `event_list` (§12.1): filters by text, kind, status, and a
  date window of at most two years; defaults to 25 rows and caps at 100; pages
  by an opaque `(next_occurrence_on, id)` keyset. Each row carries the last
  delivery state/error and the next due reminder time.
  """
  @spec list_temporal_events(map(), keyword()) ::
          {:ok, %{events: [map()], cursor: temporal_cursor() | nil}} | {:error, term()}
  def list_temporal_events(filter \\ %{}, opts \\ []) when is_map(filter) do
    with {:ok, normalized} <- TemporalSql.normalize_list_filter(filter) do
      call({:list_temporal_events, normalized}, opts)
    end
  end

  @doc "Lists reminder rows by event, occurrence, and/or status."
  @spec list_temporal_reminders(map(), keyword()) ::
          {:ok, [reminder_occurrence_row()]} | {:error, term()}
  def list_temporal_reminders(filter \\ %{}, opts \\ []) when is_map(filter) do
    with {:ok, normalized} <- TemporalSql.normalize_reminder_filter(filter) do
      call({:list_temporal_reminders, normalized}, opts)
    end
  end

  # --- open loops (MILESTONE_78 §06, §18) ----------------------------------

  @doc """
  Creates an open loop (§18). A live loop of the same owner with the same
  dedupe key and anchor kind is returned as stored, with no write
  (`{:existing, row}`); one of the other anchor kind is refused
  `{:kind_conflict, id}` (M83 §11); otherwise the owner's live-loop cap
  (`OpenLoops.Defaults.max_live_loops/0`) is checked and the row inserted
  (`{:created, row}`), atomically. Bounds and shapes are validated here, in
  the caller.
  """
  @spec create_open_loop(map(), keyword()) ::
          {:ok, {:created | :existing, open_loop_row()}}
          | {:error, :too_many_loops | {:kind_conflict, String.t()} | term()}
  def create_open_loop(attrs, opts \\ []) when is_map(attrs) do
    with {:ok, row} <- OpenLoopsSql.normalize_create(attrs) do
      call({:create_open_loop, row}, opts)
    end
  end

  @spec get_open_loop(String.t(), keyword()) ::
          {:ok, open_loop_row()} | {:error, :not_found | term()}
  def get_open_loop(id, opts \\ []) when is_binary(id) do
    call({:get_open_loop, id}, opts)
  end

  @doc """
  One owner's loops: `state: "live"` (open, due, asked; by date), `"closed"`
  (the last 25 closed or expired, newest first), or `"any"` (both).
  """
  @spec list_open_loops(map(), keyword()) :: {:ok, [open_loop_row()]} | {:error, term()}
  def list_open_loops(filter, opts \\ []) when is_map(filter) do
    with {:ok, normalized} <- OpenLoopsSql.normalize_filter(filter) do
      call({:list_open_loops, normalized}, opts)
    end
  end

  @spec count_live_open_loops(String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def count_live_open_loops(owner_id, opts \\ []) when is_binary(owner_id) do
    call({:count_live_open_loops, owner_id}, opts)
  end

  @doc """
  The one write for an owner's answer or a scheduler outcome: applies
  `changes` (the columns `OpenLoops.Lifecycle` returns) to a live row, clears
  any claim and bumps `revision`. A closed or expired row is `:not_live` and
  never reopens. `opts[:now]` stamps `updated_at`.
  """
  @spec settle_open_loop(String.t(), map(), keyword()) ::
          {:ok, open_loop_row()} | {:error, :not_found | :not_live | term()}
  def settle_open_loop(id, changes, opts \\ []) when is_binary(id) and is_map(changes) do
    with {:ok, normalized} <- OpenLoopsSql.normalize_changes(changes) do
      call({:settle_open_loop, id, normalized, write_stamp(opts)}, opts)
    end
  end

  @doc """
  The due scan (§18): at most `limit` live, unclaimed rows whose touch has
  arrived, each decided by `OpenLoops.Lifecycle.due_decision/2` in its own
  transaction. Returns the rows it made due, expired, or moved to their
  hand-back; the due rows it read and left waiting (the rows a rung 2 claim
  may take); and each expired row's state before the scan, by id.
  """
  @spec scan_due_open_loops(DateTime.t(), pos_integer(), keyword()) ::
          {:ok,
           %{
             due: [open_loop_row()],
             expired: [open_loop_row()],
             skipped_to_handback: [open_loop_row()],
             waiting: [open_loop_row()],
             expired_from: %{String.t() => String.t()}
           }}
          | {:error, term()}
  def scan_due_open_loops(%DateTime{} = now, limit, opts \\ [])
      when is_integer(limit) and limit > 0 do
    call({:scan_due_open_loops, now, limit}, opts)
  end

  @doc "Claims a due, unclaimed loop for a check-in run (compare-and-set)."
  @spec claim_open_loop_checkin(String.t(), DateTime.t(), keyword()) ::
          {:ok, open_loop_row()} | {:error, :not_claimable | term()}
  def claim_open_loop_checkin(id, %DateTime{} = now, opts \\ []) when is_binary(id) do
    call({:claim_open_loop_checkin, id, OpenLoopsSql.stamp!(now)}, opts)
  end

  @doc """
  A check-in's finalising write, a compare-and-set on `(id, state = 'due',
  claimed_at)` with the claim it holds. `:closed_meanwhile` means the owner
  settled the loop during the run, and the run must not send. `opts[:now]`
  stamps `updated_at`.
  """
  @spec finalize_open_loop_checkin(String.t(), DateTime.t(), map(), keyword()) ::
          {:ok, open_loop_row()} | {:error, :closed_meanwhile | term()}
  def finalize_open_loop_checkin(id, %DateTime{} = claimed_at, changes, opts \\ [])
      when is_binary(id) and is_map(changes) do
    with {:ok, normalized} <- OpenLoopsSql.normalize_changes(changes) do
      claim = OpenLoopsSql.stamp!(claimed_at)
      call({:finalize_open_loop_checkin, id, claim, normalized, write_stamp(opts)}, opts)
    end
  end

  @doc """
  Spends from the owner's rung 2 budget for a check-in about to send: stamps
  `last_rung2_at` and `updated_at` with `now`, a compare-and-set on `(id, state
  = 'due', claimed_at)` with the claim the run holds, refused `:budget_spent`
  unless the budget has room for the loop now
  (`OpenLoops.Lifecycle.budget_opens/4`, counted since `since`, the owner's
  local day start, `OpenLoops.ActiveHours.day_start/2`). The check and the
  stamp are one transaction on the single writer, so two runs can never spend
  past the budget. `revision` and the claim stay, since no answer or outcome
  moved. `:closed_meanwhile` means the owner settled the loop during the run,
  or its claim was swept, and the run must not send.
  """
  @spec spend_open_loop_budget(
          String.t(),
          DateTime.t(),
          DateTime.t(),
          DateTime.t(),
          keyword()
        ) ::
          {:ok, open_loop_row()} | {:error, :closed_meanwhile | :budget_spent | term()}
  def spend_open_loop_budget(
        id,
        %DateTime{} = claimed_at,
        %DateTime{} = since,
        %DateTime{} = now,
        opts \\ []
      )
      when is_binary(id) do
    call({:spend_open_loop_budget, id, OpenLoopsSql.stamp!(claimed_at), since, now}, opts)
  end

  @doc "The boot sweep: clears every check-in claim, returning the ids it cleared."
  @spec sweep_open_loop_claims(keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def sweep_open_loop_claims(opts \\ []) do
    call(:sweep_open_loop_claims, opts)
  end

  @doc """
  The earliest moment after `now` at which a live, unclaimed loop can next
  move (`OpenLoops.Lifecycle.next_wake/2`), or nil. Waiting for the owner's
  active hours or the owner's budget is the scheduler's own.
  """
  @spec next_open_loop_touch_at(DateTime.t(), keyword()) ::
          {:ok, DateTime.t() | nil} | {:error, term()}
  def next_open_loop_touch_at(%DateTime{} = now, opts \\ []) do
    call({:next_open_loop_touch_at, now}, opts)
  end

  @doc """
  Due, unclaimed loops of one owner and agent inside their rung 1 window:
  `now < rung1_until`, the window close the due scan wrote when it marked each
  due (`OpenLoops.Lifecycle.due_decision/2`), nearest anchor first.
  """
  @spec due_open_loops_for_note(String.t(), String.t(), DateTime.t(), keyword()) ::
          {:ok, [open_loop_row()]} | {:error, term()}
  def due_open_loops_for_note(owner_id, agent_id, %DateTime{} = now, opts \\ [])
      when is_binary(owner_id) and is_binary(agent_id) do
    call({:due_open_loops_for_note, owner_id, agent_id, OpenLoopsSql.stamp!(now)}, opts)
  end

  @doc """
  The owner's rung 2 budget as spent (`spend_open_loop_budget/5`): how many of
  the owner's loops, closed and expired ones included, had a check-in since
  `since`, and when the latest of any day was
  (`OpenLoops.Lifecycle.budget_opens/4` reads it).
  """
  @spec open_loop_budget(String.t(), DateTime.t(), keyword()) ::
          {:ok, FermixCore.OpenLoops.Lifecycle.budget()} | {:error, term()}
  def open_loop_budget(owner_id, %DateTime{} = since, opts \\ [])
      when is_binary(owner_id) do
    call({:open_loop_budget, owner_id, OpenLoopsSql.stamp!(since)}, opts)
  end

  @doc """
  When the owner's own user chat messages were written since `since`, guest
  rows excluded, newest first and bounded (for `OpenLoops.ActiveHours`).
  """
  @spec owner_message_hours(String.t(), String.t(), DateTime.t(), keyword()) ::
          {:ok, [DateTime.t()]} | {:error, term()}
  def owner_message_hours(agent_id, owner_id, %DateTime{} = since, opts \\ [])
      when is_binary(agent_id) and is_binary(owner_id) do
    call({:owner_message_hours, agent_id, owner_id, OpenLoopsSql.stamp!(since)}, opts)
  end

  defp write_stamp(opts) do
    opts |> Keyword.get_lazy(:now, &DateTime.utc_now/0) |> OpenLoopsSql.stamp!()
  end

  # --- open-loop follow-ups (MILESTONE_83 §07) -----------------------------

  @doc """
  Records one follow-up of a loop (rung 1, a raise in conversation; rung 2, a
  check-in message) and prunes the owner's record to the newest
  `OpenLoops.Defaults.reactions_kept/0`, in one transaction.
  """
  @spec record_open_loop_reaction(map(), keyword()) ::
          {:ok, open_loop_reaction_row()} | {:error, term()}
  def record_open_loop_reaction(attrs, opts \\ []) when is_map(attrs) do
    with {:ok, row} <- OpenLoopReactionsSql.normalize_raise(attrs) do
      call({:record_open_loop_reaction, row}, opts)
    end
  end

  @doc """
  Takes the owner's message as the reply to every follow-up still awaiting one
  in its conversation, raised since `since` and before the message. Returns
  the follow-ups it answered (`id`, `open_loop_id`, `rung`, `raised_at`,
  `reply_at`).
  """
  @spec capture_open_loop_replies(map(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def capture_open_loop_replies(attrs, opts \\ []) when is_map(attrs) do
    with {:ok, capture} <- OpenLoopReactionsSql.normalize_capture(attrs) do
      call({:capture_open_loop_replies, capture}, opts)
    end
  end

  @doc """
  Stores what Fermix said on the rung 1 follow-ups still without it, raised in
  a turn's conversation since that turn started, with whether the reply was
  stamped with the owner's computer activity. Returns how many it wrote.
  """
  @spec record_open_loop_raised_with(map(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def record_open_loop_raised_with(attrs, opts \\ []) when is_map(attrs) do
    with {:ok, args} <- OpenLoopReactionsSql.normalize_raised_with(attrs) do
      call({:record_open_loop_raised_with, args}, opts)
    end
  end

  @doc """
  Marks the rung 1 follow-ups raised in a turn's conversation since that turn
  started as raised after outside content, once the turn is known to have read
  some. Returns how many it marked.
  """
  @spec record_open_loop_raised_after_outside_content(map(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def record_open_loop_raised_after_outside_content(attrs, opts \\ []) when is_map(attrs) do
    with {:ok, args} <- OpenLoopReactionsSql.normalize_outside_content(attrs) do
      call({:record_open_loop_raised_after_outside_content, args}, opts)
    end
  end

  @doc """
  Marks the owner's follow-ups still awaiting a reply and raised before
  `cutoff` as `no_reply`. Returns the ones it marked (`id`, `open_loop_id`,
  `rung`).
  """
  @spec stamp_open_loop_no_replies(String.t(), DateTime.t(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def stamp_open_loop_no_replies(owner_id, %DateTime{} = cutoff, opts \\ [])
      when is_binary(owner_id) and owner_id != "" do
    call(
      {:stamp_open_loop_no_replies, owner_id, OpenLoopsSql.stamp!(cutoff), write_stamp(opts)},
      opts
    )
  end

  @doc """
  Stamps a settle's answer on a loop's latest follow-up, once. Returns 0 when
  the loop has none, or its latest already carries an answer.
  """
  @spec answer_open_loop_reaction(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, 0 | 1} | {:error, term()}
  def answer_open_loop_reaction(owner_id, open_loop_id, answer, opts \\ [])
      when is_binary(owner_id) and owner_id != "" and is_binary(open_loop_id) do
    with {:ok, answer} <- OpenLoopReactionsSql.normalize_answer(open_loop_id, answer) do
      call({:answer_open_loop_reaction, owner_id, open_loop_id, answer, write_stamp(opts)}, opts)
    end
  end

  @doc "Deletes every follow-up of one loop of the owner's. Returns how many."
  @spec delete_open_loop_reactions(String.t(), String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def delete_open_loop_reactions(owner_id, open_loop_id, opts \\ [])
      when is_binary(owner_id) and owner_id != "" and is_binary(open_loop_id) do
    call({:delete_open_loop_reactions, owner_id, open_loop_id}, opts)
  end

  @doc """
  The owner's whole follow-up record, newest first, each row with its loop's
  `intention`.
  """
  @spec list_open_loop_reactions(String.t(), keyword()) ::
          {:ok, [open_loop_reaction_row()]} | {:error, term()}
  def list_open_loop_reactions(owner_id, opts \\ [])
      when is_binary(owner_id) and owner_id != "" do
    call({:list_open_loop_reactions, owner_id}, opts)
  end

  @doc """
  Records a requested meeting (M21 §8.2).

  The row starts at status `requested`; the Session owns every later status.
  Byte caps, the `mtg_<11>` id shape, and the fixed-width UTC timestamp form are
  enforced in the caller, so invalid input never reaches the single writer.
  """
  @spec create_meeting(map(), keyword()) :: {:ok, meeting_row()} | {:error, term()}
  def create_meeting(attrs, opts \\ []) when is_map(attrs) do
    with {:ok, row} <- MeetingsSql.normalize_insert(attrs) do
      call({:create_meeting, row}, opts)
    end
  end

  @doc """
  Writes one meeting state transition.

  `fields` may carry only `started_at`, `ended_at`, `artifact_dir`, and `error`;
  any other key is refused rather than dropped.
  """
  @spec update_meeting_status(String.t(), String.t(), map(), keyword()) ::
          {:ok, meeting_row()} | {:error, :not_found | term()}
  def update_meeting_status(id, status, fields \\ %{}, opts \\ [])
      when is_binary(id) and is_binary(status) and is_map(fields) do
    with {:ok, {checked, updates}} <- MeetingsSql.normalize_status_update(status, fields) do
      call({:update_meeting_status, id, checked, updates}, opts)
    end
  end

  @spec get_meeting(String.t(), keyword()) ::
          {:ok, meeting_row()} | {:error, :not_found | term()}
  def get_meeting(id, opts \\ []) when is_binary(id) do
    call({:get_meeting, id}, opts)
  end

  @doc "Lists meetings newest first: `scope: :active` for live rows, `:recent` for all."
  @spec list_meetings(map(), keyword()) :: {:ok, [meeting_row()]} | {:error, term()}
  def list_meetings(filter \\ %{}, opts \\ []) when is_map(filter) do
    with {:ok, normalized} <- MeetingsSql.normalize_list_filter(filter) do
      call({:list_meetings, normalized}, opts)
    end
  end

  @doc """
  Fails every meeting still in a live status and returns the ids it named.

  Boot reconciliation: a live row after a restart has no Session behind it, so
  it is a stranded record, not a running meeting.
  """
  @spec sweep_live_meetings(String.t(), DateTime.t(), keyword()) ::
          {:ok, [String.t()]} | {:error, term()}
  def sweep_live_meetings(error_text, %DateTime{} = now, opts \\ []) when is_binary(error_text) do
    with {:ok, {text, stamp}} <- MeetingsSql.normalize_sweep(error_text, now) do
      call({:sweep_live_meetings, text, stamp}, opts)
    end
  end

  @doc """
  Opens a Live call's record (M56 §4.2): no tasks yet, no end, and the gist
  and chat-row states at `none`.

  `attrs`: `%{uuid, engine, started_at, created_at}`, the instants as
  `DateTime`s. Every read returns the tasks decoded as `tasks`.
  """
  @spec create_voice_call(map(), keyword()) :: {:ok, voice_call_row()} | {:error, term()}
  def create_voice_call(attrs, opts \\ []) when is_map(attrs) do
    with {:ok, row} <- VoiceCallsSql.normalize_insert(attrs),
         {:ok, created} <- call({:create_voice_call, row}, opts) do
      VoiceCallsSql.decode(created)
    end
  end

  @doc "Writes a record's whole task list, as the session holds it now."
  @spec update_voice_call_tasks(String.t(), [map()], keyword()) ::
          {:ok, voice_call_row()} | {:error, :not_found | term()}
  def update_voice_call_tasks(uuid, tasks, opts \\ []) when is_binary(uuid) do
    with {:ok, tasks_json} <- VoiceCallsSql.normalize_tasks(tasks),
         {:ok, updated} <- call({:update_voice_call_tasks, uuid, tasks_json}, opts) do
      VoiceCallsSql.decode(updated)
    end
  end

  @doc """
  Closes an open record, once: `fields` is `%{ended_at, end_reason,
  voice_cost_cents, accounting, tasks, gist_status, row_state}`, a `nil` cost
  meaning unknown, and the last two what the call owes the chat (M56 §4.2):
  `gist_status` `none` or `pending`, `row_state` `none` or `row_pending`.
  `{:error, :not_found}` when no open record has this UUID.
  """
  @spec close_voice_call(String.t(), map(), keyword()) ::
          {:ok, voice_call_row()} | {:error, :not_found | term()}
  def close_voice_call(uuid, fields, opts \\ []) when is_binary(uuid) and is_map(fields) do
    with {:ok, params} <- VoiceCallsSql.normalize_close(fields),
         {:ok, closed} <- call({:close_voice_call, uuid, params}, opts) do
      VoiceCallsSql.decode(closed)
    end
  end

  @doc """
  Writes the gist a close left pending, with whether it was drawn from
  Computer History, and marks it `written`. `{:error, :not_found}` unless the
  gist is still pending: written or failed is final.
  """
  @spec write_voice_call_gist(String.t(), String.t(), boolean(), keyword()) ::
          {:ok, voice_call_row()} | {:error, :not_found | term()}
  def write_voice_call_gist(uuid, gist, tainted?, opts \\ []) when is_binary(uuid) do
    with {:ok, params} <- VoiceCallsSql.normalize_gist(gist, tainted?),
         {:ok, row} <- call({:write_voice_call_gist, uuid, params}, opts) do
      VoiceCallsSql.decode(row)
    end
  end

  @doc "Fails the gist a close left pending. `{:error, :not_found}` unless it is still pending."
  @spec fail_voice_call_gist(String.t(), keyword()) ::
          {:ok, voice_call_row()} | {:error, :not_found | term()}
  def fail_voice_call_gist(uuid, opts \\ []) when is_binary(uuid) do
    with {:ok, row} <- call({:fail_voice_call_gist, uuid}, opts) do
      VoiceCallsSql.decode(row)
    end
  end

  @doc "Marks an owed chat row written. `{:error, :not_found}` unless it is still owed."
  @spec mark_voice_call_row_written(String.t(), keyword()) ::
          {:ok, voice_call_row()} | {:error, :not_found | term()}
  def mark_voice_call_row_written(uuid, opts \\ []) when is_binary(uuid) do
    with {:ok, row} <- call({:mark_voice_call_row_written, uuid}, opts) do
      VoiceCallsSql.decode(row)
    end
  end

  @doc """
  The closed records still owing their chat row that started before `cutoff`,
  oldest first, at most `VoiceCallsSql.list_limit/0` of them: the rows a boot
  writes.
  """
  @spec list_owed_voice_call_rows(DateTime.t(), keyword()) ::
          {:ok, [voice_call_row()]} | {:error, term()}
  def list_owed_voice_call_rows(%DateTime{} = cutoff, opts \\ []) do
    with {:ok, stamp} <- VoiceCallsSql.normalize_cutoff(cutoff),
         {:ok, rows} <- call({:list_owed_voice_call_rows, stamp}, opts) do
      decode_voice_calls(rows)
    end
  end

  @doc """
  The closed records holding a task still `detached` that started before
  `cutoff`, oldest first, at most `VoiceCallsSql.list_limit/0` of them: the
  tasks a restart left with no owner, whose rows a boot writes (M56 §4.6).
  """
  @spec list_detached_voice_calls(DateTime.t(), keyword()) ::
          {:ok, [voice_call_row()]} | {:error, term()}
  def list_detached_voice_calls(%DateTime{} = cutoff, opts \\ []) do
    with {:ok, stamp} <- VoiceCallsSql.normalize_cutoff(cutoff),
         {:ok, rows} <- call({:list_detached_voice_calls, stamp}, opts) do
      decode_voice_calls(rows)
    end
  end

  @spec get_voice_call(String.t(), keyword()) ::
          {:ok, voice_call_row()} | {:error, :not_found | term()}
  def get_voice_call(uuid, opts \\ []) when is_binary(uuid) do
    with {:ok, row} <- call({:get_voice_call, uuid}, opts) do
      VoiceCallsSql.decode(row)
    end
  end

  @doc """
  The open records started before `cutoff`, oldest first, at most
  `VoiceCallsSql.list_limit/0` of them: the ones a boot sweep closes.
  """
  @spec list_open_voice_calls(DateTime.t(), keyword()) ::
          {:ok, [voice_call_row()]} | {:error, term()}
  def list_open_voice_calls(%DateTime{} = cutoff, opts \\ []) do
    with {:ok, stamp} <- VoiceCallsSql.normalize_cutoff(cutoff),
         {:ok, rows} <- call({:list_open_voice_calls, stamp}, opts) do
      decode_voice_calls(rows)
    end
  end

  @doc """
  The gists of the newest Live calls that have one, newest first, at most
  `limit`, each `%{started_at, gist, tainted}`: what a call in the chat's
  conversation starts with (M56 §4.3) and the chat's turn is told (§4.2).
  """
  @spec list_voice_call_gists(pos_integer(), keyword()) ::
          {:ok, [%{started_at: String.t(), gist: String.t(), tainted: boolean()}]}
          | {:error, term()}
  def list_voice_call_gists(limit, opts \\ []) do
    with {:ok, limit} <- VoiceCallsSql.normalize_limit(limit) do
      call({:list_voice_call_gists, limit}, opts)
    end
  end

  defp decode_voice_calls(rows) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
      case VoiceCallsSql.decode(row) do
        {:ok, decoded} -> {:cont, {:ok, acc ++ [decoded]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc """
  Records a channel's inbound event id until `now_ms + ttl_ms` (Unix
  milliseconds) unless a live row holds it (M75 B15): `{:ok, :fresh}` when it
  was absent or expired, `{:ok, {:duplicate, expires_at_ms}}` otherwise. Only
  `FermixChannels.Gateway.Idempotency` calls it, behind its in-memory cache.
  """
  @spec claim_inbound_event(atom() | String.t(), String.t(), integer(), pos_integer(), keyword()) ::
          {:ok, :fresh | {:duplicate, integer()}} | {:error, term()}
  def claim_inbound_event(channel, event_id, now_ms, ttl_ms, opts \\ [])
      when is_binary(event_id) and is_integer(now_ms) and is_integer(ttl_ms) and ttl_ms > 0 do
    with {:ok, {channel, event_id}} <- InboundEventsSql.normalize_key(channel, event_id) do
      call({:claim_inbound_event, channel, event_id, now_ms, now_ms + ttl_ms}, opts)
    end
  end

  @doc "Deletes a channel's inbound event id, so its next arrival is fresh."
  @spec forget_inbound_event(atom() | String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def forget_inbound_event(channel, event_id, opts \\ []) when is_binary(event_id) do
    with {:ok, {channel, event_id}} <- InboundEventsSql.normalize_key(channel, event_id) do
      call({:forget_inbound_event, channel, event_id}, opts)
    end
  end

  @doc """
  Deletes at most `limit` inbound event ids that expired at or before `now_ms`,
  and answers how many it deleted.
  """
  @spec prune_inbound_events(integer(), pos_integer(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def prune_inbound_events(now_ms, limit, opts \\ [])
      when is_integer(now_ms) and is_integer(limit) and limit > 0 do
    if limit > InboundEventsSql.prune_limit_max(),
      do:
        raise(ArgumentError, "a prune deletes at most #{InboundEventsSql.prune_limit_max()} rows")

    call({:prune_inbound_events, now_ms, limit}, opts)
  end

  @spec migrate(keyword()) :: :ok | {:error, term()}
  def migrate(opts \\ []) do
    call(:migrate, opts)
  end

  @spec migration_versions(keyword()) :: {:ok, [integer()]} | {:error, term()}
  def migration_versions(opts \\ []) do
    call(:migration_versions, opts)
  end

  @doc "Each migration this engine knows, with the floor it sets (`StoreFloor`)."
  @spec migration_floors() :: %{pos_integer() => non_neg_integer()}
  def migration_floors, do: @migration_floors

  @doc """
  `:ok` when this engine may read the `memory.db` that `conn` is open on:
  every floor it holds names a migration this engine knows (`StoreFloor`).
  Any other is `{:store_too_new, "memory.db", floor}`, and nothing may be
  written to it: this process checks it before it writes a byte, and so does
  every connection that writes a `memory.db` outside it (`Home.Archive`,
  `Home.Candidate.Activation`).
  """
  @spec readable(term()) :: :ok | {:error, term()}
  def readable(conn), do: StoreFloor.check(conn, "memory.db", @known_migrations)

  @doc """
  Serves one cue request (M60) with the SQL module that owns it: `CuesSql`,
  `CuesWatchersSql`, `CuesFilterSql`, `CuesRunsSql`, `CuesDeliveriesSql` or
  `CuesMandateSql`, each a `handle(conn, request)` with one head per request
  tuple. Only the `Cues.*` domain modules call it.
  """
  @spec cues_call(module(), tuple(), keyword()) :: term()
  def cues_call(module, request, opts \\ [])
      when module in @cue_sql_modules and is_tuple(request) and is_list(opts),
      do: call({:cues, module, request}, opts)

  @doc """
  Serves one request about the owner's lists (M85) with
  `Memory.Repo.ChecklistsSql`, a `handle(conn, request)` with one head per
  request tuple. Only `FermixCore.Checklists.Registry` calls it.
  """
  @spec checklists_call(tuple(), keyword()) :: term()
  def checklists_call(request, opts \\ []) when is_tuple(request) and is_list(opts),
    do: call({:checklists, request}, opts)

  @doc """
  Serves one request about the owner's trips (M89) with
  `Memory.Repo.TripsSql`, a `handle(conn, request)` with one head per request
  tuple. Only `FermixCore.Trips.Registry` calls it.
  """
  @spec trips_call(tuple(), keyword()) :: term()
  def trips_call(request, opts \\ []) when is_tuple(request) and is_list(opts),
    do: call({:trips, request}, opts)

  @doc """
  Serves one request about the phone-call ledger (M94 §09) with
  `Memory.Repo.PhoneCallsSql`, a `handle(conn, request)` with one head per
  request tuple. Only `FermixCore.PhoneCalls.Ledger` calls it.
  """
  @spec phone_calls_call(tuple(), keyword()) :: term()
  def phone_calls_call(request, opts \\ []) when is_tuple(request) and is_list(opts),
    do: call({:phone_calls, request}, opts)

  @doc """
  The base schema as SQL, for a test that seeds a store an older release wrote.

  Every statement is `IF NOT EXISTS`, so a fixture can lay the base tables down
  and then stamp the migration versions a real store of that age would carry.
  A fixture that stamps versions without the tables they imply breaks the first
  time a later migration alters one of them.
  """
  @spec base_schema_sql() :: String.t()
  def base_schema_sql, do: @base_schema_sql

  @doc """
  The `harness_runs` table as migration 14 left it. Public for the same reason
  as `base_schema_sql/0`: a later migration alters this table (35 appends the
  vendor-config columns, 91 makes it again).
  """
  @spec harness_runs_schema_sql() :: String.t()
  def harness_runs_schema_sql do
    @harness_runs_schema_sql <>
      @harness_continuation_schema_sql <> @harness_client_origin_schema_sql
  end

  @doc """
  The `memory_review_state` table as a store holds it from migration 9 on,
  with the archive columns that migration gives `memories`. Public for the
  same reason as `base_schema_sql/0`: a later migration rewrites its rows (39
  moves the phone's review state into the Mac's chat).
  """
  @spec memory_review_schema_sql() :: String.t()
  def memory_review_schema_sql, do: @memory_review_schema_sql

  @spec journal_mode(keyword()) :: {:ok, String.t()} | {:error, term()}
  def journal_mode(opts \\ []) do
    call(:journal_mode, opts)
  end

  # The Repo traps exits so that its supervisor's stop runs `terminate/2`,
  # which closes the database before the stop is reported. Left to the
  # connection's destructor, the close (and its WAL checkpoint) would come
  # after the Repo was reported stopped, into whatever file is at the path by
  # then. It links to nothing but its parent.
  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    enabled = Config.enabled?(opts)
    database_path = Config.database_path(opts)
    carry = history_carry(opts)

    case open_connection(enabled, database_path, carry) do
      {:ok, conn} ->
        {:ok,
         %{
           enabled: true,
           conn: conn,
           database_path: database_path,
           history_carry: carry,
           coding_store: Keyword.get(opts, :coding_store, FermixCore.Harness.MachineStore)
         }}

      :disabled ->
        {:ok,
         %{
           enabled: false,
           conn: nil,
           database_path: database_path,
           history_carry: carry,
           coding_store: Keyword.get(opts, :coding_store, FermixCore.Harness.MachineStore)
         }}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def terminate(_reason, %{conn: nil}), do: :ok

  def terminate(_reason, %{conn: conn, database_path: database_path}) do
    case Sqlite3.close(conn) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error("memory store #{database_path} did not close: #{inspect(reason)}")
    end
  end

  @impl true
  def handle_cast({:revoke_coding_device, device}, state) when is_binary(device) do
    if coding_present?(state) do
      case serve_coding(state, {:revoke_all, device}) do
        {{:ok, :revoked}, next} ->
          {:noreply, next}

        {{:error, reason}, next} ->
          Logger.error("Could not withdraw Code access at the home: #{inspect(reason, limit: 3)}")
          {:noreply, next}
      end
    else
      {:noreply, state}
    end
  end

  # A request `call/2` sends with `skip_when_late: true` carries its caller's
  # deadline. One whose deadline has passed when the Repo reaches it is not
  # run: its caller has stopped waiting and said skipping it is safe, so running
  # it would only delay every request behind it and commit a claim nobody acts
  # on. That caller's timeout is already traced (`Timeouts.expired/3`) or exits
  # it, so this adds no trace of its own, which under load would only double
  # each timeout's record.
  @impl true
  def handle_call({:with_deadline, deadline, request}, from, state) do
    if deadline_passed?(deadline) do
      {:reply, {:error, :repo_timeout}, state}
    else
      handle_call(request, from, state)
    end
  end

  def handle_call(:enabled?, _from, state) do
    {:reply, state.enabled, state}
  end

  def handle_call({:create_temporal_event, event, plan}, _from, state) do
    reply = with_connection(state, &TemporalSql.create_event(&1, event, plan))
    {:reply, reply, state}
  end

  def handle_call({:update_temporal_event, id, fields, plan, now}, _from, state) do
    reply = with_connection(state, &TemporalSql.update_event(&1, id, fields, plan, now))
    {:reply, reply, state}
  end

  def handle_call({:cancel_temporal_event, id, now}, _from, state) do
    reply = with_connection(state, &TemporalSql.cancel_event(&1, id, now))
    {:reply, reply, state}
  end

  def handle_call({:materialize_temporal_occurrences, id, revision, plan, now}, _from, state) do
    reply = with_connection(state, &TemporalSql.materialize(&1, id, revision, plan, now))
    {:reply, reply, state}
  end

  def handle_call({:snooze_temporal_reminder, attrs}, _from, state) do
    reply = with_connection(state, &TemporalSql.snooze_reminder(&1, attrs))
    {:reply, reply, state}
  end

  def handle_call({:latest_delivered_reminder, target}, _from, state) do
    reply = with_connection(state, &TemporalSql.latest_delivered(&1, target))
    {:reply, reply, state}
  end

  def handle_call({:claim_due_reminders, now, limit}, _from, state) do
    reply = with_connection(state, &TemporalSql.claim_due(&1, now, limit))
    {:reply, reply, state}
  end

  def handle_call({:temporal_reminder_delivered, id, sent_at}, _from, state) do
    reply = with_connection(state, &TemporalSql.settle_delivered(&1, id, sent_at))
    {:reply, reply, state}
  end

  def handle_call({:temporal_reminder_retry, id, ready_at, last_error, now}, _from, state) do
    reply = with_connection(state, &TemporalSql.settle_retry(&1, id, ready_at, last_error, now))
    {:reply, reply, state}
  end

  def handle_call({:temporal_reminder_failed, id, last_error, now}, _from, state) do
    reply = with_connection(state, &TemporalSql.settle_failed(&1, id, last_error, now))
    {:reply, reply, state}
  end

  def handle_call({:recover_delivering_reminder, id, ready_at, last_error, now}, _from, state) do
    reply =
      with_connection(state, &TemporalSql.recover_delivering(&1, id, ready_at, last_error, now))

    {:reply, reply, state}
  end

  def handle_call({:sweep_delivering_reminders, now}, _from, state) do
    reply = with_connection(state, &TemporalSql.sweep_delivering(&1, now))
    {:reply, reply, state}
  end

  def handle_call({:reconcile_temporal_boundaries, now, cursor, limit}, _from, state) do
    reply = with_connection(state, &TemporalSql.reconcile_boundaries(&1, now, cursor, limit))
    {:reply, reply, state}
  end

  def handle_call({:annual_horizon_events, threshold_on, cursor, limit}, _from, state) do
    reply = with_connection(state, &TemporalSql.annual_horizon(&1, threshold_on, cursor, limit))
    {:reply, reply, state}
  end

  def handle_call({:next_pending_reminder_ready_at, now}, _from, state) do
    reply = with_connection(state, &TemporalSql.next_pending_ready_at(&1, now))
    {:reply, reply, state}
  end

  def handle_call({:get_temporal_event, id}, _from, state) do
    reply = with_connection(state, &TemporalSql.fetch_event(&1, id))
    {:reply, reply, state}
  end

  def handle_call({:get_temporal_reminder, id}, _from, state) do
    reply = with_connection(state, &TemporalSql.fetch_reminder(&1, id))
    {:reply, reply, state}
  end

  def handle_call({:list_temporal_events, filter}, _from, state) do
    reply = with_connection(state, &TemporalSql.list_events(&1, filter))
    {:reply, reply, state}
  end

  def handle_call({:list_temporal_reminders, filter}, _from, state) do
    reply = with_connection(state, &TemporalSql.list_reminders(&1, filter))
    {:reply, reply, state}
  end

  def handle_call({:claim_inbound_event, channel, event_id, now_ms, expires_at_ms}, _from, state) do
    reply =
      with_connection(
        state,
        &InboundEventsSql.claim(&1, channel, event_id, now_ms, expires_at_ms)
      )

    {:reply, reply, state}
  end

  def handle_call({:forget_inbound_event, channel, event_id}, _from, state) do
    {:reply, with_connection(state, &InboundEventsSql.forget(&1, channel, event_id)), state}
  end

  def handle_call({:prune_inbound_events, now_ms, limit}, _from, state) do
    {:reply, with_connection(state, &InboundEventsSql.prune(&1, now_ms, limit)), state}
  end

  def handle_call({:create_open_loop, row}, _from, state) do
    {:reply, with_connection(state, &OpenLoopsSql.create(&1, row)), state}
  end

  def handle_call({:get_open_loop, id}, _from, state) do
    {:reply, with_connection(state, &OpenLoopsSql.fetch(&1, id)), state}
  end

  def handle_call({:list_open_loops, filter}, _from, state) do
    {:reply, with_connection(state, &OpenLoopsSql.list(&1, filter)), state}
  end

  def handle_call({:count_live_open_loops, owner_id}, _from, state) do
    {:reply, with_connection(state, &OpenLoopsSql.count_live(&1, owner_id)), state}
  end

  def handle_call({:settle_open_loop, id, changes, now}, _from, state) do
    {:reply, with_connection(state, &OpenLoopsSql.settle(&1, id, changes, now)), state}
  end

  def handle_call({:scan_due_open_loops, now, limit}, _from, state) do
    {:reply, with_connection(state, &OpenLoopsSql.scan_due(&1, now, limit)), state}
  end

  def handle_call({:claim_open_loop_checkin, id, now}, _from, state) do
    {:reply, with_connection(state, &OpenLoopsSql.claim(&1, id, now)), state}
  end

  def handle_call({:finalize_open_loop_checkin, id, claimed_at, changes, now}, _from, state) do
    reply = with_connection(state, &OpenLoopsSql.finalize(&1, id, claimed_at, changes, now))
    {:reply, reply, state}
  end

  def handle_call({:spend_open_loop_budget, id, claimed_at, since, now}, _from, state) do
    reply =
      with_connection(state, &OpenLoopsSql.spend_budget(&1, id, claimed_at, since, now))

    {:reply, reply, state}
  end

  def handle_call(:sweep_open_loop_claims, _from, state) do
    {:reply, with_connection(state, &OpenLoopsSql.sweep_claims/1), state}
  end

  def handle_call({:next_open_loop_touch_at, now}, _from, state) do
    {:reply, with_connection(state, &OpenLoopsSql.next_wake(&1, now)), state}
  end

  def handle_call({:due_open_loops_for_note, owner_id, agent_id, now}, _from, state) do
    reply =
      with_connection(state, &OpenLoopsSql.due_for_note(&1, owner_id, agent_id, now))

    {:reply, reply, state}
  end

  def handle_call({:open_loop_budget, owner_id, since}, _from, state) do
    {:reply, with_connection(state, &OpenLoopsSql.budget(&1, owner_id, since)), state}
  end

  def handle_call({:owner_message_hours, agent_id, owner_id, since}, _from, state) do
    reply =
      with_connection(state, &OpenLoopsSql.owner_message_hours(&1, agent_id, owner_id, since))

    {:reply, reply, state}
  end

  def handle_call({:record_open_loop_reaction, row}, _from, state) do
    {:reply, with_connection(state, &OpenLoopReactionsSql.insert(&1, row)), state}
  end

  def handle_call({:capture_open_loop_replies, capture}, _from, state) do
    {:reply, with_connection(state, &OpenLoopReactionsSql.capture(&1, capture)), state}
  end

  def handle_call({:record_open_loop_raised_with, args}, _from, state) do
    {:reply, with_connection(state, &OpenLoopReactionsSql.raised_with(&1, args)), state}
  end

  def handle_call({:record_open_loop_raised_after_outside_content, args}, _from, state) do
    reply = with_connection(state, &OpenLoopReactionsSql.raised_after_outside_content(&1, args))
    {:reply, reply, state}
  end

  def handle_call({:stamp_open_loop_no_replies, owner_id, cutoff, now}, _from, state) do
    reply =
      with_connection(state, &OpenLoopReactionsSql.stamp_no_reply(&1, owner_id, cutoff, now))

    {:reply, reply, state}
  end

  def handle_call({:answer_open_loop_reaction, owner_id, loop_id, answer, now}, _from, state) do
    reply =
      with_connection(state, &OpenLoopReactionsSql.answer(&1, owner_id, loop_id, answer, now))

    {:reply, reply, state}
  end

  def handle_call({:delete_open_loop_reactions, owner_id, loop_id}, _from, state) do
    reply = with_connection(state, &OpenLoopReactionsSql.delete_for_loop(&1, owner_id, loop_id))
    {:reply, reply, state}
  end

  def handle_call({:list_open_loop_reactions, owner_id}, _from, state) do
    {:reply, with_connection(state, &OpenLoopReactionsSql.list(&1, owner_id)), state}
  end

  def handle_call(:migrate, _from, state) do
    {:reply, with_connection(state, &run_migrations(&1, state.history_carry)), state}
  end

  def handle_call(:migration_versions, _from, state) do
    {:reply, with_connection(state, &migration_versions_for_conn/1), state}
  end

  def handle_call(:journal_mode, _from, state) do
    {:reply, with_connection(state, &journal_mode_for_conn/1), state}
  end

  def handle_call({:insert_message, attrs}, _from, state) do
    reply = with_connection(state, &insert_message_row(&1, attrs))
    {:reply, reply, state}
  end

  def handle_call({:get_messages, selector, limit}, _from, state) do
    reply = with_connection(state, &fetch_messages(&1, selector, limit))
    {:reply, reply, state}
  end

  def handle_call({:message_count, selector}, _from, state) do
    reply = with_connection(state, &count_messages(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:delete_messages, selector}, _from, state) do
    reply = with_connection(state, &delete_message_rows(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:replace_messages, selector, rows, checkpoint}, _from, state) do
    reply = with_connection(state, &replace_message_rows_tx(&1, selector, rows, checkpoint))
    {:reply, reply, state}
  end

  def handle_call({:append_mobile_timeline, attrs}, _from, state) do
    reply = with_connection(state, &MobileSql.append(&1, attrs))
    {:reply, reply, state}
  end

  def handle_call({:append_mobile_client_message, attrs}, _from, state) do
    reply = with_connection(state, &MobileSql.append_client_message(&1, attrs))
    {:reply, reply, state}
  end

  def handle_call({:append_mobile_proactive, attrs}, _from, state) do
    reply = with_connection(state, &MobileSql.append_proactive(&1, attrs))
    {:reply, reply, state}
  end

  def handle_call({:get_mobile_history, selector, after_seq, limit}, _from, state) do
    reply = with_connection(state, &MobileSql.history(&1, selector, after_seq, limit))
    {:reply, reply, state}
  end

  def handle_call({:get_mobile_history_before, selector, before_seq, limit}, _from, state) do
    reply = with_connection(state, &MobileSql.history_before(&1, selector, before_seq, limit))
    {:reply, reply, state}
  end

  def handle_call({:search_mobile_timeline, selector, query, before_seq, limit}, _from, state) do
    reply = with_connection(state, &MobileSql.search(&1, selector, query, before_seq, limit))
    {:reply, reply, state}
  end

  def handle_call({:mobile_history_head, selector}, _from, state) do
    reply = with_connection(state, &MobileSql.history_head(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:get_mobile_media_descriptor, selector, ref}, _from, state) do
    reply = with_connection(state, &MobileSql.media_descriptor(&1, selector, ref))
    {:reply, reply, state}
  end

  def handle_call({:attach_mobile_link_preview, selector, server_seq, preview}, _from, state) do
    reply =
      with_connection(
        state,
        &MobileSql.attach_link_preview(&1, selector, server_seq, preview)
      )

    {:reply, reply, state}
  end

  def handle_call({:record_mobile_answered_approval, selector, server_seq, answer}, _from, state) do
    reply =
      with_connection(
        state,
        &MobileSql.record_answered_approval(&1, selector, server_seq, answer)
      )

    {:reply, reply, state}
  end

  def handle_call({:mobile_unrecorded_skill_answers, limit}, _from, state) do
    reply = with_connection(state, &MobileSql.unrecorded_skill_answers(&1, limit))
    {:reply, reply, state}
  end

  def handle_call({:mobile_origin_candidates, after_rowid, limit}, _from, state) do
    reply = with_connection(state, &MobileSql.origin_candidates(&1, after_rowid, limit))
    {:reply, reply, state}
  end

  def handle_call({:fill_mobile_origins, rows}, _from, state) do
    reply = with_connection(state, &MobileSql.fill_origins(&1, rows))
    {:reply, reply, state}
  end

  def handle_call({:advance_mobile_read_frontier, selector, reported_seq, now}, _from, state) do
    reply =
      with_connection(state, &MobileSql.advance_read_frontier(&1, selector, reported_seq, now))

    {:reply, reply, state}
  end

  def handle_call({:get_mobile_read_frontier, selector}, _from, state) do
    reply = with_connection(state, &MobileSql.read_frontier(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:advance_mobile_push_cursor, selector, server_seq, now}, _from, state) do
    reply = with_connection(state, &MobileSql.advance_push_cursor(&1, selector, server_seq, now))
    {:reply, reply, state}
  end

  def handle_call({:get_mobile_push_cursor, selector}, _from, state) do
    reply = with_connection(state, &MobileSql.push_cursor(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:mobile_profiles, selector, limit}, _from, state) do
    reply = with_connection(state, &MobileSql.profiles(&1, selector, limit))
    {:reply, reply, state}
  end

  def handle_call({:mobile_push_resume_row, selector, since}, _from, state) do
    reply = with_connection(state, &MobileSql.push_resume_row(&1, selector, since))
    {:reply, reply, state}
  end

  def handle_call({:claim_mobile_client_request, selector, attrs}, _from, state) do
    reply = with_connection(state, &MobileSql.claim_request(&1, selector, attrs))
    {:reply, reply, state}
  end

  def handle_call({:get_mobile_client_request, selector, client_msg_id}, _from, state) do
    reply = with_connection(state, &MobileSql.get_request(&1, selector, client_msg_id))
    {:reply, reply, state}
  end

  def handle_call({:cancel_mobile_client_request, selector, client_msg_id, now}, _from, state) do
    reply = with_connection(state, &MobileSql.cancel_request(&1, selector, client_msg_id, now))
    {:reply, reply, state}
  end

  def handle_call({:cancel_mobile_device_requests, selector, device_id, now}, _from, state) do
    reply =
      with_connection(state, &MobileSql.cancel_device_requests(&1, selector, device_id, now))

    {:reply, reply, state}
  end

  def handle_call(
        {:start_mobile_client_request, selector, client_msg_id, epoch, now},
        _from,
        state
      ) do
    reply =
      with_connection(state, fn conn ->
        MobileSql.start_request(conn, selector, client_msg_id, epoch, now)
      end)

    {:reply, reply, state}
  end

  def handle_call(
        {:get_recoverable_mobile_client_requests, selector, epoch, limit, now},
        _from,
        state
      ) do
    reply =
      with_connection(state, &MobileSql.recoverable_requests(&1, selector, epoch, limit, now))

    {:reply, reply, state}
  end

  def handle_call({:record_mobile_boot_primary_epoch, selector, epoch, now}, _from, state) do
    reply =
      with_connection(state, &MobileSql.record_boot_primary_epoch(&1, selector, epoch, now))

    {:reply, reply, state}
  end

  def handle_call(
        {:settle_mobile_client_request, selector, client_msg_id, status, fields, now},
        _from,
        state
      ) do
    reply =
      with_connection(state, fn conn ->
        MobileSql.settle_request(conn, selector, client_msg_id, status, fields, now)
      end)

    {:reply, reply, state}
  end

  def handle_call(
        {:abandon_mobile_client_request, selector, client_msg_id, attempt, now},
        _from,
        state
      ) do
    reply =
      with_connection(state, fn conn ->
        MobileSql.abandon_request(conn, selector, client_msg_id, attempt, now)
      end)

    {:reply, reply, state}
  end

  def handle_call(
        {:append_mobile_client_output, selector, client_msg_id, attempt, output_key, attrs, now},
        _from,
        state
      ) do
    reply =
      with_connection(state, fn conn ->
        MobileSql.append_client_output(
          conn,
          selector,
          client_msg_id,
          attempt,
          output_key,
          attrs,
          now
        )
      end)

    {:reply, reply, state}
  end

  def handle_call(
        {:complete_mobile_client_request, selector, client_msg_id, attempt, fields, now},
        _from,
        state
      ) do
    reply =
      with_connection(
        state,
        &MobileSql.complete_request(&1, selector, client_msg_id, attempt, fields, now)
      )

    {:reply, reply, state}
  end

  def handle_call(
        {:append_mobile_client_response, selector, client_msg_id, attempt, attrs, now},
        _from,
        state
      ) do
    reply =
      with_connection(
        state,
        &MobileSql.append_client_response(&1, selector, client_msg_id, attempt, attrs, now)
      )

    {:reply, reply, state}
  end

  def handle_call(
        {:update_mobile_client_message, selector, client_msg_id, attempt, attrs},
        _from,
        state
      ) do
    reply =
      with_connection(
        state,
        &MobileSql.update_client_message(&1, selector, client_msg_id, attempt, attrs)
      )

    {:reply, reply, state}
  end

  def handle_call({:upsert_memory, attrs}, _from, state) do
    reply = with_connection(state, &upsert_memory_row(&1, attrs))
    {:reply, reply, state}
  end

  def handle_call({:get_memory, selector}, _from, state) do
    reply = with_connection(state, &fetch_memory(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:get_memories, selector}, _from, state) do
    reply = with_connection(state, &fetch_memories(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:delete_memory, selector}, _from, state) do
    reply = with_connection(state, &delete_memory_row(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:delete_memories, selector}, _from, state) do
    reply = with_connection(state, &delete_memory_row(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:update_memory_value, selector, value}, _from, state) do
    reply = with_connection(state, &update_memory_value_row(&1, selector, value))
    {:reply, reply, state}
  end

  def handle_call({:archive_memory, selector, archived_by, reason, now}, _from, state) do
    reply = with_connection(state, &archive_memory_row(&1, selector, archived_by, reason, now))
    {:reply, reply, state}
  end

  def handle_call({:restore_memory, id}, _from, state) do
    reply = with_connection(state, &restore_memory_row(&1, id))
    {:reply, reply, state}
  end

  def handle_call({:search_memories, query, selector, limit}, _from, state) do
    reply = with_connection(state, &search_memory_rows(&1, query, selector, limit))
    {:reply, reply, state}
  end

  def handle_call({:search_messages, query, selector, limit}, _from, state) do
    reply = with_connection(state, &search_message_rows(&1, query, selector, limit))
    {:reply, reply, state}
  end

  def handle_call({:get_user_messages_after, selector, last_id, limit}, _from, state) do
    reply = with_connection(state, &fetch_user_messages_after(&1, selector, last_id, limit))
    {:reply, reply, state}
  end

  def handle_call({:recent_owner_messages, selector, since, limit}, _from, state) do
    reply = with_connection(state, &fetch_recent_owner_messages(&1, selector, since, limit))
    {:reply, reply, state}
  end

  def handle_call({:list_review_conversations, selector}, _from, state) do
    reply = with_connection(state, &fetch_review_conversations(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:get_memory_review_state, selector}, _from, state) do
    reply = with_connection(state, &fetch_memory_review_state(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:claim_memory_review, selector, now, stale_after_ms}, _from, state) do
    reply = with_connection(state, &claim_memory_review_row(&1, selector, now, stale_after_ms))
    {:reply, reply, state}
  end

  def handle_call({:complete_memory_review, selector, status, last_id, now}, _from, state) do
    reply =
      with_connection(state, &complete_memory_review_row(&1, selector, status, last_id, now))

    {:reply, reply, state}
  end

  def handle_call({:fail_memory_review, selector, now}, _from, state) do
    reply = with_connection(state, &fail_memory_review_row(&1, selector, now))
    {:reply, reply, state}
  end

  def handle_call({:get_messages_in_range, selector, from, until, limit}, _from, state) do
    reply = with_connection(state, &fetch_messages_in_range(&1, selector, from, until, limit))
    {:reply, reply, state}
  end

  def handle_call({:record_skill_usage, skill_name, kind, now}, _from, state) do
    reply = with_connection(state, &record_skill_usage_row(&1, skill_name, kind, now))
    {:reply, reply, state}
  end

  def handle_call({:get_skill_usage, skill_name}, _from, state) do
    reply = with_connection(state, &fetch_skill_usage(&1, skill_name))
    {:reply, reply, state}
  end

  def handle_call(:list_skill_usage, _from, state) do
    reply = with_connection(state, &fetch_all_skill_usage/1)
    {:reply, reply, state}
  end

  def handle_call({:ensure_skill_curation_state, now}, _from, state) do
    reply = with_connection(state, &ensure_skill_curation_state_row(&1, now))
    {:reply, reply, state}
  end

  def handle_call({:claim_skill_curation_cycle, now, stale_after_ms}, _from, state) do
    reply = with_connection(state, &claim_skill_curation_cycle_row(&1, now, stale_after_ms))
    {:reply, reply, state}
  end

  def handle_call({:computer_history_record_access, access}, _from, state) do
    reply = with_connection(state, &ComputerHistorySql.record_access(&1, access))
    {:reply, reply, state}
  end

  def handle_call(:computer_history_access_stats, _from, state) do
    reply = with_connection(state, &ComputerHistorySql.access_stats/1)
    {:reply, reply, state}
  end

  def handle_call({:computer_history_cap_access_rows, max_rows}, _from, state) do
    reply = with_connection(state, &ComputerHistorySql.cap_access_rows(&1, max_rows))
    {:reply, reply, state}
  end

  def handle_call({:computer_history_count_memories, kind, scope}, _from, state) do
    reply = with_connection(state, &ComputerHistorySql.count_memories(&1, kind, scope))
    {:reply, reply, state}
  end

  def handle_call({:computer_history_home, op, args}, _from, state) do
    reply = with_connection(state, &apply(ComputerHistorySql, op, [&1 | args]))
    {:reply, reply, state}
  end

  def handle_call({:computer_history_insert_memory, memory}, _from, state) do
    reply = with_connection(state, &ComputerHistorySql.insert_memory(&1, memory))
    {:reply, reply, state}
  end

  def handle_call(
        {:computer_history_recent_memories, since_ts, limit, kind, computer},
        _from,
        state
      ) do
    reply =
      with_connection(
        state,
        &ComputerHistorySql.recent_memories(&1, since_ts, limit, kind, computer)
      )

    {:reply, reply, state}
  end

  def handle_call(
        {:computer_history_memories_in_window, from_ts, to_ts, limit, kind, computer},
        _from,
        state
      ) do
    reply =
      with_connection(
        state,
        &ComputerHistorySql.memories_in_window(&1, from_ts, to_ts, limit, kind, computer)
      )

    {:reply, reply, state}
  end

  def handle_call(
        {:computer_history_count_memories_in_window, from_ts, to_ts, kind, computer},
        _from,
        state
      ) do
    reply =
      with_connection(
        state,
        &ComputerHistorySql.count_memories_in_window(&1, from_ts, to_ts, kind, computer)
      )

    {:reply, reply, state}
  end

  def handle_call({:computer_history_active_threads, limit}, _from, state) do
    reply = with_connection(state, &ComputerHistorySql.active_threads(&1, limit))
    {:reply, reply, state}
  end

  def handle_call({:computer_history_memories_by_ids, ids, kind}, _from, state) do
    reply = with_connection(state, &ComputerHistorySql.memories_by_ids(&1, ids, kind))
    {:reply, reply, state}
  end

  def handle_call(
        {:computer_history_session_notes_since, since_ts, limit, machines},
        _from,
        state
      ) do
    reply =
      with_connection(
        state,
        &ComputerHistorySql.session_notes_since(&1, since_ts, limit, machines)
      )

    {:reply, reply, state}
  end

  def handle_call({:computer_history_count_session_notes_since, since_ts, machines}, _from, state) do
    reply =
      with_connection(
        state,
        &ComputerHistorySql.count_session_notes_since(&1, since_ts, machines)
      )

    {:reply, reply, state}
  end

  def handle_call({:computer_history_count_search_memories, query, computer}, _from, state) do
    reply = with_connection(state, &ComputerHistorySql.count_search_memories(&1, query, computer))
    {:reply, reply, state}
  end

  def handle_call({:computer_history_search_memories, query, limit, computer}, _from, state) do
    reply =
      with_connection(state, &ComputerHistorySql.search_memories(&1, query, limit, computer))

    {:reply, reply, state}
  end

  def handle_call({:computer_history_write_rollup, threads, now_ts, read}, _from, state) do
    reply = with_connection(state, &ComputerHistorySql.write_rollup(&1, threads, now_ts, read))
    {:reply, reply, state}
  end

  def handle_call({:computer_history_stamp_rollup_attempt, ts}, _from, state) do
    reply = with_connection(state, &ComputerHistorySql.stamp_rollup_attempt(&1, ts))
    {:reply, reply, state}
  end

  def handle_call(:computer_history_purge_mark, _from, state) do
    reply = with_connection(state, &ComputerHistorySql.purge_mark/1)
    {:reply, reply, state}
  end

  def handle_call(:computer_history_ensure_state, _from, state) do
    reply = with_connection(state, &ComputerHistorySql.ensure_state/1)
    {:reply, reply, state}
  end

  def handle_call(:computer_history_fetch_state, _from, state) do
    reply = with_connection(state, &ComputerHistorySql.fetch_state/1)
    {:reply, reply, state}
  end

  def handle_call({:update_skill_curation_state, attrs, now}, _from, state) do
    reply = with_connection(state, &update_skill_curation_state_row(&1, attrs, now))
    {:reply, reply, state}
  end

  def handle_call({:insert_skill_curation_proposal, attrs}, _from, state) do
    reply = with_connection(state, &insert_skill_curation_proposal_row(&1, attrs))
    {:reply, reply, state}
  end

  def handle_call({:get_skill_curation_proposal, token}, _from, state) do
    reply = with_connection(state, &fetch_skill_curation_proposal(&1, token))
    {:reply, reply, state}
  end

  def handle_call({:list_skill_curation_proposals, filter}, _from, state) do
    reply = with_connection(state, &fetch_skill_curation_proposals(&1, filter))
    {:reply, reply, state}
  end

  def handle_call(
        {:transition_skill_curation_proposal, token, expected, to_status, attrs, now},
        _from,
        state
      ) do
    reply =
      with_connection(
        state,
        &transition_skill_curation_proposal_row(&1, token, expected, to_status, attrs, now)
      )

    {:reply, reply, state}
  end

  def handle_call(
        {:sweep_skill_curation_proposals, now, supersession_days, max_cycles},
        _from,
        state
      ) do
    reply =
      with_connection(
        state,
        &sweep_skill_curation_proposal_rows(&1, now, supersession_days, max_cycles)
      )

    {:reply, reply, state}
  end

  def handle_call({:clear_skill_curation_dispositions, selector, now}, _from, state) do
    reply = with_connection(state, &clear_skill_curation_disposition_rows(&1, selector, now))
    {:reply, reply, state}
  end

  def handle_call({:insert_skill_curation_ledger, attrs}, _from, state) do
    reply = with_connection(state, &insert_skill_curation_ledger_row(&1, attrs))
    {:reply, reply, state}
  end

  def handle_call({:get_skill_curation_ledger, skill_name}, _from, state) do
    reply = with_connection(state, &fetch_skill_curation_ledger(&1, skill_name))
    {:reply, reply, state}
  end

  def handle_call({:list_skill_curation_ledger, filter}, _from, state) do
    reply = with_connection(state, &fetch_skill_curation_ledger_rows(&1, filter))
    {:reply, reply, state}
  end

  def handle_call({:update_skill_curation_ledger, skill_name, attrs}, _from, state) do
    reply = with_connection(state, &update_skill_curation_ledger_row(&1, skill_name, attrs))
    {:reply, reply, state}
  end

  def handle_call({:delete_skill_curation_ledger, skill_name}, _from, state) do
    reply = with_connection(state, &delete_skill_curation_ledger_row(&1, skill_name))
    {:reply, reply, state}
  end

  def handle_call({:upsert_resource, attrs}, _from, state) do
    reply = with_connection(state, &upsert_resource_row(&1, attrs))
    {:reply, reply, state}
  end

  def handle_call({:get_resource, selector}, _from, state) do
    reply = with_connection(state, &fetch_resource(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:list_resources, selector}, _from, state) do
    reply = with_connection(state, &fetch_resources(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:insert_revision, attrs}, _from, state) do
    reply = with_connection(state, &insert_revision_row(&1, attrs))
    {:reply, reply, state}
  end

  def handle_call({:commit_resource_revision, attrs}, _from, state) do
    reply = with_connection(state, &commit_resource_revision_tx(&1, attrs))
    {:reply, reply, state}
  end

  def handle_call({:get_revision, selector}, _from, state) do
    reply = with_connection(state, &fetch_revision(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:get_latest_revision, selector}, _from, state) do
    reply = with_connection(state, &fetch_latest_revision(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:list_revisions, selector, limit, offset}, _from, state) do
    reply = with_connection(state, &fetch_revisions(&1, selector, limit, offset))
    {:reply, reply, state}
  end

  def handle_call({:revision_count, selector}, _from, state) do
    reply = with_connection(state, &count_revisions(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:create_job_with_source, job_attrs, source_attrs}, _from, state) do
    reply = with_connection(state, &create_job_with_source_tx(&1, job_attrs, source_attrs))
    {:reply, reply, state}
  end

  def handle_call({:due_scheduled_jobs, now, limit}, _from, state) do
    reply = with_connection(state, &fetch_due_scheduled_jobs(&1, now, limit))
    {:reply, reply, state}
  end

  def handle_call(:next_scheduled_job, _from, state) do
    reply = with_connection(state, &fetch_next_scheduled_job/1)
    {:reply, reply, state}
  end

  def handle_call({:claim_due_job, id, job_attrs, run_attrs, now}, _from, state) do
    reply = with_connection(state, &claim_due_job_tx(&1, id, job_attrs, run_attrs, now))
    {:reply, reply, state}
  end

  def handle_call({:claim_job_now, id, job_attrs, run_attrs}, _from, state) do
    reply = with_connection(state, &claim_job_now_tx(&1, id, job_attrs, run_attrs))
    {:reply, reply, state}
  end

  def handle_call({:claim_cue_run, job_id, run_attrs, now}, _from, state) do
    reply = with_connection(state, &claim_cue_run_tx(&1, job_id, run_attrs, now))
    {:reply, reply, state}
  end

  def handle_call({:claim_follow_up_run, trigger_id, run_attrs, now}, _from, state) do
    reply = with_connection(state, &claim_follow_up_run_tx(&1, trigger_id, run_attrs, now))
    {:reply, reply, state}
  end

  def handle_call({:upsert_scheduled_job, attrs}, _from, state) do
    reply = with_connection(state, &upsert_scheduled_job_row(&1, attrs))
    {:reply, reply, state}
  end

  def handle_call({:update_scheduled_job_fields, id, assignments}, _from, state) do
    reply = with_connection(state, &update_scheduled_job_fields_row(&1, id, assignments))
    {:reply, reply, state}
  end

  def handle_call({:heal_job_write, heal_id, job_id, assignments, claim}, _from, state) do
    reply = with_connection(state, &heal_job_write_tx(&1, heal_id, job_id, assignments, claim))
    {:reply, reply, state}
  end

  def handle_call({:advance_stale_scheduled_job, id, stale_at, next_run_at, now}, _from, state) do
    reply =
      with_connection(state, &advance_stale_scheduled_job_row(&1, id, stale_at, next_run_at, now))

    {:reply, reply, state}
  end

  def handle_call({:expire_scheduled_job, id, now}, _from, state) do
    reply = with_connection(state, &expire_scheduled_job_row(&1, id, now))
    {:reply, reply, state}
  end

  def handle_call(
        {:disable_scheduled_job, id, schedule_expr, timezone, last_error, now},
        _from,
        state
      ) do
    reply =
      with_connection(
        state,
        &disable_scheduled_job_row(&1, id, {schedule_expr, timezone}, last_error, now)
      )

    {:reply, reply, state}
  end

  def handle_call({:get_scheduled_job, id}, _from, state) do
    reply = with_connection(state, &fetch_scheduled_job(&1, id))
    {:reply, reply, state}
  end

  def handle_call({:list_scheduled_jobs, selector}, _from, state) do
    reply = with_connection(state, &fetch_scheduled_jobs(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:delete_scheduled_job, id}, _from, state) do
    reply = with_connection(state, &delete_scheduled_job_row(&1, id))
    {:reply, reply, state}
  end

  def handle_call({:delete_scheduled_job_if_idle, id}, _from, state) do
    reply = with_connection(state, &delete_scheduled_job_if_idle_tx(&1, id))
    {:reply, reply, state}
  end

  def handle_call({:upsert_job_run, attrs}, _from, state) do
    reply = with_connection(state, &upsert_job_run_tx(&1, attrs))
    {:reply, reply, state}
  end

  def handle_call({:mark_job_run_tools_started, run_id, at}, _from, state) do
    reply =
      with_connection(state, &CuesMandateSql.mark_tools_started(&1, run_id, CuesSql.stamp(at)))

    {:reply, reply, state}
  end

  def handle_call({:get_job_run, id}, _from, state) do
    reply = with_connection(state, &fetch_job_run(&1, id))
    {:reply, reply, state}
  end

  def handle_call({:list_job_runs, selector, limit}, _from, state) do
    reply = with_connection(state, &fetch_job_runs(&1, selector, limit))
    {:reply, reply, state}
  end

  def handle_call({:settle_job_run, attrs, settle_by}, _from, state) do
    reply = with_connection(state, &settle_job_run_tx(&1, attrs, settle_by))
    {:reply, reply, state}
  end

  def handle_call({:get_job_retry, job_id}, _from, state) do
    reply = with_connection(state, &JobRetriesSql.fetch(&1, job_id))
    {:reply, reply, state}
  end

  def handle_call({:claim_retry_job, id, job_attrs, run_attrs, now}, _from, state) do
    reply = with_connection(state, &claim_retry_job_tx(&1, id, job_attrs, run_attrs, now))
    {:reply, reply, state}
  end

  def handle_call({:drop_stale_job_retry, job_id, cutoff}, _from, state) do
    reply = with_connection(state, &JobRetriesSql.drop_stale(&1, job_id, cutoff))
    {:reply, reply, state}
  end

  def handle_call({:settle_cue_run, attrs, settle_by}, _from, state) do
    reply = with_connection(state, &settle_cue_run_tx(&1, attrs, settle_by))
    {:reply, reply, state}
  end

  def handle_call({:unsettled_job_runs, limit}, _from, state) do
    reply = with_connection(state, &fetch_unsettled_job_runs(&1, limit))
    {:reply, reply, state}
  end

  def handle_call({:coding, :store}, _from, %{coding_store: store} = state),
    do: {:reply, {:ok, store}, state}

  def handle_call({:coding, {:run_route, id}}, _from, state) when is_binary(id) do
    result = with_connection(state, &CodingSql.run_route(&1, id, state.coding_store))
    {:reply, result, state}
  end

  # The primary owns routing, pairing and delivery even with personal
  # memory off. An unused Code surface must not create a new database.
  def handle_call({:coding, :present?}, _from, state) do
    {:reply, {:ok, coding_present?(state)}, state}
  end

  def handle_call({:coding, operation}, _from, state) do
    {result, next} = serve_coding(state, operation)
    {:reply, result, next}
  end

  def handle_call({:admit_harness_run, attrs, executor_id}, _from, state) do
    reply = with_connection(state, &admit_harness_run_tx(&1, attrs, executor_id))
    {:reply, reply, state}
  end

  def handle_call({:terminalize_harness_run, id, status, fields}, _from, state) do
    reply = with_connection(state, &project_terminal_run(&1, id, status, fields))
    {:reply, reply, state}
  end

  def handle_call({:update_harness_run, id, fields}, _from, state) do
    reply = with_connection(state, &update_harness_run_row(&1, id, fields))
    {:reply, reply, state}
  end

  def handle_call({:mark_harness_run_running, id}, _from, state) do
    reply = with_connection(state, &mark_harness_run_running_row(&1, id))
    {:reply, reply, state}
  end

  def handle_call({:get_harness_run, id}, _from, state) do
    reply = with_connection(state, &fetch_harness_run(&1, id))
    {:reply, reply, state}
  end

  def handle_call({:list_harness_runs, selector, limit}, _from, state) do
    reply = with_connection(state, &fetch_harness_runs(&1, selector, limit))
    {:reply, reply, state}
  end

  def handle_call({:harness_run_children, parent_id}, _from, state) do
    reply = with_connection(state, &fetch_harness_run_children(&1, parent_id))
    {:reply, reply, state}
  end

  def handle_call(:active_harness_runs, _from, state) do
    reply = with_connection(state, &fetch_active_harness_runs/1)
    {:reply, reply, state}
  end

  def handle_call({:pending_harness_deliveries, now}, _from, state) do
    reply = with_connection(state, &fetch_pending_harness_deliveries(&1, now))
    {:reply, reply, state}
  end

  def handle_call(:unresolved_harness_vendor_config, _from, state) do
    reply = with_connection(state, &fetch_unresolved_harness_vendor_config/1)
    {:reply, reply, state}
  end

  def handle_call({:upsert_memory_source, attrs}, _from, state) do
    reply = with_connection(state, &upsert_memory_source_row(&1, attrs))
    {:reply, reply, state}
  end

  def handle_call({:get_memory_source, id}, _from, state) do
    reply = with_connection(state, &fetch_memory_source(&1, id))
    {:reply, reply, state}
  end

  def handle_call({:list_memory_sources, selector}, _from, state) do
    reply = with_connection(state, &fetch_memory_sources(&1, selector))
    {:reply, reply, state}
  end

  def handle_call({:create_meeting, row}, _from, state) do
    reply = with_connection(state, &MeetingsSql.insert(&1, row))
    {:reply, reply, state}
  end

  def handle_call({:update_meeting_status, id, status, updates}, _from, state) do
    reply = with_connection(state, &MeetingsSql.update_status(&1, id, status, updates))
    {:reply, reply, state}
  end

  def handle_call({:get_meeting, id}, _from, state) do
    reply = with_connection(state, &MeetingsSql.fetch(&1, id))
    {:reply, reply, state}
  end

  def handle_call({:list_meetings, filter}, _from, state) do
    reply = with_connection(state, &MeetingsSql.list(&1, filter))
    {:reply, reply, state}
  end

  def handle_call({:sweep_live_meetings, error_text, stamp}, _from, state) do
    reply = with_connection(state, &MeetingsSql.sweep_live(&1, error_text, stamp))
    {:reply, reply, state}
  end

  def handle_call({:create_voice_call, row}, _from, state) do
    reply = with_connection(state, &VoiceCallsSql.insert(&1, row))
    {:reply, reply, state}
  end

  def handle_call({:update_voice_call_tasks, uuid, tasks_json}, _from, state) do
    reply = with_connection(state, &VoiceCallsSql.update_tasks(&1, uuid, tasks_json))
    {:reply, reply, state}
  end

  def handle_call({:close_voice_call, uuid, params}, _from, state) do
    reply = with_connection(state, &VoiceCallsSql.close(&1, uuid, params))
    {:reply, reply, state}
  end

  def handle_call({:get_voice_call, uuid}, _from, state) do
    reply = with_connection(state, &VoiceCallsSql.fetch(&1, uuid))
    {:reply, reply, state}
  end

  def handle_call({:list_open_voice_calls, cutoff}, _from, state) do
    reply = with_connection(state, &VoiceCallsSql.list_open(&1, cutoff))
    {:reply, reply, state}
  end

  def handle_call({:list_voice_call_gists, limit}, _from, state) do
    reply = with_connection(state, &VoiceCallsSql.recent_gists(&1, limit))
    {:reply, reply, state}
  end

  def handle_call({:write_voice_call_gist, uuid, params}, _from, state) do
    reply = with_connection(state, &VoiceCallsSql.write_gist(&1, uuid, params))
    {:reply, reply, state}
  end

  def handle_call({:fail_voice_call_gist, uuid}, _from, state) do
    reply = with_connection(state, &VoiceCallsSql.fail_gist(&1, uuid))
    {:reply, reply, state}
  end

  def handle_call({:mark_voice_call_row_written, uuid}, _from, state) do
    reply = with_connection(state, &VoiceCallsSql.mark_row_written(&1, uuid))
    {:reply, reply, state}
  end

  def handle_call({:list_owed_voice_call_rows, cutoff}, _from, state) do
    reply = with_connection(state, &VoiceCallsSql.list_owed_rows(&1, cutoff))
    {:reply, reply, state}
  end

  def handle_call({:list_detached_voice_calls, cutoff}, _from, state) do
    reply = with_connection(state, &VoiceCallsSql.list_detached(&1, cutoff))
    {:reply, reply, state}
  end

  def handle_call({:cues, module, request}, _from, state) when module in @cue_sql_modules do
    {:reply, with_connection(state, &module.handle(&1, request)), state}
  end

  def handle_call({:checklists, request}, _from, state) do
    {:reply, with_connection(state, &ChecklistsSql.handle(&1, request)), state}
  end

  def handle_call({:job_heals, request}, _from, state) do
    {:reply, with_connection(state, &JobHealsSql.handle(&1, request)), state}
  end

  def handle_call({:trips, request}, _from, state) do
    {:reply, with_connection(state, &TripsSql.handle(&1, request)), state}
  end

  def handle_call({:phone_calls, request}, _from, state) do
    {:reply, with_connection(state, &PhoneCallsSql.handle(&1, request)), state}
  end

  # Every request is served in order by this one process, so a call waits
  # behind every request ahead of it. A timed-out call exits its caller unless
  # the caller passed `on_timeout: :error` (`periodic_opts/2`).
  #
  # A request still runs when the Repo reaches it, however late, and before
  # anything its caller sends afterwards: most record something that already
  # happened (a send, a settle, a decision), and skipping one would repeat that
  # or lose it. A caller whose request is safe to skip, a claim of new work or
  # a read a later tick redoes, passes `skip_when_late: true`. That request goes
  # out as `{:with_deadline, deadline, request}`, the deadline being the
  # monotonic millisecond at which the caller gives up (`:infinity` never
  # passes), and the Repo turns it away unrun once that has passed
  # (`handle_call/3`). So a Repo that falls behind sheds the claims its callers
  # gave up on, instead of committing them after the caller moved on, which
  # never acts on what it claimed. One the Repo started before its deadline
  # still runs to the end and can commit late.
  #
  # A caller held up between taking its deadline and sending starts its own
  # timer that much later, so it can still be waiting when its request is
  # turned away; it then gets `{:error, :repo_timeout}` back, whichever
  # `on_timeout` it chose.
  defp call(request, opts) do
    server = Keyword.get(opts, :server, __MODULE__)
    timeout = Keyword.get(opts, :timeout, Timeouts.repo_call())
    message = request_message(request, timeout, Keyword.get(opts, :skip_when_late, false))

    case Keyword.get(opts, :on_timeout, :exit) do
      :exit -> GenServer.call(server, message, timeout)
      :error -> call_or_timeout_error(server, message, timeout)
    end
  end

  defp request_message(request, _timeout, false), do: request

  defp request_message(request, timeout, true),
    do: {:with_deadline, deadline_after(timeout), request}

  defp deadline_after(:infinity), do: :infinity

  defp deadline_after(timeout) when is_integer(timeout) and timeout >= 0,
    do: System.monotonic_time(:millisecond) + timeout

  defp deadline_passed?(:infinity), do: false

  defp deadline_passed?(deadline) when is_integer(deadline),
    do: System.monotonic_time(:millisecond) > deadline

  defp call_or_timeout_error(server, request, timeout) do
    GenServer.call(server, request, timeout)
  catch
    :exit, {:timeout, {GenServer, :call, _args}} ->
      {:error, {:timeout, :repo_call, _ms}} =
        Timeouts.expired(:repo_call, timeout, %{request: request_name(request)})

      {:error, :repo_timeout}
  end

  defp request_name({:with_deadline, _deadline, request}), do: request_name(request)
  defp request_name(request) when is_tuple(request), do: elem(request, 0)
  defp request_name(request) when is_atom(request), do: request

  # Where migration 59 carries a home's raw computer history (M97 §8.1): this
  # machine's own store under the home, whether the home is an Always On
  # server, whose leftovers are a move's and are never carried, and whether
  # this system has a recorder at all: one with none keeps no store (nothing
  # would ever sweep it), so it drops them too. Read only when memory.db holds
  # something to carry. `:fermix_home`, `:history_spool_path`,
  # `:history_server?` and `:history_recorder?` are a test's seams.
  defp history_carry(opts) do
    home = Keyword.get_lazy(opts, :fermix_home, &ConfigStore.fermix_home/0)

    %{
      spool_path: Keyword.get_lazy(opts, :history_spool_path, fn -> Spool.path(home) end),
      server?: Keyword.get_lazy(opts, :history_server?, fn -> Candidate.server?(home) end),
      recorder?:
        Keyword.get_lazy(opts, :history_recorder?, &FermixCore.ComputerHistory.recorder?/0)
    }
  end

  defp open_connection(false, _database_path, _carry), do: :disabled

  defp open_connection(true, database_path, carry) do
    with :ok <- ensure_database_dir(database_path),
         {:ok, copied?} <- StoreTemplate.copy(:repo_template, database_path),
         {:ok, conn} <- Sqlite3.open(database_path, sqlite_open_opts(@sqlite_open_intent)),
         :ok <- refuse_newer_store(conn, database_path),
         :ok <- configure_connection(conn),
         :ok <- renew_copy(conn, copied?),
         :ok <- run_migrations(conn, carry) do
      :ok = sweep_removed_checklists(conn)
      :ok = sweep_removed_trips(conn)
      {:ok, conn}
    end
  end

  # A copy (tests only, `StoreTemplate`) is another home's store: it gets a
  # history identity (`renew_home_token/1`) and a home id for Code of its own.
  defp renew_copy(_conn, false), do: :ok

  defp renew_copy(conn, true) do
    with :ok <- ComputerHistorySql.renew_home_token(conn),
         do: Sqlite3.execute(conn, "UPDATE coding_home SET home = lower(hex(randomblob(16)))")
  end

  defp sqlite_open_opts(:readwritecreate) do
    # Exqlite exposes SQLite READWRITE | CREATE as :readwrite.
    [mode: :readwrite]
  end

  # Before anything is written, journal mode included: a store holding a
  # floor that names a migration this engine does not know was left by a newer
  # engine and is refused by name (`StoreFloor`). Its connection is closed and the Repo
  # does not start, so the engine does not boot on it.
  defp refuse_newer_store(conn, database_path) do
    case readable(conn) do
      :ok ->
        :ok

      {:error, {:store_too_new, _store, _floor} = refusal} ->
        Logger.error("#{StoreFloor.sentence(refusal)} (#{database_path})")
        closed_after(conn, refusal)

      {:error, reason} ->
        Logger.error("memory store #{database_path}: its floor did not read: #{inspect(reason)}")
        closed_after(conn, reason)
    end
  end

  defp closed_after(conn, reason) do
    case Sqlite3.close(conn) do
      :ok -> {:error, reason}
      {:error, close} -> {:error, {reason, {:close, close}}}
    end
  end

  defp ensure_database_dir(":memory:"), do: :ok

  # `File.mkdir_p/1` asks the VM's one file server twice for every folder
  # above the database, even when all of them are there, so it runs only for a
  # folder that is not, as `ComputerHistory.SingletonLock` does.
  defp ensure_database_dir(database_path) do
    dir = Path.dirname(database_path)
    if File.dir?(dir, [:raw]), do: :ok, else: File.mkdir_p(dir)
  end

  defp configure_connection(conn) do
    Sqlite3.execute(
      conn,
      "PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; PRAGMA busy_timeout=5000;"
    )
  end

  defp coding_present?(state), do: state.conn != nil or File.regular?(state.database_path)

  defp serve_coding(%{conn: nil} = state, operation) do
    case open_connection(true, state.database_path, state.history_carry) do
      {:ok, conn} ->
        {CodingSql.execute(conn, operation, state.database_path), %{state | conn: conn}}

      {:error, reason} ->
        {{:error, reason}, state}
    end
  end

  defp serve_coding(state, operation),
    do: {CodingSql.execute(state.conn, operation, state.database_path), state}

  defp with_connection(%{enabled: false}, _fun), do: {:error, :disabled}
  defp with_connection(%{conn: conn}, fun), do: fun.(conn)

  defp run_migrations(conn, carry) do
    with :ok <- ensure_schema_migrations_table(conn),
         {:ok, versions} <- migration_versions_for_conn(conn),
         :ok <- apply_store_floor_migration(conn, versions),
         :ok <- StoreFloor.record(conn, StoreFloor.required(@migration_floors)),
         :ok <- apply_base_migration(conn, versions),
         :ok <- apply_fts_migration(conn, versions),
         :ok <- apply_resource_migration(conn, versions),
         :ok <- apply_jobs_migration(conn, versions),
         :ok <- apply_job_expiry_migration(conn, versions),
         :ok <- apply_job_creator_trust_migration(conn, versions),
         :ok <- apply_trust_rename_migration(conn, versions),
         :ok <- apply_fermix_md_rename_migration(conn, versions),
         :ok <- apply_memory_review_migration(conn, versions),
         :ok <- apply_taxonomy_migration(conn, versions),
         :ok <- apply_trust_check_migration(conn, versions),
         :ok <- apply_harness_runs_migration(conn, versions),
         :ok <- apply_harness_continuation_migration(conn, versions),
         :ok <- apply_harness_client_origin_migration(conn, versions),
         :ok <- apply_skill_usage_migration(conn, versions),
         :ok <- apply_skill_curation_migration(conn, versions),
         :ok <- apply_temporal_events_migration(conn, versions),
         :ok <- apply_reminder_snooze_migration(conn, versions),
         :ok <- apply_event_followup_migration(conn, versions),
         :ok <- apply_mobile_store_migration(conn, versions),
         :ok <- apply_mobile_client_message_migration(conn, versions),
         :ok <- apply_mobile_attempt_fence_migration(conn, versions),
         :ok <- apply_computer_history_events_migration(conn, versions),
         :ok <- apply_computer_history_memories_migration(conn, versions),
         :ok <- apply_computer_history_state_migration(conn, versions),
         :ok <- apply_meetings_migration(conn, versions),
         :ok <- apply_computer_history_access_migration(conn, versions),
         :ok <- apply_computer_history_sessions_migration(conn, versions),
         :ok <- apply_job_run_tool_failures_migration(conn, versions),
         :ok <- apply_job_runs_pending_delivery_migration(conn, versions),
         :ok <- apply_release_wedged_jobs_migration(conn, versions),
         :ok <- apply_computer_history_purges_migration(conn, versions),
         :ok <- apply_companion_migration(conn, versions),
         :ok <- apply_companion_cancel_migration(conn, versions),
         :ok <- apply_harness_vendor_config_migration(conn, versions),
         :ok <- apply_mobile_media_index_migration(conn, versions),
         :ok <- apply_voice_calls_migration(conn, versions),
         :ok <- apply_voice_call_gist_taint_migration(conn, versions),
         :ok <- apply_phone_joins_chat_migration(conn, versions),
         :ok <- apply_reply_blocks_migration(conn, versions),
         :ok <- apply_cues_migration(conn, versions),
         :ok <- apply_open_loops_migration(conn, versions),
         :ok <- apply_cue_stop_reason_migration(conn, versions),
         :ok <- apply_harness_continued_from_migration(conn, versions),
         :ok <- apply_cue_live_intake_migration(conn, versions),
         :ok <- apply_cue_retention_index_migration(conn, versions),
         :ok <- apply_open_loop_outside_content_migration(conn, versions),
         :ok <- apply_mobile_icon_index_migration(conn, versions),
         :ok <- apply_open_loop_curiosity_migration(conn, versions),
         :ok <- apply_mobile_uncertain_request_migration(conn, versions),
         :ok <- apply_channel_event_ids_migration(conn, versions),
         :ok <- apply_watcher_follow_up_migration(conn, versions),
         :ok <- apply_cue_delivery_window_index_migration(conn, versions),
         :ok <- apply_checklists_migration(conn, versions),
         :ok <- apply_checklist_edits_migration(conn, versions),
         :ok <- apply_follow_up_always_allow_migration(conn, versions),
         :ok <- apply_computer_history_machines_migration(conn, versions, carry),
         :ok <- apply_computer_history_reports_migration(conn, versions),
         :ok <- apply_computer_history_home_migration(conn, versions),
         :ok <- apply_checklist_edit_kinds_migration(conn, versions),
         :ok <- apply_trips_migration(conn, versions),
         :ok <- apply_trip_near_migration(conn, versions),
         :ok <- apply_trip_waits_migration(conn, versions),
         :ok <- apply_trip_towns_migration(conn, versions),
         :ok <- apply_phone_calls_migration(conn, versions),
         :ok <- apply_phone_call_ledger_migration(conn, versions),
         :ok <- apply_job_run_facts_migration(conn, versions),
         :ok <- apply_job_retries_migration(conn, versions),
         :ok <- apply_job_heals_migration(conn, versions),
         :ok <- apply_job_heal_diagnosis_migration(conn, versions),
         :ok <- apply_job_run_tally_migration(conn, versions),
         :ok <- apply_job_heal_answer_migration(conn, versions),
         :ok <- apply_owner_hours_index_migration(conn, versions),
         :ok <- apply_job_heal_card_migration(conn, versions),
         :ok <- apply_phone_call_finished_migration(conn, versions),
         :ok <- apply_mobile_push_cursor_migration(conn, versions),
         :ok <- apply_coding_migration(conn, versions, @coding_home_migration_version),
         :ok <- apply_coding_migration(conn, versions, @coding_routes_version),
         :ok <- apply_coding_migration(conn, versions, @coding_sharing_version),
         :ok <- apply_coding_migration(conn, versions, @coding_recall_version),
         :ok <- apply_coding_migration(conn, versions, @coding_notifications_version),
         :ok <- apply_coding_migration(conn, versions, @coding_stop_routes_version),
         :ok <- apply_coding_migration(conn, versions, @coding_deferral_version),
         :ok <- apply_coding_migration(conn, versions, @coding_inbox_version),
         :ok <- apply_coding_migration(conn, versions, @coding_project_status_version),
         :ok <- apply_coding_migration(conn, versions, @coding_settled_version),
         :ok <- apply_coding_run_rename_migration(conn, versions),
         :ok <- apply_harness_runs_rebuild_migration(conn, versions) do
      :ok
    end
  end

  # The store's floor table (`StoreFloor`), with its version in one
  # transaction. It runs first, and the floors this engine's migrations add are
  # recorded before any of them runs: a run cut short leaves a floor an older
  # engine refuses until this engine finishes the run, never a migration
  # applied without its floor.
  defp apply_store_floor_migration(conn, versions) do
    if @store_floor_migration_version in versions do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "BEGIN;") do
        conn |> store_floor_step() |> commit_migration(conn)
      end
    end
  end

  defp store_floor_step(conn) do
    with :ok <- Sqlite3.execute(conn, StoreFloor.schema()) do
      Sqlite3.execute(
        conn,
        "INSERT INTO schema_migrations(version) VALUES (#{@store_floor_migration_version});"
      )
    end
  end

  # A lost version row must never reassign a home, rewrite a receipt or
  # advance the cursor that devices use to catch up after reconnecting.
  defp apply_coding_migration(conn, versions, version) do
    if version in versions do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "BEGIN;") do
        conn |> record_coding_migration(version) |> commit_migration(conn)
      end
    end
  end

  defp apply_coding_run_rename_migration(conn, versions) do
    if @coding_run_rename_migration_version in versions do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "BEGIN;") do
        conn |> coding_run_rename_step() |> commit_migration(conn)
      end
    end
  end

  defp coding_run_rename_step(conn) do
    with :ok <- CodingRunRenameSql.run(conn) do
      Sqlite3.execute(
        conn,
        "INSERT INTO schema_migrations(version) VALUES (#{@coding_run_rename_migration_version});"
      )
    end
  end

  # The table of coding runs takes any harness's name (`HarnessRunsRebuildSql`), with its
  # version in one transaction. No foreign key, view or trigger refers to the table, so
  # foreign keys stay on, and what stood on it is read from the store before the drop and
  # made again after. Reapplying it changes nothing: a table already rebuilt is known by
  # its rails, and one that holds other columns is refused, never cut.
  defp apply_harness_runs_rebuild_migration(conn, versions) do
    if @harness_runs_rebuild_migration_version in versions do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "BEGIN;") do
        conn
        |> harness_runs_rebuild()
        |> record_version(conn, @harness_runs_rebuild_migration_version)
        |> commit_migration(conn)
      end
    end
  end

  defp harness_runs_rebuild(conn) do
    with {:ok, rebuilds} <- pending_rebuilds(conn, [HarnessRunsRebuildSql.rebuild()]),
         tables = Enum.map(rebuilds, & &1.table),
         {:ok, indexes} <- table_indexes(conn, tables),
         {:ok, triggers} <- table_triggers(conn, tables),
         do: execute_each(conn, Enum.map(rebuilds, & &1.sql) ++ indexes ++ triggers)
  end

  defp record_coding_migration(conn, version) do
    with :ok <- coding_step(conn, version) do
      Sqlite3.execute(conn, "INSERT INTO schema_migrations(version) VALUES (#{version});")
    end
  end

  defp coding_step(conn, @coding_home_migration_version),
    do: Sqlite3.execute(conn, CodingSchema.home())

  defp coding_step(conn, @coding_routes_version), do: CodingSql.install_routing(conn)

  defp coding_step(conn, @coding_sharing_version),
    do: add_columns(conn, "coding_devices", CodingSchema.sharing_columns())

  defp coding_step(conn, @coding_recall_version),
    do: add_columns(conn, "coding_brief_projects", CodingSchema.recall_columns())

  defp coding_step(conn, @coding_notifications_version) do
    with {:ok, columns} <- table_columns(conn, "coding_devices"),
         :ok <- install_coding_delivery(conn, columns),
         {:ok, _} <- table_ddl(conn, "coding_notice_heads"),
         do: :ok
  end

  defp coding_step(conn, @coding_stop_routes_version),
    do: Sqlite3.execute(conn, CodingSchema.stop_routes())

  defp coding_step(conn, @coding_deferral_version) do
    counter = """
    SELECT type,"notnull",dflt_value FROM pragma_table_info('coding_notice_delivery')
    WHERE name='deferrals'
    """

    with :ok <- add_columns(conn, "coding_notice_delivery", CodingSchema.deferral_columns()),
         {:ok, [["INTEGER", 1, "0"]]} <- query_all(conn, counter, []) do
      :ok
    else
      {:ok, _} -> {:error, :invalid_deferral_counter}
      {:error, reason} -> {:error, reason}
    end
  end

  defp coding_step(conn, @coding_inbox_version),
    do: add_columns(conn, "coding_notices", CodingSchema.inbox_columns())

  defp coding_step(conn, @coding_project_status_version),
    do: add_columns(conn, "coding_projects", CodingSchema.project_status_columns())

  defp coding_step(conn, @coding_settled_version),
    do: add_columns(conn, "coding_recaps", CodingSchema.settled_columns())

  defp install_coding_delivery(conn, columns) do
    case {rebuild_state(conn, CodingSchema.delivery_rebuild()), "pairing" in columns} do
      {:pending, false} -> Sqlite3.execute(conn, CodingSchema.notifications())
      {:done, true} -> :ok
      {{:error, reason}, _} -> {:error, reason}
      _incomplete -> {:error, {:unexpected_columns, "coding_devices", columns}}
    end
  end

  # NOTIFY_ON_ACKNOWLEDGEMENT §3.4: each phone profile's push cursor, the newest
  # row whose push task finished, beside its read frontier, with its version in
  # one transaction, after 77. It starts at each profile's newest row, so
  # nothing written before the update is decided again; reapplying it changes
  # nothing (`MobileSql.push_cursor_columns/0`).
  defp apply_mobile_push_cursor_migration(conn, versions) do
    if Enum.member?(versions, @mobile_push_cursor_migration_version) do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "BEGIN;") do
        conn |> mobile_push_cursor_step() |> commit_migration(conn)
      end
    end
  end

  defp mobile_push_cursor_step(conn) do
    with :ok <- add_columns(conn, "mobile_profile_state", MobileSql.push_cursor_columns()) do
      Sqlite3.execute(
        conn,
        "INSERT INTO schema_migrations(version) VALUES (#{@mobile_push_cursor_migration_version});"
      )
    end
  end

  # M94: a call hung up with nothing established reads `finished`, one more word in the call
  # ledger's outcome CHECK, with the version in one transaction, after 76. A
  # CHECK changes only by making the table again, so the table 68 rebuilt is
  # rebuilt once more into the one definition (`PhoneCallsSql.finished_rebuild/0`),
  # every call kept with every column. Reapplying it changes nothing: a table
  # that already takes the word (a fresh store, which 67 lays down, or one 68
  # made from the definition) is recognised by it and left as it is, and a
  # table whose columns are not the ledger's is refused, never cut.
  defp apply_phone_call_finished_migration(conn, versions) do
    if Enum.member?(versions, @phone_call_finished_migration_version) do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "BEGIN;") do
        conn
        |> phone_call_finished_rebuild()
        |> record_version(conn, @phone_call_finished_migration_version)
        |> commit_migration(conn)
      end
    end
  end

  defp phone_call_finished_rebuild(conn) do
    with {:ok, rebuilds} <- pending_rebuilds(conn, [PhoneCallsSql.finished_rebuild()]),
         do: execute_each(conn, Enum.map(rebuilds, & &1.sql))
  end

  # M106 §5.7, D5 (stage S4b): a proposal's card, held as the answer rail
  # holds a watcher card's (its token's digest, unique, and the chat it went
  # to), and the token itself while its send is pending, as columns on
  # `job_heals`, with the version in one transaction, after 74's columns
  # (75 is the active-hours index on `messages`, M107, which this does not
  # touch). `job_heals` is this milestone's own table, read by column name,
  # so it widens; `job_runs` and `scheduled_jobs` are left as they were. No
  # row is rewritten: a proposal from before has no card, so no answer
  # reaches it.
  # Reapplying it changes nothing: the columns are added only while the table
  # holds 74's, and a table that holds neither set is refused.
  defp apply_job_heal_card_migration(conn, versions) do
    if Enum.member?(versions, @job_heal_card_migration_version) do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "BEGIN;") do
        conn |> job_heal_card_step() |> commit_migration(conn)
      end
    end
  end

  defp job_heal_card_step(conn) do
    with :ok <- add_columns(conn, "job_heals", JobHealsSql.card_columns()) do
      Sqlite3.execute(
        conn,
        "INSERT INTO schema_migrations(version) VALUES (#{@job_heal_card_migration_version});"
      )
    end
  end

  # M106 §5.7, D5: the version of the job a heal's proposal was drawn for,
  # the owner's answer to it (which, when, from which surface, and when the
  # change was applied), and the mark of an owner's write while a heal run
  # diagnoses (JOB-12), as columns on `job_heals`, in one transaction, after
  # 73. `job_heals` is this milestone's own table, read by
  # column name, so it widens; `job_runs` and `scheduled_jobs` are left as
  # they were. No row is rewritten: a proposal from before has no version, so
  # an apply to it writes nothing. Reapplying it changes nothing: the columns
  # are added only while the table holds 73's, and a table that holds neither
  # set is refused.
  defp apply_job_heal_answer_migration(conn, versions) do
    if Enum.member?(versions, @job_heal_answer_migration_version) do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "BEGIN;") do
        conn |> job_heal_answer_step() |> commit_migration(conn)
      end
    end
  end

  defp job_heal_answer_step(conn) do
    with :ok <- add_columns(conn, "job_heals", JobHealsSql.answer_columns()) do
      Sqlite3.execute(
        conn,
        "INSERT INTO schema_migrations(version) VALUES (#{@job_heal_answer_migration_version});"
      )
    end
  end

  # M107: the owner's own chat messages by time, so the active-hours query and
  # the range read of the owner's chat messages each read one index range,
  # backwards, instead of sorting every message of the agent and owner, with
  # its version in one transaction, after 74. The index's DDL
  # lives beside the active-hours query in `OpenLoopsSql`. No row is
  # rewritten, and reapplying it changes nothing.
  defp apply_owner_hours_index_migration(conn, versions) do
    if Enum.member?(versions, @owner_hours_index_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{OpenLoopsSql.owner_hours_index_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@owner_hours_index_migration_version});
        COMMIT;
        """
      )
    end
  end

  # M106 §6: a run's tool tally as a column on `job_run_facts`, and the tool a
  # heal of a run that ended ok without working is about as a column on
  # `job_heals`, with the version in one transaction, after 72. Both tables
  # are this milestone's own, read by column name, so they widen; `job_runs`
  # and `scheduled_jobs` are left as they were. No row is rewritten: a run
  # from before has no tally, a heal from before no tool. Reapplying it changes
  # nothing: each column is added only while its table holds the columns
  # before it, and a table that holds neither set is refused.
  defp apply_job_run_tally_migration(conn, versions) do
    if Enum.member?(versions, @job_run_tally_migration_version) do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "BEGIN;") do
        conn |> job_run_tally_step() |> commit_migration(conn)
      end
    end
  end

  defp job_run_tally_step(conn) do
    with :ok <- add_columns(conn, "job_run_facts", @job_run_tally_columns),
         :ok <- add_columns(conn, "job_heals", JobHealsSql.tool_columns()) do
      Sqlite3.execute(
        conn,
        "INSERT INTO schema_migrations(version) VALUES (#{@job_run_tally_migration_version});"
      )
    end
  end

  # M106 §5.5, §5.9: what a heal's diagnosis decided, its note, its change,
  # its rerun and which conclusion it is on, as columns on `job_heals`, with
  # the version in one transaction, after 71. `job_heals` is this milestone's
  # own table, read by column name, so it widens; `job_runs` and
  # `scheduled_jobs` are left as they were. No row is rewritten: a heal from
  # before is on its first conclusion with no decision. Reapplying it changes
  # nothing: the columns are added only while the table holds 71's, and a
  # table that holds neither set is refused.
  defp apply_job_heal_diagnosis_migration(conn, versions) do
    if Enum.member?(versions, @job_heal_diagnosis_migration_version) do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "BEGIN;") do
        conn |> job_heal_diagnosis_step() |> commit_migration(conn)
      end
    end
  end

  defp job_heal_diagnosis_step(conn) do
    with :ok <- add_columns(conn, "job_heals", JobHealsSql.diagnosis_columns()) do
      Sqlite3.execute(
        conn,
        "INSERT INTO schema_migrations(version) " <>
          "VALUES (#{@job_heal_diagnosis_migration_version});"
      )
    end
  end

  # M106 §5.4: a job's heal and the runs it took, in two tables of their own,
  # with the version in one transaction, after 70. `job_runs` and
  # `scheduled_jobs` are left as they were, and no row is rewritten: a failure
  # from before has no heal. Reapplying it changes nothing: each table and
  # index is made only if missing.
  defp apply_job_heals_migration(conn, versions) do
    if Enum.member?(versions, @job_heals_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{JobHealsSql.schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@job_heals_migration_version});
        COMMIT;
        """
      )
    end
  end

  # M106 §5.3: a job's retry, its count and the time of its pending retry, in
  # a table of its own beside `scheduled_jobs`, with the version in one
  # transaction, after 69. `scheduled_jobs` is left as it was, and no row is
  # rewritten: a job from before has no retry. Reapplying it changes nothing:
  # the table is made only if missing.
  defp apply_job_retries_migration(conn, versions) do
    if Enum.member?(versions, @job_retries_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{JobRetriesSql.schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@job_retries_migration_version});
        COMMIT;
        """
      )
    end
  end

  # M106 §5.1: a run's failure kind and its tool timeline, in a table of their
  # own beside `job_runs`, with the version in one transaction, after 68.
  # `job_runs` is left as it was, and no row is rewritten: a run written
  # before has no facts. Reapplying it changes nothing: the table is made only
  # if missing.
  defp apply_job_run_facts_migration(conn, versions) do
    if Enum.member?(versions, @job_run_facts_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@job_run_facts_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@job_run_facts_migration_version});
        COMMIT;
        """
      )
    end
  end

  # M94 §09, §12: the call ledger as it stands, after 67, with the version in
  # one transaction: an outcome's uncertainty note, the provider's confirmed
  # closure, the requesting turn's session kept apart from the request id (a
  # call from before keeps its request id, that session, as its parent), a
  # call reused by its request and its mandate together, and a slot released
  # on the owner's word. A CHECK and a
  # unique key change only by making the table again, so the table 67 laid
  # down is rebuilt once into the one definition (`PhoneCallsSql.ledger_rebuild/0`).
  # Reapplying it changes nothing: a table already at that definition (a
  # fresh store, which 67 lays it down on) is recognised by its columns and
  # left as it is, and any other shape is refused, never cut.
  defp apply_phone_call_ledger_migration(conn, versions) do
    if Enum.member?(versions, @phone_call_ledger_migration_version) do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "BEGIN;") do
        conn
        |> phone_call_ledger_rebuild()
        |> record_version(conn, @phone_call_ledger_migration_version)
        |> commit_migration(conn)
      end
    end
  end

  defp phone_call_ledger_rebuild(conn) do
    with {:ok, rebuilds} <- pending_rebuilds(conn, [PhoneCallsSql.ledger_rebuild()]),
         do: execute_each(conn, Enum.map(rebuilds, & &1.sql))
  end

  defp record_version(:ok, conn, version),
    do: Sqlite3.execute(conn, "INSERT INTO schema_migrations(version) VALUES (#{version});")

  defp record_version(error, _conn, _version), do: error

  # M94 §09: the phone-call ledger, its table and version in one transaction,
  # after 66. Nothing is rewritten: a store from before has no calls.
  defp apply_phone_calls_migration(conn, versions) do
    if Enum.member?(versions, @phone_calls_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{PhoneCallsSql.schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@phone_calls_migration_version});
        COMMIT;
        """
      )
    end
  end

  # M89: the town each trip near in force names, by its words, beside its
  # trip in a table of their own, with the version in one transaction, after
  # 65. Nothing is rewritten: a near from before has no town until the next
  # call or placer run asks it.
  defp apply_trip_towns_migration(conn, versions) do
    if Enum.member?(versions, @trip_towns_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{TripsSql.towns_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@trip_towns_migration_version});
        COMMIT;
        """
      )
    end
  end

  # M89 D13 B: the place words a stop waits to be looked up by, beside it in
  # a table of their own, with the version in one transaction, after 64.
  # Nothing is rewritten: a stop from before waits for nothing.
  defp apply_trip_waits_migration(conn, versions) do
    if Enum.member?(versions, @trip_waits_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{TripsSql.waits_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@trip_waits_migration_version});
        COMMIT;
        """
      )
    end
  end

  # M89 D10: where a trip, or one of its days, is searched near, a nullable
  # column on each trip table, with the version in one transaction, after 63,
  # which made the tables. Nothing is rewritten: a trip from before has none.
  # Reapplying it changes nothing: a column is added only while its table holds
  # 63's columns, and a table that holds neither set is refused.
  defp apply_trip_near_migration(conn, versions) do
    if Enum.member?(versions, @trip_near_migration_version) do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "BEGIN;") do
        conn |> trip_near_step() |> commit_migration(conn)
      end
    end
  end

  defp trip_near_step(conn) do
    added =
      Enum.reduce_while(TripsSql.near_columns(), :ok, fn {table, columns}, :ok ->
        case add_columns(conn, table, columns) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    with :ok <- added do
      Sqlite3.execute(
        conn,
        "INSERT INTO schema_migrations(version) VALUES (#{@trip_near_migration_version});"
      )
    end
  end

  # The owner's trips (M89 §05), their two tables and version in one
  # transaction, after 62. Nothing is rewritten: a store from before has no
  # trips.
  defp apply_trips_migration(conn, versions) do
    if Enum.member?(versions, @trips_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{TripsSql.schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@trips_migration_version});
        COMMIT;
        """
      )
    end
  end

  # M89 §07: a device edit's receipt names the kind of kept thing it changed,
  # the lists' for every receipt from before, with the version in one
  # transaction. It runs after 57, which made the table. Reapplying it changes
  # nothing: the column is added only while the table holds 57's columns, and
  # a table that holds neither set is refused.
  defp apply_checklist_edit_kinds_migration(conn, versions) do
    if Enum.member?(versions, @checklist_edit_kinds_migration_version) do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "BEGIN;") do
        conn |> edit_kinds_step() |> commit_migration(conn)
      end
    end
  end

  defp edit_kinds_step(conn) do
    with :ok <- add_columns(conn, "checklist_edits", KeptSql.receipt_kinds_columns()) do
      Sqlite3.execute(
        conn,
        "INSERT INTO schema_migrations(version) " <>
          "VALUES (#{@checklist_edit_kinds_migration_version});"
      )
    end
  end

  # M97 §8.5: the home's store gets its own token, made once at random, in one
  # transaction with the version.
  defp apply_computer_history_home_migration(conn, versions) do
    if Enum.member?(versions, @computer_history_home_migration_version) do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "BEGIN;") do
        conn |> home_step() |> commit_migration(conn)
      end
    end
  end

  defp home_step(conn) do
    with :ok <- ComputerHistorySql.home_schema(conn) do
      Sqlite3.execute(
        conn,
        "INSERT INTO schema_migrations(version) " <>
          "VALUES (#{@computer_history_home_migration_version});"
      )
    end
  end

  # M97 §8.5: each machine's row on the home gains the owner's pending request
  # from chat that its history go off, and its last report of its recorder, in
  # one transaction with the version. Nothing is rewritten.
  defp apply_computer_history_reports_migration(conn, versions) do
    if Enum.member?(versions, @computer_history_reports_migration_version) do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "BEGIN;") do
        conn |> reports_step() |> commit_migration(conn)
      end
    end
  end

  defp reports_step(conn) do
    with :ok <- ComputerHistorySql.reports_schema(conn) do
      Sqlite3.execute(
        conn,
        "INSERT INTO schema_migrations(version) " <>
          "VALUES (#{@computer_history_reports_migration_version});"
      )
    end
  end

  # M97 §8.1, §8.4: the raw spool leaves memory.db for this machine's own store,
  # and the home's notes, reads and purges name their machine. Two steps, each
  # its own transaction, so a boot stopped between them does the first again
  # (`INSERT OR IGNORE` under the events' own ids changes nothing twice) and a
  # boot stopped inside either finds it undone: the carry into the machine's
  # store commits first, and only then does memory.db lose its raw table and
  # record the version. A home that holds nothing to carry, and an Always On
  # server, whose leftovers a move wrote, carry nothing.
  defp apply_computer_history_machines_migration(conn, versions, carry) do
    if Enum.member?(versions, @computer_history_machines_migration_version) do
      :ok
    else
      with :ok <- carry_history(conn, carry), :ok <- Sqlite3.execute(conn, "BEGIN") do
        conn
        |> machines_step()
        |> settle_machines_step(conn)
      end
    end
  end

  defp machines_step(conn) do
    with :ok <- ComputerHistorySql.machines_schema(conn) do
      Sqlite3.execute(
        conn,
        "INSERT INTO schema_migrations(version) " <>
          "VALUES (#{@computer_history_machines_migration_version})"
      )
    end
  end

  defp settle_machines_step(:ok, conn), do: Sqlite3.execute(conn, "COMMIT")

  defp settle_machines_step({:error, reason}, conn) do
    _ = Sqlite3.execute(conn, "ROLLBACK")
    {:error, {:computer_history_machines, reason}}
  end

  defp carry_history(conn, carry) do
    case ComputerHistorySql.spool_carry?(conn) do
      {:ok, false} -> :ok
      {:ok, true} -> carry_to(conn, carry)
      {:error, reason} -> {:error, reason}
    end
  end

  defp carry_to(_conn, %{server?: true}) do
    Logger.info(
      "computer history: this server's memory.db held a move's leftover spool rows; " <>
        "they are dropped, not carried"
    )

    :ok
  end

  defp carry_to(_conn, %{recorder?: false}) do
    Logger.info(
      "computer history: memory.db held raw history rows, and this system has no recorder " <>
        "to keep a store for them; they are dropped, not carried"
    )

    :ok
  end

  defp carry_to(conn, %{spool_path: path}) do
    with {:ok, spool} <- Spool.open(path),
         :ok <- Sqlite3.close(spool),
         :ok <- Sqlite3.execute(conn, "ATTACH DATABASE #{sql_literal(path)} AS spool") do
      carried = carry_in_transaction(conn)
      detached = Sqlite3.execute(conn, "DETACH DATABASE spool")
      carried_and_detached(carried, detached, path)
    end
  end

  defp carry_in_transaction(conn) do
    case Sqlite3.execute(conn, "BEGIN; #{ComputerHistorySql.spool_carry_sql()} COMMIT;") do
      :ok ->
        :ok

      {:error, reason} ->
        _ = Sqlite3.execute(conn, "ROLLBACK")
        {:error, {:history_carry, reason}}
    end
  end

  defp carried_and_detached(:ok, :ok, path) do
    Logger.info("computer history: the raw spool moved from memory.db to #{path}")
    :ok
  end

  defp carried_and_detached({:error, _reason} = error, _detached, _path), do: error
  defp carried_and_detached(:ok, {:error, reason}, _path), do: {:error, {:history_carry, reason}}

  defp sql_literal(text), do: "'" <> String.replace(text, "'", "''") <> "'"

  # The edits the owner's devices sent (M85 §07), kept by `client_msg_id` so
  # one sent again changes nothing, with its version in one transaction.
  defp apply_checklist_edits_migration(conn, versions) do
    if Enum.member?(versions, @checklist_edits_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{ChecklistsSql.edits_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@checklist_edits_migration_version});
        COMMIT;
        """
      )
    end
  end

  # The owner's lists (M85 §06), their two tables and version in one
  # transaction. Nothing is rewritten: a store from before has no lists.
  defp apply_checklists_migration(conn, versions) do
    if Enum.member?(versions, @checklists_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{ChecklistsSql.schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@checklists_migration_version});
        COMMIT;
        """
      )
    end
  end

  # The one sweep the owner's lists have (M85 §06): lists removed more than 30
  # days ago go when the store opens, never on a timer. A sweep that fails is
  # logged and the store opens: what it would have deleted waits for the next.
  defp sweep_removed_checklists(conn) do
    case ChecklistsSql.handle(conn, {:purge_removed_lists, DateTime.utc_now()}) do
      {:ok, _deleted} ->
        :ok

      {:error, reason} ->
        Logger.error("memory: removed lists could not be swept: #{inspect(reason)}")
    end
  end

  # Trips removed more than 30 days ago go when the store opens, beside the
  # lists' sweep and as it does: a sweep that fails is logged and the store
  # opens, and what it would have deleted waits for the next.
  defp sweep_removed_trips(conn) do
    case TripsSql.handle(conn, {:purge_removed_trips, DateTime.utc_now()}) do
      {:ok, _deleted} ->
        :ok

      {:error, reason} ->
        Logger.error("memory: removed trips could not be swept: #{inspect(reason)}")
    end
  end

  # The cue inbox (M60 §7.2): every cue table and the two `job_runs` columns,
  # with its version in one transaction.
  defp apply_cues_migration(conn, versions) do
    if Enum.member?(versions, @cues_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{CuesSql.schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@cues_migration_version});
        COMMIT;
        """
      )
    end
  end

  # Open loops (M78 §18), their table and version in one transaction. 42 is
  # M60's cue inbox, so this claims 43.
  defp apply_open_loops_migration(conn, versions) do
    if Enum.member?(versions, @open_loops_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{OpenLoopsSql.schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@open_loops_migration_version});
        COMMIT;
        """
      )
    end
  end

  # Why a cue source stopped (`cue_sources.stop_reason`), a column beside its
  # status, with its version in one transaction. It runs after 42, which made
  # the table; a row written before has none.
  defp apply_cue_stop_reason_migration(conn, versions) do
    if Enum.member?(versions, @cue_stop_reason_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{CuesSql.stop_reason_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@cue_stop_reason_migration_version});
        COMMIT;
        """
      )
    end
  end

  # Cue intake at scale (M60_CUE_INTAKE_AT_SCALE.md): a watcher's words to
  # listen for, one filter model (the per-watcher columns go), a filter call
  # with no delivery (a stream item judged before it is stored), and the
  # counts of what was not stored, with its version in one transaction.
  defp apply_cue_live_intake_migration(conn, versions) do
    if Enum.member?(versions, @cue_live_intake_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{CuesSql.live_intake_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@cue_live_intake_migration_version});
        COMMIT;
        """
      )
    end
  end

  # The cue retention indexes: a sweep step searches only the rows it changes,
  # never every receipt, with its version in one transaction.
  defp apply_cue_retention_index_migration(conn, versions) do
    if Enum.member?(versions, @cue_retention_index_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{CuesSql.retention_index_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@cue_retention_index_migration_version});
        COMMIT;
        """
      )
    end
  end

  # Whether an open loop is known to have been noted after outside content (M78
  # §08), a column beside the loop's words, with its version in one transaction.
  # It runs after 43, which made the table. A row written before is not known to
  # have been, so it reads as not stamped: only captures from 49 on are stamped.
  defp apply_open_loop_outside_content_migration(conn, versions) do
    if Enum.member?(versions, @open_loop_outside_content_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{OpenLoopsSql.outside_content_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@open_loop_outside_content_migration_version});
        COMMIT;
        """
      )
    end
  end

  # Open loop curiosity (M83 §11): open_loops rebuilt with its anchor's kind,
  # its reach, its date's source and its rung 1 window, and the follow-up
  # reactions table, with the version in one transaction. It runs after 49,
  # whose stamp it copies, so a fresh install and an upgraded one end alike.
  defp apply_open_loop_curiosity_migration(conn, versions) do
    if Enum.member?(versions, @open_loop_curiosity_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{OpenLoopsSql.curiosity_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@open_loop_curiosity_migration_version});
        COMMIT;
        """
      )
    end
  end

  # Watcher follow-ups (M60_WATCHER_CODING_RUNS.md §4.1, §4.3): `cue_watchers`
  # and `cue_deliveries` rebuilt (`CuesSql.follow_up_rebuilds/0`) and the
  # trigger table, with the version, in one transaction. The table of
  # automatic approval prompts this migration once made is gone since 58,
  # which drops it where it exists. The rebuild drops the parent of three
  # cascading foreign keys, so foreign keys are off around it, toggled outside
  # the transaction as for migration 11. Each rebuilt table keeps every index
  # it had, whichever migration made it: their DDL is read before the drop and
  # replayed after. Reapplying it changes nothing: a table already in the new
  # shape, or in a later migration's (`later`), is not rebuilt, and the new
  # table is made only if missing. A table whose columns match neither shape is
  # refused, never cut.
  defp apply_watcher_follow_up_migration(conn, versions) do
    if Enum.member?(versions, @watcher_follow_up_migration_version) do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "PRAGMA foreign_keys=OFF;"),
           :ok <- Sqlite3.execute(conn, "BEGIN;"),
           :ok <- conn |> follow_up_migration_in_tx() |> commit_migration(conn) do
        Sqlite3.execute(conn, "PRAGMA foreign_keys=ON;")
      end
    end
  end

  defp follow_up_migration_in_tx(conn) do
    with {:ok, rebuilds} <- pending_rebuilds(conn, CuesSql.follow_up_rebuilds()),
         {:ok, indexes} <- table_indexes(conn, Enum.map(rebuilds, & &1.table)),
         :ok <- execute_each(conn, Enum.map(rebuilds, & &1.sql)),
         :ok <- replay_indexes(conn, indexes),
         :ok <- Sqlite3.execute(conn, CuesFollowUpSql.schema_sql()) do
      Sqlite3.execute(
        conn,
        "INSERT INTO schema_migrations(version) VALUES (#{@watcher_follow_up_migration_version});"
      )
    end
  end

  # Always allow replaces automatic mode (the 2026-10-31 revision of
  # M60_WATCHER_CODING_RUNS.md), with zero new config: `cue_watchers` rebuilt
  # without `follow_up_mode` (`CuesSql.always_allow_rebuilds/0`), an automatic
  # approval that no longer matches what its follow-up runs and what sets it
  # off cleared first, so only a matching one stays allowed and every other
  # follow-up asks first; the approval prompts' table dropped with its rows,
  # since nothing answers a prompt any more; and the trigger table given the
  # digest its card showed and what the owner's Always allow came to
  # (`CuesFollowUpSql.always_allow_columns/0`). One transaction with the
  # version, foreign keys off around it as for 54. Reapplying it changes
  # nothing: the rebuild runs only while the marker is missing, the columns
  # are added only while absent, and the drop is `IF EXISTS`. A table whose
  # columns match neither shape is refused, never cut.
  defp apply_follow_up_always_allow_migration(conn, versions) do
    if Enum.member?(versions, @follow_up_always_allow_migration_version) do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "PRAGMA foreign_keys=OFF;"),
           :ok <- Sqlite3.execute(conn, "BEGIN;"),
           :ok <- conn |> always_allow_migration_in_tx() |> commit_migration(conn) do
        Sqlite3.execute(conn, "PRAGMA foreign_keys=ON;")
      end
    end
  end

  defp always_allow_migration_in_tx(conn) do
    with {:ok, rebuilds} <- pending_rebuilds(conn, CuesSql.always_allow_rebuilds()),
         :ok <- clear_stale_automatic_approvals(conn, rebuilds),
         {:ok, indexes} <- table_indexes(conn, Enum.map(rebuilds, & &1.table)),
         :ok <- execute_each(conn, Enum.map(rebuilds, & &1.sql)),
         :ok <- replay_indexes(conn, indexes),
         :ok <- Sqlite3.execute(conn, "DROP TABLE IF EXISTS cue_follow_up_approvals;"),
         :ok <-
           add_columns(conn, "cue_follow_up_triggers", CuesFollowUpSql.always_allow_columns()) do
      Sqlite3.execute(
        conn,
        "INSERT INTO schema_migrations(version) VALUES " <>
          "(#{@follow_up_always_allow_migration_version});"
      )
    end
  end

  # Before the copy keeps an automatic follow-up's approval, one that no longer
  # matches what it runs and what sets it off is cleared, as the write that
  # changed it would clear it now. Only while the rebuild is pending.
  defp clear_stale_automatic_approvals(_conn, []), do: :ok

  defp clear_stale_automatic_approvals(conn, [_watchers]) do
    sql =
      "SELECT id FROM cue_watchers WHERE follow_up_mode = 'auto' " <>
        "AND follow_up_approval_digest IS NOT NULL"

    with {:ok, rows} <- query_all(conn, sql, []) do
      Enum.reduce_while(List.flatten(rows), :ok, &clear_stale_automatic_approval(conn, &1, &2))
    end
  end

  defp clear_stale_automatic_approval(conn, watcher_id, :ok) do
    case CuesFollowUpAllowSql.clear_stale_approval(conn, {:watcher, watcher_id}) do
      :ok -> {:cont, :ok}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  # Columns a migration adds with ALTER: added while the table holds `before`,
  # nothing while it holds `after` or a set a later migration made of it
  # (`later`, so a version row lost after a later migration ran reapplies to
  # nothing), refused for any other set.
  defp add_columns(conn, table, %{before: before, after: added, sql: sql} = spec) do
    done = Enum.map([added | Map.get(spec, :later, [])], &MapSet.new/1)

    with {:ok, columns} <- table_columns(conn, table) do
      cond do
        MapSet.new(columns) in done -> :ok
        MapSet.new(columns) == MapSet.new(before) -> Sqlite3.execute(conn, sql)
        true -> {:error, {:unexpected_columns, table, columns}}
      end
    end
  end

  # The rebuilds a table's definition does not yet hold. Columns compare as
  # sets: the copy names them, so their order does not matter.
  defp pending_rebuilds(conn, rebuilds) do
    Enum.reduce_while(rebuilds, {:ok, []}, fn rebuild, {:ok, pending} ->
      case rebuild_state(conn, rebuild) do
        :pending -> {:cont, {:ok, pending ++ [rebuild]}}
        :done -> {:cont, {:ok, pending}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp rebuild_state(conn, %{table: table} = rebuild) do
    with {:ok, ddl} <- table_ddl(conn, table),
         {:ok, columns} <- table_columns(conn, table) do
      rebuilt? = String.contains?(ddl, rebuild.marker)

      expected =
        if rebuilt?, do: [rebuild.after | Map.get(rebuild, :later, [])], else: [rebuild.before]

      cond do
        MapSet.new(columns) not in Enum.map(expected, &MapSet.new/1) ->
          {:error, {:unexpected_columns, table, columns}}

        rebuilt? ->
          :done

        true ->
          :pending
      end
    end
  end

  defp table_ddl(conn, table) do
    case query_all(conn, "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?", [
           table
         ]) do
      {:ok, [[ddl]]} -> {:ok, ddl}
      {:ok, []} -> {:error, {:missing_table, table}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp table_columns(conn, table) do
    with {:ok, rows} <- query_all(conn, "SELECT name FROM pragma_table_info(?)", [table]),
         do: {:ok, List.flatten(rows)}
  end

  defp execute_each(conn, statements) do
    Enum.reduce_while(statements, :ok, fn sql, :ok ->
      case Sqlite3.execute(conn, sql) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # An index a UNIQUE or PRIMARY KEY constraint made has no DDL: the rebuilt
  # table's own constraint makes it again.
  defp table_indexes(conn, tables), do: made_on(conn, "index", tables)

  defp table_triggers(conn, tables), do: made_on(conn, "trigger", tables)

  defp made_on(conn, type, tables) do
    sql =
      "SELECT sql FROM sqlite_master WHERE type = ? AND sql IS NOT NULL " <>
        "AND tbl_name IN (#{Enum.map_join(tables, ", ", fn _table -> "?" end)}) ORDER BY name"

    with {:ok, rows} <- query_all(conn, sql, [type | tables]), do: {:ok, List.flatten(rows)}
  end

  defp replay_indexes(conn, indexes) do
    Enum.reduce_while(indexes, :ok, fn ddl, :ok ->
      case Sqlite3.execute(conn, ddl <> ";") do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp commit_migration(:ok, conn), do: Sqlite3.execute(conn, "COMMIT;")

  defp commit_migration({:error, reason}, conn) do
    _rolled_back = Sqlite3.execute(conn, "ROLLBACK;")
    {:error, reason}
  end

  # The cue delivery window index: the Cues summary reads a watcher's deliveries
  # in its window, never every delivery the watcher had, with its version in one
  # transaction.
  defp apply_cue_delivery_window_index_migration(conn, versions) do
    if Enum.member?(versions, @cue_delivery_window_index_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{CuesSql.delivery_window_index_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@cue_delivery_window_index_migration_version});
        COMMIT;
        """
      )
    end
  end

  # A reply's blocks beside the timeline (M72), their table and version in one
  # transaction. No row is rewritten: a row written before has none.
  defp apply_reply_blocks_migration(conn, versions) do
    if Enum.member?(versions, @reply_blocks_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{MobileSql.reply_blocks_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@reply_blocks_migration_version});
        COMMIT;
        """
      )
    end
  end

  # The phone's history joins the Mac's chat (M56 D9), with its version in one
  # transaction, so it runs once: a later open finds the version, and a second
  # run would find no phone row to move.
  defp apply_phone_joins_chat_migration(conn, versions) do
    if Enum.member?(versions, @phone_joins_chat_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@phone_joins_chat_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@phone_joins_chat_migration_version});
        COMMIT;
        """
      )
    end
  end

  # Whether a call's gist was drawn from Computer History (M56 §9), a column
  # beside the gist, with its version in one transaction.
  defp apply_voice_call_gist_taint_migration(conn, versions) do
    if Enum.member?(versions, @voice_call_gist_taint_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{VoiceCallsSql.gist_taint_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@voice_call_gist_taint_migration_version});
        COMMIT;
        """
      )
    end
  end

  # One Live call's durable record (M56 §4.2), its table and version in one
  # transaction.
  defp apply_voice_calls_migration(conn, versions) do
    if Enum.member?(versions, @voice_calls_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{VoiceCallsSql.schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@voice_calls_migration_version});
        COMMIT;
        """
      )
    end
  end

  # The icon index beside the link-preview table (Links in the sentence, note
  # 01), its triggers and version in one transaction; no row before it names
  # an icon, so nothing is backfilled.
  defp apply_mobile_icon_index_migration(conn, versions) do
    if Enum.member?(versions, @mobile_icon_index_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{MobileSql.icon_index_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@mobile_icon_index_migration_version});
        COMMIT;
        """
      )
    end
  end

  # The media-ref index and link-preview tables beside the timeline, with the
  # backfill of every row already written, in one transaction with its version.
  defp apply_mobile_media_index_migration(conn, versions) do
    if Enum.member?(versions, @mobile_media_index_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{MobileSql.media_index_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@mobile_media_index_migration_version});
        COMMIT;
        """
      )
    end
  end

  # A request that may have run before a restart is settled `uncertain`
  # (M75): the request table is rebuilt with that status, its rows and indexes
  # kept, beside the table of each transport's last primary epoch, with its
  # version in one transaction. No foreign key names the request table.
  defp apply_mobile_uncertain_request_migration(conn, versions) do
    if Enum.member?(versions, @mobile_uncertain_request_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{MobileSql.uncertain_schema_sql()}
        INSERT INTO schema_migrations(version)
          VALUES (#{@mobile_uncertain_request_migration_version});
        COMMIT;
        """
      )
    end
  end

  # The channel event ids `Gateway.Idempotency` keeps for their window (M75
  # B15), so they move with the home: the table, its expiry index and the
  # version in one transaction.
  defp apply_channel_event_ids_migration(conn, versions) do
    if Enum.member?(versions, @channel_event_ids_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{InboundEventsSql.schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@channel_event_ids_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_companion_cancel_migration(conn, versions) do
    if Enum.member?(versions, @companion_cancel_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{MobileSql.cancel_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@companion_cancel_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_companion_migration(conn, versions) do
    if Enum.member?(versions, @companion_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{MobileSql.companion_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@companion_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_job_runs_pending_delivery_migration(conn, versions) do
    if Enum.member?(versions, @job_runs_pending_delivery_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@job_runs_pending_delivery_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@job_runs_pending_delivery_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_release_wedged_jobs_migration(conn, versions) do
    if Enum.member?(versions, @release_wedged_jobs_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@release_wedged_jobs_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@release_wedged_jobs_migration_version});
        COMMIT;
        """
      )
    end
  end

  # MILESTONE_32 §12: recorded purge intervals replace the purge watermark. A
  # stored watermark is carried over as one interval issued now (the migration's
  # clock); its column stays, unread, so an upgrade rollback still opens the store.
  defp apply_computer_history_purges_migration(conn, versions) do
    if Enum.member?(versions, @computer_history_purges_migration_version) do
      :ok
    else
      migrated_at = System.system_time(:millisecond)

      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{ComputerHistorySql.purges_schema_sql(migrated_at)}
        INSERT INTO schema_migrations(version) VALUES (#{@computer_history_purges_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_harness_continued_from_migration(conn, versions) do
    if Enum.member?(versions, @harness_continued_from_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@harness_continued_from_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@harness_continued_from_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_harness_vendor_config_migration(conn, versions) do
    if Enum.member?(versions, @harness_vendor_config_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@harness_vendor_config_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@harness_vendor_config_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_job_run_tool_failures_migration(conn, versions) do
    if Enum.member?(versions, @job_run_tool_failures_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@job_run_tool_failures_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@job_run_tool_failures_migration_version});
        COMMIT;
        """
      )
    end
  end

  # MILESTONE_32 §24.1, additive: memory kinds + thread columns, the two state
  # marks, and the FTS5 companion with its triggers. Every column arrives by
  # ALTER (not idempotent), so the version check above is what makes a second
  # open safe.
  defp apply_computer_history_sessions_migration(conn, versions) do
    if Enum.member?(versions, @computer_history_sessions_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{ComputerHistorySql.sessions_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@computer_history_sessions_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_computer_history_access_migration(conn, versions) do
    if Enum.member?(versions, @computer_history_access_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{ComputerHistorySql.access_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@computer_history_access_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_computer_history_events_migration(conn, versions) do
    if Enum.member?(versions, @computer_history_events_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{ComputerHistorySql.events_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@computer_history_events_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_computer_history_memories_migration(conn, versions) do
    if Enum.member?(versions, @computer_history_memories_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{ComputerHistorySql.memories_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@computer_history_memories_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_computer_history_state_migration(conn, versions) do
    if Enum.member?(versions, @computer_history_state_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{ComputerHistorySql.state_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@computer_history_state_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp ensure_schema_migrations_table(conn) do
    Sqlite3.execute(
      conn,
      """
      CREATE TABLE IF NOT EXISTS schema_migrations (
        version INTEGER PRIMARY KEY,
        inserted_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
      );
      """
    )
  end

  defp apply_base_migration(conn, versions) do
    if Enum.member?(versions, @base_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@base_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@base_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_fts_migration(conn, versions) do
    if Enum.member?(versions, @fts_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@fts_schema_sql}
        INSERT INTO memories_fts(memories_fts) VALUES('rebuild');
        INSERT INTO messages_fts(messages_fts) VALUES('rebuild');
        INSERT INTO schema_migrations(version) VALUES (#{@fts_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_resource_migration(conn, versions) do
    if Enum.member?(versions, @resource_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@resource_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@resource_migration_version});
        COMMIT;
        """
      )
    end
  end

  @doc """
  The scheduled-jobs schema as SQL, rendered with the configured iteration
  default. Public for the same reason as `base_schema_sql/0`: a fixture that
  seeds a store an older release wrote lays this down after the base schema,
  because it alters `memories` and creates the job tables a later migration
  may alter.
  """
  @spec jobs_schema_sql() :: String.t()
  def jobs_schema_sql do
    default = Integer.to_string(IterationLimits.scheduled_job_default())
    String.replace(@jobs_schema_sql_template, "{{max_iterations_default}}", default)
  end

  defp apply_jobs_migration(conn, versions) do
    if Enum.member?(versions, @jobs_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{jobs_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@jobs_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_job_expiry_migration(conn, versions) do
    if Enum.member?(versions, @job_expiry_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@job_expiry_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@job_expiry_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_job_creator_trust_migration(conn, versions) do
    if Enum.member?(versions, @job_creator_trust_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@job_creator_trust_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@job_creator_trust_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_trust_rename_migration(conn, versions) do
    if Enum.member?(versions, @trust_rename_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@trust_rename_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@trust_rename_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_fermix_md_rename_migration(conn, versions) do
    if Enum.member?(versions, @fermix_md_rename_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@fermix_md_rename_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@fermix_md_rename_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_memory_review_migration(conn, versions) do
    if Enum.member?(versions, @memory_review_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@memory_review_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@memory_review_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_taxonomy_migration(conn, versions) do
    if Enum.member?(versions, @taxonomy_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@taxonomy_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@taxonomy_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp trust_check_schema_sql do
    default = Integer.to_string(IterationLimits.scheduled_job_default())
    String.replace(@trust_check_schema_sql_template, "{{max_iterations_default}}", default)
  end

  # The scheduled_jobs rebuild drops the parent of job_runs' foreign key, so
  # foreign keys are disabled around the transaction to prevent the implicit
  # DELETE from cascading. Toggled outside BEGIN/COMMIT — a PRAGMA is a no-op
  # inside a transaction. A migration failure stops the GenServer and discards
  # the connection, so a left-off pragma cannot leak to real traffic.
  defp apply_trust_check_migration(conn, versions) do
    if Enum.member?(versions, @trust_check_migration_version) do
      :ok
    else
      with :ok <- Sqlite3.execute(conn, "PRAGMA foreign_keys=OFF;"),
           :ok <-
             Sqlite3.execute(
               conn,
               """
               BEGIN;
               #{trust_check_schema_sql()}
               INSERT INTO schema_migrations(version) VALUES (#{@trust_check_migration_version});
               COMMIT;
               """
             ) do
        Sqlite3.execute(conn, "PRAGMA foreign_keys=ON;")
      end
    end
  end

  defp apply_harness_runs_migration(conn, versions) do
    if Enum.member?(versions, @harness_runs_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@harness_runs_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@harness_runs_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_harness_continuation_migration(conn, versions) do
    if Enum.member?(versions, @harness_continuation_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@harness_continuation_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@harness_continuation_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_harness_client_origin_migration(conn, versions) do
    if Enum.member?(versions, @harness_client_origin_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@harness_client_origin_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@harness_client_origin_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_skill_usage_migration(conn, versions) do
    if Enum.member?(versions, @skill_usage_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@skill_usage_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@skill_usage_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_skill_curation_migration(conn, versions) do
    if Enum.member?(versions, @skill_curation_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{@skill_curation_schema_sql}
        INSERT INTO schema_migrations(version) VALUES (#{@skill_curation_migration_version});
        COMMIT;
        """
      )
    end
  end

  # Temporal events and their reminder outbox (MILESTONE_30 §7). The schema
  # lives beside the temporal SQL so repo.ex stays bounded.
  defp apply_temporal_events_migration(conn, versions) do
    if Enum.member?(versions, @temporal_events_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{TemporalSql.schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@temporal_events_migration_version});
        COMMIT;
        """
      )
    end
  end

  # Snooze (MILESTONE_30 §20). Schema-additive: `source_reminder_id` is APPENDED
  # by its own ALTER so a migrated database and a fresh one share column order,
  # and the three indexes serve idempotent re-snooze, the one-active-snooze rule,
  # and the target-scoped "snooze that" resolution.
  defp apply_reminder_snooze_migration(conn, versions) do
    if Enum.member?(versions, @reminder_snooze_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{TemporalSql.snooze_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@reminder_snooze_migration_version});
        COMMIT;
        """
      )
    end
  end

  # The `followup` column is retired and unread: the post-delivery follow-up it
  # flagged is gone, and every row keeps the DEFAULT 0. The migration stays
  # because existing homes have run it, so a fresh database and a migrated one
  # still share column order.
  defp apply_event_followup_migration(conn, versions) do
    if Enum.member?(versions, @event_followup_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{TemporalSql.followup_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@event_followup_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_mobile_store_migration(conn, versions) do
    if Enum.member?(versions, @mobile_store_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{MobileSql.schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@mobile_store_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_mobile_client_message_migration(conn, versions) do
    if Enum.member?(versions, @mobile_client_message_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{MobileSql.client_message_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@mobile_client_message_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_mobile_attempt_fence_migration(conn, versions) do
    if Enum.member?(versions, @mobile_attempt_fence_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{MobileSql.attempt_fence_schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@mobile_attempt_fence_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp apply_meetings_migration(conn, versions) do
    if Enum.member?(versions, @meetings_migration_version) do
      :ok
    else
      Sqlite3.execute(
        conn,
        """
        BEGIN;
        #{MeetingsSql.schema_sql()}
        INSERT INTO schema_migrations(version) VALUES (#{@meetings_migration_version});
        COMMIT;
        """
      )
    end
  end

  defp migration_versions_for_conn(conn) do
    with {:ok, rows} <-
           query_all(conn, "SELECT version FROM schema_migrations ORDER BY version ASC", []),
         do: {:ok, Enum.map(rows, fn [version] -> version end)}
  end

  defp journal_mode_for_conn(conn) do
    with {:ok, [[mode]]} <- query_all(conn, "PRAGMA journal_mode", []) do
      {:ok, String.downcase(mode)}
    end
  end

  defp insert_message_row(conn, attrs) do
    message = normalize_message_attrs(attrs)

    with :ok <- execute_message_insert(conn, message),
         {:ok, [row]} <-
           query_all(
             conn,
             "SELECT #{@message_column_list} FROM messages WHERE id = last_insert_rowid()",
             []
           ) do
      {:ok, message_row(row)}
    end
  end

  defp execute_message_insert(conn, message) do
    execute(
      conn,
      """
      INSERT INTO messages (
        agent_id,
        owner_id,
        channel,
        chat_id,
        thread_scope,
        sender,
        role,
        kind,
        content,
        metadata_json,
        created_at
      )
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      """,
      message_insert_params(message)
    )
  end

  defp fetch_messages(conn, selector, limit) do
    {limit_sql, limit_params} = fetch_limit(limit)

    with {:ok, {where_sql, params}} <- message_fetch_where_clause(selector),
         {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@message_column_list}
             FROM messages
             WHERE #{where_sql}
             ORDER BY created_at DESC, id DESC
             #{limit_sql}
             """,
             params ++ limit_params
           ) do
      {:ok, rows |> Enum.map(&message_row/1) |> Enum.reverse()}
    end
  end

  # Every row for `:infinity`; the newest `limit` for anything else, bound as
  # it always was.
  defp fetch_limit(:infinity), do: {"", []}
  defp fetch_limit(limit), do: {"LIMIT ?", [limit]}

  defp count_messages(conn, selector) do
    message_selector = normalize_message_selector(selector)

    with {:ok, [[count]]} <-
           query_all(
             conn,
             """
             SELECT COUNT(*)
             FROM messages
             WHERE agent_id = ? AND channel = ? AND chat_id = ? AND thread_scope = ?
             """,
             [
               message_selector.agent_id,
               message_selector.channel,
               message_selector.chat_id,
               message_selector.thread_scope
             ]
           ) do
      {:ok, count}
    end
  end

  defp delete_message_rows(conn, selector) do
    message_selector = normalize_message_selector(selector)

    execute(
      conn,
      """
      DELETE FROM messages
      WHERE agent_id = ? AND channel = ? AND chat_id = ? AND thread_scope = ?
      """,
      [
        message_selector.agent_id,
        message_selector.channel,
        message_selector.chat_id,
        message_selector.thread_scope
      ]
    )
  end

  # A conversation's rows of one kind rewritten in one BEGIN IMMEDIATE: the
  # delete, every insert and the checkpoint commit together or not at all, so a
  # refused row or a VM that dies midway leaves the stored rows as they were.
  # The rows are normalized before the transaction opens. A BEGIN that fails
  # (`:busy`) never opened the transaction, so it returns as is; every failure
  # inside it rolls the whole replace back.
  defp replace_message_rows_tx(conn, selector, rows, checkpoint) do
    message_selector =
      selector
      |> normalize_message_selector()
      |> Map.put(:kind, fetch_string!(selector, :kind))

    messages = Enum.map(rows, &normalize_message_attrs/1)
    checkpoint = normalize_message_checkpoint(checkpoint)

    with :ok <- execute(conn, "BEGIN IMMEDIATE", []) do
      conn
      |> replace_message_rows_in_tx(message_selector, messages, checkpoint)
      |> finish_message_replace(conn)
    end
  end

  defp replace_message_rows_in_tx(conn, message_selector, messages, checkpoint) do
    with :ok <- delete_message_rows_of_kind(conn, message_selector),
         :ok <- insert_message_rows(conn, messages) do
      insert_message_checkpoint(conn, checkpoint)
    end
  end

  defp normalize_message_checkpoint(nil), do: nil

  defp normalize_message_checkpoint(%{message: message, revision: revision}) do
    %{
      message: normalize_message_attrs(message),
      revision: normalize_commit_revision_attrs(revision)
    }
  end

  # The checkpoint's row and its revision, inside the replace's transaction. A
  # revision whose content is already the current one records nothing new.
  defp insert_message_checkpoint(_conn, nil), do: :ok

  defp insert_message_checkpoint(conn, %{message: message, revision: revision}) do
    with :ok <- execute_message_insert(conn, message),
         {:ok, _revision} <- commit_resource_revision_in_tx(conn, revision) do
      :ok
    end
  end

  # In order, stopping at the first row the database refuses.
  defp insert_message_rows(conn, messages) do
    Enum.reduce_while(messages, :ok, fn message, :ok ->
      case execute_message_insert(conn, message) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp delete_message_rows_of_kind(conn, message_selector) do
    execute(
      conn,
      """
      DELETE FROM messages
      WHERE agent_id = ? AND channel = ? AND chat_id = ? AND thread_scope = ? AND kind = ?
      """,
      [
        message_selector.agent_id,
        message_selector.channel,
        message_selector.chat_id,
        message_selector.thread_scope,
        message_selector.kind
      ]
    )
  end

  defp finish_message_replace(:ok, conn) do
    case execute(conn, "COMMIT", []) do
      :ok -> :ok
      {:error, reason} -> rollback_message_replace(conn, reason)
    end
  end

  defp finish_message_replace({:error, reason}, conn), do: rollback_message_replace(conn, reason)

  defp rollback_message_replace(conn, reason) do
    _rollback_result = execute(conn, "ROLLBACK", [])
    {:error, reason}
  end

  defp upsert_memory_row(conn, attrs) do
    memory = normalize_memory_attrs(attrs)

    with :ok <-
           execute(
             conn,
             """
             INSERT INTO memories (
               agent_id,
               owner_id,
               scope_type,
               scope_id,
               category,
               key,
               value,
               confidence,
               promote_target,
               source_message_id,
               source_id,
               source_type,
               source_name,
               source_description,
               session_id,
               run_id,
               created_at,
               updated_at
             )
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
             ON CONFLICT(agent_id, owner_id, scope_type, scope_id, key)
             DO UPDATE SET
               category = excluded.category,
               value = excluded.value,
               confidence = excluded.confidence,
               promote_target = excluded.promote_target,
               source_message_id = excluded.source_message_id,
               source_id = excluded.source_id,
               source_type = excluded.source_type,
               source_name = excluded.source_name,
               source_description = excluded.source_description,
               session_id = excluded.session_id,
               run_id = excluded.run_id,
               archived_at = NULL,
               archived_by = NULL,
               archive_reason = NULL,
               updated_at = excluded.updated_at
             """,
             memory_insert_params(memory)
           ),
         {:ok, row} <- fetch_memory(conn, memory_lookup(memory)) do
      {:ok, row}
    end
  end

  defp fetch_memory(conn, selector) do
    {where_sql, params} = memory_where_clause(selector)

    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@memory_column_list}
             FROM memories
             WHERE #{where_sql}
             ORDER BY updated_at DESC, id DESC
             LIMIT 1
             """,
             params
           ) do
      case rows do
        [row] -> {:ok, memory_row(row)}
        [] -> {:error, :not_found}
      end
    end
  end

  defp fetch_memories(conn, selector) do
    {where_sql, params} = memory_where_clause(selector)

    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@memory_column_list}
             FROM memories
             WHERE #{where_sql}
             ORDER BY updated_at DESC, id DESC
             """,
             params
           ) do
      {:ok, Enum.map(rows, &memory_row/1)}
    end
  end

  defp delete_memory_row(conn, selector) do
    {where_sql, params} = memory_where_clause(selector)
    execute(conn, "DELETE FROM memories WHERE #{where_sql}", params)
  end

  defp update_memory_value_row(conn, selector, value) do
    {where_sql, params} = memory_where_clause(selector)
    now = timestamp_string(DateTime.utc_now())

    with :ok <-
           execute(
             conn,
             "UPDATE memories SET value = ?, updated_at = ? WHERE #{where_sql}",
             [value, now | params]
           ) do
      fetch_memory(conn, selector)
    end
  end

  defp archive_memory_row(conn, selector, archived_by, reason, now) do
    {where_sql, params} = memory_where_clause(selector)
    archived_at = timestamp_string(now)

    with :ok <-
           execute(
             conn,
             """
             UPDATE memories
             SET archived_at = ?, archived_by = ?, archive_reason = ?, updated_at = ?
             WHERE #{where_sql}
             """,
             [archived_at, archived_by, reason, archived_at | params]
           ) do
      fetch_memory(conn, Map.delete(selector, :archived?))
    end
  end

  defp restore_memory_row(conn, id) do
    now = timestamp_string(DateTime.utc_now())

    with :ok <-
           execute(
             conn,
             """
             UPDATE memories
             SET archived_at = NULL, archived_by = NULL, archive_reason = NULL, updated_at = ?
             WHERE id = ?
             """,
             [now, id]
           ) do
      fetch_memory(conn, %{id: id})
    end
  end

  # The memory review's input: what the owner said. A message a guest sent
  # carries `"guest": true` in its metadata (`ConversationStore`) and is never
  # selected, so nothing a guest says is distilled into the owner's memory. A
  # request the owner asked aloud on a Live call carries `"spoken": true` and is
  # never selected either (M56 D10): a spoken fragment, possibly misheard, is
  # not a durable fact. History replay and compaction still read both. The
  # filters are in the query, not after it, so a run of such messages can never
  # fill the page and stall the review cursor behind them.
  defp fetch_user_messages_after(conn, selector, last_id, limit) do
    review_selector = normalize_memory_review_selector(selector)

    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@message_column_list}
             FROM messages
             WHERE agent_id = ?
               AND owner_id = ?
               AND channel = ?
               AND chat_id = ?
               AND thread_scope = ?
               AND role = 'user'
               AND id > ?
               #{@owner_words_sql}
             ORDER BY id ASC
             LIMIT ?
             """,
             [
               review_selector.agent_id,
               review_selector.owner_id,
               review_selector.channel,
               review_selector.chat_id,
               review_selector.thread_scope,
               last_id,
               limit
             ]
           ) do
      {:ok, Enum.map(rows, &message_row/1)}
    end
  end

  defp fetch_recent_owner_messages(conn, selector, since, limit) do
    review_selector = normalize_memory_review_selector(selector)

    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@message_column_list}
             FROM messages
             WHERE agent_id = ?
               AND owner_id = ?
               AND channel = ?
               AND chat_id = ?
               AND thread_scope = ?
               AND role = 'user'
               AND created_at >= ?
               #{@owner_words_sql}
             ORDER BY id DESC
             LIMIT ?
             """,
             [
               review_selector.agent_id,
               review_selector.owner_id,
               review_selector.channel,
               review_selector.chat_id,
               review_selector.thread_scope,
               timestamp_string(since),
               limit
             ]
           ) do
      {:ok, rows |> Enum.map(&message_row/1) |> Enum.reverse()}
    end
  end

  defp fetch_review_conversations(conn, selector) do
    {where_sql, params} = review_conversation_where_clause(selector)

    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT DISTINCT agent_id, owner_id, channel, chat_id, thread_scope
             FROM messages
             WHERE role = 'user' AND #{where_sql}
             ORDER BY agent_id ASC, owner_id ASC, channel ASC, chat_id ASC, thread_scope ASC
             """,
             params
           ) do
      {:ok, Enum.map(rows, &review_conversation_row/1)}
    end
  end

  defp fetch_memory_review_state(conn, selector) do
    review_selector = normalize_memory_review_selector(selector)

    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@memory_review_state_column_list}
             FROM memory_review_state
             WHERE agent_id = ? AND owner_id = ? AND channel = ? AND chat_id = ? AND thread_scope = ?
             LIMIT 1
             """,
             memory_review_selector_params(review_selector)
           ) do
      case rows do
        [row] -> {:ok, memory_review_state_row(row)}
        [] -> {:error, :not_found}
      end
    end
  end

  defp claim_memory_review_row(conn, selector, now, stale_after_ms) do
    review_selector = normalize_memory_review_selector(selector)

    case fetch_memory_review_state(conn, review_selector) do
      {:ok, row} ->
        if active_review?(row, now, stale_after_ms) do
          {:error, :concurrent_run}
        else
          upsert_memory_review_started(conn, review_selector, row, now)
        end

      {:error, :not_found} ->
        upsert_memory_review_started(conn, review_selector, empty_review_state(), now)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp complete_memory_review_row(conn, selector, status, last_id, now) do
    review_selector = normalize_memory_review_selector(selector)
    now_string = timestamp_string(now)

    with :ok <-
           execute(
             conn,
             """
             UPDATE memory_review_state
             SET last_reviewed_message_id = ?,
                 last_reviewed_at = ?,
                 last_review_completed_at = ?,
                 last_review_status = ?,
                 last_review_failed_at = NULL,
                 failure_count = 0,
                 updated_at = ?
             WHERE agent_id = ? AND owner_id = ? AND channel = ? AND chat_id = ? AND thread_scope = ?
             """,
             [last_id, now_string, now_string, Atom.to_string(status), now_string] ++
               memory_review_selector_params(review_selector)
           ) do
      fetch_memory_review_state(conn, review_selector)
    end
  end

  defp fail_memory_review_row(conn, selector, now) do
    review_selector = normalize_memory_review_selector(selector)
    now_string = timestamp_string(now)

    with :ok <-
           execute(
             conn,
             """
             UPDATE memory_review_state
             SET last_review_status = 'failed',
                 last_review_failed_at = ?,
                 failure_count = failure_count + 1,
                 updated_at = ?
             WHERE agent_id = ? AND owner_id = ? AND channel = ? AND chat_id = ? AND thread_scope = ?
             """,
             [now_string, now_string] ++ memory_review_selector_params(review_selector)
           ) do
      fetch_memory_review_state(conn, review_selector)
    end
  end

  defp fetch_messages_in_range(conn, selector, from, until, limit) do
    {sql, params} = messages_in_range_query(selector, from, until, limit)

    with {:ok, rows} <- query_all(conn, sql, params) do
      {:ok, rows |> Enum.map(&message_row/1) |> Enum.reverse()}
    end
  end

  defp record_skill_usage_row(conn, skill_name, kind, now) do
    {views, runs} = skill_usage_increments(kind)

    execute(
      conn,
      """
      INSERT INTO skill_usage (skill_name, views, runs, last_used_at)
      VALUES (?, ?, ?, ?)
      ON CONFLICT(skill_name)
      DO UPDATE SET
        views = views + excluded.views,
        runs = runs + excluded.runs,
        last_used_at = excluded.last_used_at
      """,
      [skill_name, views, runs, timestamp_string(now)]
    )
  end

  defp skill_usage_increments(:view), do: {1, 0}
  defp skill_usage_increments(:run), do: {0, 1}

  defp fetch_skill_usage(conn, skill_name) do
    with {:ok, rows} <-
           query_all(
             conn,
             "SELECT #{@skill_usage_column_list} FROM skill_usage WHERE skill_name = ?",
             [skill_name]
           ) do
      case rows do
        [row] -> {:ok, skill_usage_row(row)}
        [] -> {:error, :not_found}
      end
    end
  end

  defp fetch_all_skill_usage(conn) do
    with {:ok, rows} <-
           query_all(
             conn,
             "SELECT #{@skill_usage_column_list} FROM skill_usage ORDER BY skill_name ASC",
             []
           ) do
      {:ok, Enum.map(rows, &skill_usage_row/1)}
    end
  end

  defp skill_usage_row([skill_name, views, runs, last_used_at]) do
    %{
      skill_name: skill_name,
      views: views,
      runs: runs,
      last_used_at: parse_optional_timestamp(last_used_at)
    }
  end

  defp ensure_skill_curation_state_row(conn, now) do
    now_string = timestamp_string(now)

    with :ok <-
           execute(
             conn,
             """
             INSERT INTO skill_curation_state (id, last_cycle_at, status, updated_at)
             VALUES (1, ?, 'idle', ?)
             ON CONFLICT(id) DO NOTHING
             """,
             [now_string, now_string]
           ) do
      fetch_skill_curation_state(conn)
    end
  end

  defp fetch_skill_curation_state(conn) do
    with {:ok, rows} <-
           query_all(
             conn,
             "SELECT #{@skill_curation_state_column_list} FROM skill_curation_state WHERE id = 1",
             []
           ) do
      case rows do
        [row] -> {:ok, skill_curation_state_row(row)}
        [] -> {:error, :not_found}
      end
    end
  end

  # Fetch -> staleness predicate -> write, serialized by the single-writer
  # GenServer (the claim_memory_review mechanism). A `running` claim younger
  # than `stale_after_ms` refuses; an older one belonged to a killed daemon and
  # is reclaimed, recording the abandoned attempt.
  defp claim_skill_curation_cycle_row(conn, now, stale_after_ms) do
    with {:ok, row} <- fetch_skill_curation_state(conn) do
      case skill_curation_claim_kind(row, now, stale_after_ms) do
        :active -> {:error, :concurrent_run}
        :fresh -> write_skill_curation_claim(conn, now, nil)
        :stale -> write_skill_curation_claim(conn, now, "error:stale_claim")
      end
    end
  end

  defp skill_curation_claim_kind(
         %{status: "running", claimed_at: %DateTime{} = claimed},
         now,
         stale_after_ms
       ) do
    if DateTime.diff(now, claimed, :millisecond) < stale_after_ms do
      :active
    else
      :stale
    end
  end

  defp skill_curation_claim_kind(_row, _now, _stale_after_ms), do: :fresh

  defp write_skill_curation_claim(conn, now, last_status) do
    now_string = timestamp_string(now)

    {set_sql, params} =
      case last_status do
        nil -> {"", []}
        value -> {", last_status = ?", [value]}
      end

    with :ok <-
           execute(
             conn,
             """
             UPDATE skill_curation_state
             SET status = 'running', claimed_at = ?, updated_at = ?#{set_sql}
             WHERE id = 1
             """,
             [now_string, now_string] ++ params
           ) do
      fetch_skill_curation_state(conn)
    end
  end

  defp update_skill_curation_state_row(conn, attrs, now) do
    {set_clauses, params} =
      Enum.reduce(attrs, {[], []}, fn {key, value}, {clauses, acc} ->
        {clause, param} = skill_curation_state_set(key, value)
        {[clause | clauses], [param | acc]}
      end)

    with :ok <-
           execute(
             conn,
             """
             UPDATE skill_curation_state
             SET #{Enum.map_join(Enum.reverse(set_clauses), ", ", & &1)}, updated_at = ?
             WHERE id = 1
             """,
             Enum.reverse(params) ++ [timestamp_string(now)]
           ) do
      fetch_skill_curation_state(conn)
    end
  end

  defp skill_curation_state_set(key, value) when key in @skill_curation_state_timestamp_cols do
    {"#{key} = ?", optional_timestamp_string(value)}
  end

  defp skill_curation_state_set(key, value) when key in @skill_curation_state_plain_cols do
    {"#{key} = ?", value}
  end

  defp insert_skill_curation_proposal_row(conn, attrs) do
    with :ok <-
           execute(
             conn,
             """
             INSERT INTO skill_curation_proposals (
               token, cycle_session_id, kind, skill_name, task_signature,
               summary, outline_json, evidence_json, status, created_at
             )
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
             """,
             [
               Map.fetch!(attrs, :token),
               Map.fetch!(attrs, :cycle_session_id),
               Map.fetch!(attrs, :kind),
               Map.fetch!(attrs, :skill_name),
               Map.fetch!(attrs, :task_signature),
               Map.fetch!(attrs, :summary),
               Map.get(attrs, :outline_json),
               Map.get(attrs, :evidence_json),
               Map.fetch!(attrs, :status),
               timestamp_string(Map.fetch!(attrs, :created_at))
             ]
           ),
         {:ok, rows} <-
           query_all(
             conn,
             "SELECT #{@skill_curation_proposal_column_list} FROM skill_curation_proposals WHERE id = last_insert_rowid()",
             []
           ) do
      case rows do
        [row] -> {:ok, skill_curation_proposal_row(row)}
        _other -> {:error, :insert_readback_failed}
      end
    end
  end

  defp fetch_skill_curation_proposal(conn, token) do
    with {:ok, rows} <-
           query_all(
             conn,
             "SELECT #{@skill_curation_proposal_column_list} FROM skill_curation_proposals WHERE token = ?",
             [token]
           ) do
      case rows do
        [row] -> {:ok, skill_curation_proposal_row(row)}
        [] -> {:error, :not_found}
      end
    end
  end

  defp fetch_skill_curation_proposals(conn, filter) do
    {where_sql, params} = skill_curation_proposal_where(filter)

    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@skill_curation_proposal_column_list} FROM skill_curation_proposals
             WHERE #{where_sql}
             ORDER BY created_at ASC, id ASC
             """,
             params
           ) do
      {:ok, Enum.map(rows, &skill_curation_proposal_row/1)}
    end
  end

  defp skill_curation_proposal_where(filter) do
    base =
      if Map.get(filter, :include_cleared, false) do
        {["1 = 1"], []}
      else
        {["disposition_cleared_at IS NULL"], []}
      end

    base
    |> skill_curation_where_statuses(Map.get(filter, :statuses))
    |> skill_curation_where_eq("kind", Map.get(filter, :kind))
    |> skill_curation_where_eq("skill_name", Map.get(filter, :skill_name))
    |> skill_curation_where_eq("task_signature", Map.get(filter, :task_signature))
    |> then(fn {clauses, params} -> {Enum.join(clauses, " AND "), params} end)
  end

  defp skill_curation_where_statuses(acc, nil), do: acc
  defp skill_curation_where_statuses(acc, []), do: acc

  defp skill_curation_where_statuses({clauses, params}, statuses) when is_list(statuses) do
    placeholders = Enum.map_join(statuses, ", ", fn _ -> "?" end)
    {clauses ++ ["status IN (#{placeholders})"], params ++ statuses}
  end

  defp skill_curation_where_eq(acc, _column, nil), do: acc

  defp skill_curation_where_eq({clauses, params}, column, value) do
    {clauses ++ ["#{column} = ?"], params ++ [value]}
  end

  @skill_curation_terminal_statuses ["approved", "declined", "expired", "failed"]

  defp transition_skill_curation_proposal_row(conn, token, expected, to_status, attrs, now) do
    with {:ok, row} <- fetch_skill_curation_proposal(conn, token) do
      if row.status in expected do
        write_skill_curation_transition(conn, token, to_status, attrs, now)
      else
        {:error, {:invalid_status, row.status}}
      end
    end
  end

  defp write_skill_curation_transition(conn, token, to_status, attrs, now) do
    actioned_sql =
      if to_status in @skill_curation_terminal_statuses, do: ", actioned_at = ?", else: ""

    {origin_sql, origin_params} = skill_curation_origin_set(attrs)

    params =
      [to_status] ++
        if(to_status in @skill_curation_terminal_statuses, do: [timestamp_string(now)], else: []) ++
        origin_params ++ [token]

    with :ok <-
           execute(
             conn,
             """
             UPDATE skill_curation_proposals
             SET status = ?#{actioned_sql}#{origin_sql}
             WHERE token = ?
             """,
             params
           ) do
      fetch_skill_curation_proposal(conn, token)
    end
  end

  defp skill_curation_origin_set(attrs) do
    Enum.reduce([:origin_channel, :origin_chat_id], {"", []}, fn key, {sql, params} ->
      case Map.get(attrs, key) do
        nil -> {sql, params}
        value -> {sql <> ", #{key} = ?", params ++ [value]}
      end
    end)
  end

  defp sweep_skill_curation_proposal_rows(conn, now, supersession_days, max_cycles) do
    now_string = timestamp_string(now)
    cutoff = timestamp_string(DateTime.add(now, -supersession_days * 86_400, :second))

    with {:ok, expired_pending} <-
           sweep_expire(
             conn,
             """
             UPDATE skill_curation_proposals
             SET status = 'expired', actioned_at = ?
             WHERE status = 'pending' AND created_at < ?
             """,
             [now_string, cutoff]
           ),
         :ok <-
           execute(
             conn,
             "UPDATE skill_curation_proposals SET deferred_cycles = deferred_cycles + 1 " <>
               "WHERE status = 'deferred'",
             []
           ),
         {:ok, expired_deferred} <-
           sweep_expire(
             conn,
             """
             UPDATE skill_curation_proposals
             SET status = 'expired', actioned_at = ?
             WHERE status = 'deferred' AND deferred_cycles > ?
             """,
             [now_string, max_cycles]
           ) do
      {:ok, %{expired_pending: expired_pending, expired_deferred: expired_deferred}}
    end
  end

  defp sweep_expire(conn, sql, params) do
    with :ok <- execute(conn, sql, params) do
      Sqlite3.changes(conn)
    end
  end

  defp clear_skill_curation_disposition_rows(conn, selector, now) do
    {where_sql, params} = skill_curation_clear_where(selector)

    with :ok <-
           execute(
             conn,
             """
             UPDATE skill_curation_proposals
             SET disposition_cleared_at = ?
             WHERE status IN ('declined', 'expired') AND disposition_cleared_at IS NULL
               AND #{where_sql}
             """,
             [timestamp_string(now)] ++ params
           ) do
      Sqlite3.changes(conn)
    end
  end

  defp skill_curation_clear_where(%{token: token}) when is_binary(token) do
    {"token = ?", [token]}
  end

  defp skill_curation_clear_where(%{task_signature: signature}) when is_binary(signature) do
    {"task_signature = ?", [signature]}
  end

  defp insert_skill_curation_ledger_row(conn, attrs) do
    with :ok <-
           execute(
             conn,
             """
             INSERT INTO skill_curation_ledger (
               skill_name, task_signature, status, created_proposal_id, created_at
             )
             VALUES (?, ?, ?, ?, ?)
             """,
             [
               Map.fetch!(attrs, :skill_name),
               Map.fetch!(attrs, :task_signature),
               Map.fetch!(attrs, :status),
               Map.fetch!(attrs, :created_proposal_id),
               timestamp_string(Map.fetch!(attrs, :created_at))
             ]
           ) do
      fetch_skill_curation_ledger(conn, Map.fetch!(attrs, :skill_name))
    end
  end

  defp fetch_skill_curation_ledger(conn, skill_name) do
    with {:ok, rows} <-
           query_all(
             conn,
             "SELECT #{@skill_curation_ledger_column_list} FROM skill_curation_ledger WHERE skill_name = ?",
             [
               skill_name
             ]
           ) do
      case rows do
        [row] -> {:ok, skill_curation_ledger_row(row)}
        [] -> {:error, :not_found}
      end
    end
  end

  defp fetch_skill_curation_ledger_rows(conn, filter) do
    {where_sql, params} =
      case Map.get(filter, :status) do
        nil -> {"1 = 1", []}
        status -> {"status = ?", [status]}
      end

    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@skill_curation_ledger_column_list} FROM skill_curation_ledger
             WHERE #{where_sql}
             ORDER BY created_at ASC, id ASC
             """,
             params
           ) do
      {:ok, Enum.map(rows, &skill_curation_ledger_row/1)}
    end
  end

  defp update_skill_curation_ledger_row(conn, skill_name, attrs) do
    {set_clauses, params} =
      Enum.reduce(attrs, {[], []}, fn {key, value}, {clauses, acc} ->
        {clause, param} = skill_curation_ledger_set(key, value)
        {[clause | clauses], [param | acc]}
      end)

    with {:ok, _row} <- fetch_skill_curation_ledger(conn, skill_name),
         :ok <-
           execute(
             conn,
             """
             UPDATE skill_curation_ledger
             SET #{Enum.map_join(Enum.reverse(set_clauses), ", ", & &1)}
             WHERE skill_name = ?
             """,
             Enum.reverse(params) ++ [skill_name]
           ) do
      fetch_skill_curation_ledger(conn, skill_name)
    end
  end

  defp skill_curation_ledger_set(key, value) when key in @skill_curation_ledger_timestamp_cols do
    {"#{key} = ?", optional_timestamp_string(value)}
  end

  defp skill_curation_ledger_set(key, value) when key in @skill_curation_ledger_plain_cols do
    {"#{key} = ?", value}
  end

  defp delete_skill_curation_ledger_row(conn, skill_name) do
    execute(conn, "DELETE FROM skill_curation_ledger WHERE skill_name = ?", [skill_name])
  end

  defp skill_curation_state_row([
         _id,
         last_cycle_at,
         retry_at,
         claimed_at,
         status,
         last_status,
         updated_at
       ]) do
    %{
      last_cycle_at: parse_optional_timestamp(last_cycle_at),
      retry_at: parse_optional_timestamp(retry_at),
      claimed_at: parse_optional_timestamp(claimed_at),
      status: status,
      last_status: last_status,
      updated_at: parse_timestamp!(updated_at)
    }
  end

  defp skill_curation_proposal_row([
         id,
         token,
         cycle_session_id,
         kind,
         skill_name,
         task_signature,
         summary,
         outline_json,
         evidence_json,
         status,
         deferred_cycles,
         disposition_cleared_at,
         origin_channel,
         origin_chat_id,
         created_at,
         actioned_at
       ]) do
    %{
      id: id,
      token: token,
      cycle_session_id: cycle_session_id,
      kind: kind,
      skill_name: skill_name,
      task_signature: task_signature,
      summary: summary,
      outline_json: outline_json,
      evidence_json: evidence_json,
      status: status,
      deferred_cycles: deferred_cycles,
      disposition_cleared_at: parse_optional_timestamp(disposition_cleared_at),
      origin_channel: origin_channel,
      origin_chat_id: origin_chat_id,
      created_at: parse_timestamp!(created_at),
      actioned_at: parse_optional_timestamp(actioned_at)
    }
  end

  defp skill_curation_ledger_row([
         id,
         skill_name,
         task_signature,
         status,
         created_proposal_id,
         created_at,
         last_updated_at,
         archived_at,
         archive_path
       ]) do
    %{
      id: id,
      skill_name: skill_name,
      task_signature: task_signature,
      status: status,
      created_proposal_id: created_proposal_id,
      created_at: parse_timestamp!(created_at),
      last_updated_at: parse_optional_timestamp(last_updated_at),
      archived_at: parse_optional_timestamp(archived_at),
      archive_path: archive_path
    }
  end

  defp search_memory_rows(conn, query, selector, limit) do
    {where_sql, params} = search_memory_where_clause(selector)

    with {:ok, match} <- FtsMatch.expression(query),
         {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT
               #{@memory_column_list_memories},
               bm25(memories_fts) AS rank
             FROM memories_fts
             JOIN memories ON memories.id = memories_fts.rowid
             WHERE memories_fts MATCH ? AND #{where_sql}
             ORDER BY bm25(memories_fts), memories.updated_at DESC, memories.id DESC
             LIMIT ?
             """,
             [match | params] ++ [limit]
           ) do
      {:ok, Enum.map(rows, &memory_search_row/1)}
    end
  end

  defp search_message_rows(conn, query, selector, limit) do
    {where_sql, params} = message_where_clause(selector)

    with {:ok, match} <- FtsMatch.expression(query),
         {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT
               #{@message_column_list_messages},
               bm25(messages_fts) AS rank
             FROM messages_fts
             JOIN messages ON messages.id = messages_fts.rowid
             WHERE messages_fts MATCH ? AND #{where_sql}
             ORDER BY bm25(messages_fts), messages.created_at DESC, messages.id DESC
             LIMIT ?
             """,
             [match | params] ++ [limit]
           ) do
      {:ok, Enum.map(rows, &message_search_row/1)}
    end
  end

  defp upsert_resource_row(conn, attrs) do
    resource = normalize_resource_attrs(attrs)

    with :ok <-
           execute(
             conn,
             """
             INSERT INTO resources (
               agent_id,
               resource_type,
               scope_id,
               resource_path,
               current_revision,
               updated_at
             )
             VALUES (?, ?, ?, ?, ?, ?)
             ON CONFLICT(agent_id, resource_type, scope_id)
             DO UPDATE SET
               resource_path = COALESCE(excluded.resource_path, resources.resource_path),
               current_revision = excluded.current_revision,
               updated_at = excluded.updated_at
             """,
             resource_upsert_params(resource)
           ),
         {:ok, row} <- fetch_resource(conn, resource_selector(resource)) do
      {:ok, row}
    end
  end

  defp fetch_resource(conn, selector) do
    resource = normalize_resource_selector(selector)

    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@resource_column_list}
             FROM resources
             WHERE agent_id = ? AND resource_type = ? AND scope_id = ?
             LIMIT 1
             """,
             [resource.agent_id, resource.resource_type, resource.scope_id]
           ) do
      case rows do
        [row] -> {:ok, resource_row(row)}
        [] -> {:error, :not_found}
      end
    end
  end

  defp fetch_resources(conn, selector) do
    selector
    |> normalize_resource_list_selector()
    |> resource_list_query()
    |> then(fn {sql, params} ->
      with {:ok, rows} <- query_all(conn, sql, params) do
        {:ok, Enum.map(rows, &resource_row/1)}
      end
    end)
  end

  defp insert_revision_row(conn, attrs) do
    revision = normalize_revision_attrs(attrs)

    with :ok <-
           execute(
             conn,
             """
             INSERT INTO resource_revisions (
               agent_id,
               resource_type,
               scope_id,
               revision,
               parent_revision,
               content_hash,
               content,
               byte_size,
               mutation_source,
               provenance_json,
               created_at
             )
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
             """,
             revision_insert_params(revision)
           ),
         {:ok, [row]} <-
           query_all(
             conn,
             "SELECT #{@resource_revision_column_list} FROM resource_revisions WHERE id = last_insert_rowid()",
             []
           ) do
      {:ok, resource_revision_row(row)}
    end
  end

  defp commit_resource_revision_tx(conn, attrs) do
    revision = normalize_commit_revision_attrs(attrs)

    with :ok <- execute(conn, "BEGIN IMMEDIATE", []),
         result <- commit_resource_revision_in_tx(conn, revision),
         :ok <- finish_resource_commit(conn, result) do
      result
    else
      {:error, :busy} -> {:error, :busy}
      {:error, reason} -> rollback_resource_commit(conn, reason)
    end
  end

  defp commit_resource_revision_in_tx(conn, revision) do
    with {:ok, current} <- fetch_resource_current(conn, revision),
         false <- current.content_hash == revision.content_hash,
         attrs <- revision_attrs_for_commit(revision, current),
         {:ok, inserted} <- insert_revision_row(conn, attrs),
         {:ok, _resource} <-
           upsert_resource_row(conn, resource_attrs_for_commit(revision, inserted)) do
      {:ok, inserted}
    else
      true -> {:ok, :unchanged}
      {:error, reason} -> {:error, reason}
    end
  end

  defp finish_resource_commit(conn, {:ok, _result}) do
    execute(conn, "COMMIT", [])
  end

  defp finish_resource_commit(_conn, {:error, reason}), do: {:error, reason}

  defp rollback_resource_commit(conn, reason) do
    _rollback_result = execute(conn, "ROLLBACK", [])
    {:error, reason}
  end

  defp fetch_resource_current(conn, selector) do
    resource = normalize_resource_selector(selector)

    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT resources.current_revision, resource_revisions.content_hash
             FROM resources
             LEFT JOIN resource_revisions
               ON resource_revisions.agent_id = resources.agent_id
              AND resource_revisions.resource_type = resources.resource_type
              AND resource_revisions.scope_id = resources.scope_id
              AND resource_revisions.revision = resources.current_revision
             WHERE resources.agent_id = ?
               AND resources.resource_type = ?
               AND resources.scope_id = ?
             LIMIT 1
             """,
             [resource.agent_id, resource.resource_type, resource.scope_id]
           ) do
      case rows do
        [[current_revision, content_hash]] ->
          {:ok, %{current_revision: current_revision, content_hash: content_hash}}

        [] ->
          {:ok, %{current_revision: 0, content_hash: nil}}
      end
    end
  end

  defp fetch_revision(conn, selector) do
    revision = normalize_revision_selector(selector)

    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@resource_revision_column_list}
             FROM resource_revisions
             WHERE agent_id = ? AND resource_type = ? AND scope_id = ? AND revision = ?
             LIMIT 1
             """,
             [revision.agent_id, revision.resource_type, revision.scope_id, revision.revision]
           ) do
      case rows do
        [row] -> {:ok, resource_revision_row(row)}
        [] -> {:error, :not_found}
      end
    end
  end

  defp fetch_latest_revision(conn, selector) do
    resource = normalize_resource_selector(selector)

    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@resource_revision_column_list}
             FROM resource_revisions
             WHERE agent_id = ? AND resource_type = ? AND scope_id = ?
             ORDER BY revision DESC
             LIMIT 1
             """,
             [resource.agent_id, resource.resource_type, resource.scope_id]
           ) do
      case rows do
        [row] -> {:ok, resource_revision_row(row)}
        [] -> {:error, :not_found}
      end
    end
  end

  defp fetch_revisions(conn, selector, limit, offset) do
    resource = normalize_resource_selector(selector)

    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@resource_revision_column_list}
             FROM resource_revisions
             WHERE agent_id = ? AND resource_type = ? AND scope_id = ?
             ORDER BY revision DESC
             LIMIT ? OFFSET ?
             """,
             [resource.agent_id, resource.resource_type, resource.scope_id, limit, offset]
           ) do
      {:ok, Enum.map(rows, &resource_revision_row/1)}
    end
  end

  defp count_revisions(conn, selector) do
    resource = normalize_resource_selector(selector)

    with {:ok, [[count]]} <-
           query_all(
             conn,
             """
             SELECT COUNT(*)
             FROM resource_revisions
             WHERE agent_id = ? AND resource_type = ? AND scope_id = ?
             """,
             [resource.agent_id, resource.resource_type, resource.scope_id]
           ) do
      {:ok, count}
    end
  end

  defp create_job_with_source_tx(conn, job_attrs, source_attrs) do
    with :ok <- execute(conn, "BEGIN IMMEDIATE", []),
         result <- create_job_with_source_in_tx(conn, job_attrs, source_attrs),
         :ok <- finish_job_create(conn, result) do
      result
    else
      {:error, :busy} -> {:error, :busy}
      {:error, reason} -> rollback_job_create(conn, reason)
    end
  end

  defp create_job_with_source_in_tx(conn, job_attrs, source_attrs) do
    with {:ok, _source} <- upsert_memory_source_row(conn, source_attrs),
         {:ok, job} <- upsert_scheduled_job_row(conn, job_attrs) do
      {:ok, job}
    end
  end

  defp finish_job_create(conn, {:ok, _job}) do
    execute(conn, "COMMIT", [])
  end

  defp finish_job_create(_conn, {:error, reason}), do: {:error, reason}

  defp rollback_job_create(conn, reason) do
    _rollback_result = execute(conn, "ROLLBACK", [])
    {:error, reason}
  end

  # Due by its next run, its expiry or its retry (M106 §5.3), earliest first.
  # Each row carries its retry's time (`retry_at`, nil for none), read by name.
  defp fetch_due_scheduled_jobs(conn, now, limit) do
    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@scheduled_job_column_list_j}, r.retry_at
             FROM scheduled_jobs j
             LEFT JOIN job_retries r ON r.job_id = j.id
             WHERE j.enabled = 1
               AND j.state = 'scheduled'
               AND (
                 (j.next_run_at IS NOT NULL AND j.next_run_at <= ?)
                 OR (j.expires_at IS NOT NULL AND j.expires_at <= ?)
                 OR (r.retry_at IS NOT NULL AND r.retry_at <= ?)
               )
             ORDER BY #{@earliest_wakeup_sql} ASC, j.id ASC
             LIMIT ?
             """,
             [timestamp_string(now), timestamp_string(now), CuesSql.stamp(now), limit]
           ) do
      {:ok, Enum.map(rows, &scheduled_job_with_retry/1)}
    end
  end

  defp fetch_next_scheduled_job(conn) do
    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@scheduled_job_column_list_j}, r.retry_at
             FROM scheduled_jobs j
             LEFT JOIN job_retries r ON r.job_id = j.id
             WHERE j.enabled = 1
               AND j.state = 'scheduled'
               AND (j.next_run_at IS NOT NULL OR j.expires_at IS NOT NULL OR r.retry_at IS NOT NULL)
             ORDER BY #{@earliest_wakeup_sql} ASC, j.id ASC
             LIMIT 1
             """,
             []
           ) do
      case rows do
        [row] -> {:ok, scheduled_job_with_retry(row)}
        [] -> {:ok, nil}
      end
    end
  end

  # A job row read with its retry's time appended after the job's own columns.
  defp scheduled_job_with_retry(row) do
    {job_columns, [retry_at]} = Enum.split(row, -1)
    Map.put(scheduled_job_row(job_columns), :retry_at, CuesSql.parse_stamp(retry_at))
  end

  # A due run is also the retry a job held (M106 §5.3): its time is cleared and
  # its count kept, so the run counts as the next attempt.
  defp claim_due_job_tx(conn, id, job_attrs, run_attrs, now) do
    transact_claim(conn, fn ->
      conn
      |> claim_in_tx(id, job_attrs, run_attrs, fetch_claimable_due_job(conn, id, now))
      |> then_in_claim(fn -> JobRetriesSql.clear_retry_at(conn, id) end)
    end)
  end

  # A manual ("run now") claim is identical to a due claim except it skips the
  # due-time gate — the same single-flight guard and atomic upserts still apply.
  # It is the owner's action, so the job's retry goes with it (M106 §5.3).
  defp claim_job_now_tx(conn, id, job_attrs, run_attrs) do
    transact_claim(conn, fn ->
      conn
      |> claim_in_tx(id, job_attrs, run_attrs, fetch_claimable_job(conn, id))
      |> then_in_claim(fn -> JobRetriesSql.delete(conn, id) end)
    end)
  end

  # A retry's claim (M106 §5.3) is the due claim's with the retry for its gate:
  # the job read while it holds a retry due by `now`, taken without moving its
  # next run, and the retry's time cleared with its count kept.
  defp claim_retry_job_tx(conn, id, job_attrs, run_attrs, now) do
    transact_claim(conn, fn ->
      conn
      |> claim_in_tx(id, job_attrs, run_attrs, fetch_claimable_retry_job(conn, id, now))
      |> then_in_claim(fn -> JobRetriesSql.clear_retry_at(conn, id) end)
    end)
  end

  defp then_in_claim({:ok, _claimed} = claimed, write) do
    case write.() do
      :ok -> claimed
      {:error, reason} -> {:error, reason}
    end
  end

  defp then_in_claim({:error, reason}, _write), do: {:error, reason}

  defp fetch_claimable_retry_job(conn, id, now) do
    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@scheduled_job_column_list_j}
             FROM scheduled_jobs j
             JOIN job_retries r ON r.job_id = j.id
             WHERE j.id = ?
               AND j.enabled = 1
               AND j.state = 'scheduled'
               AND r.retry_at IS NOT NULL
               AND r.retry_at <= ?
             LIMIT 1
             """,
             [id, CuesSql.stamp(now)]
           ) do
      case rows do
        [row] -> {:ok, scheduled_job_row(row)}
        [] -> {:error, :not_due}
      end
    end
  end

  # A cue claim (M60 §9.2): the eligible delivery, the job and its run, and the
  # delivery's move to `claimed`, in one BEGIN IMMEDIATE. The job is taken with
  # `state: "running"` alone whatever its schedule kind, so a one-off's instant
  # is never consumed by a cue (design §2.4 row 1). The delivery is read inside
  # the transaction, so a row moved since the candidate read is nothing due.
  defp claim_cue_run_tx(conn, job_id, run_attrs, now) do
    CuesSql.with_immediate_transaction(conn, fn ->
      claim_cue_run_in_tx(conn, job_id, run_attrs, now)
    end)
  end

  defp claim_cue_run_in_tx(conn, job_id, run_attrs, now) do
    job_attrs = %{state: "running", updated_at: now}

    with {:ok, delivery} <- CuesRunsSql.eligible_delivery(conn, job_id, now),
         run_attrs = Map.merge(run_attrs, %{trigger: "cue", cue_delivery_id: delivery.id}),
         {:ok, {job, run}} <-
           claim_in_tx(conn, job_id, job_attrs, run_attrs, fetch_claimable_job(conn, job_id)),
         :ok <- claim_delivery(conn, delivery.id, run.id) do
      claimed = Map.merge(delivery, %{state: "claimed", claimed_run_id: run.id})
      {:ok, %{job: job, run: run, delivery: claimed}}
    end
  end

  defp claim_delivery(conn, delivery_id, run_id) do
    CuesSql.transition(conn, delivery_id, "passed", :none, "claimed", %{claimed_run_id: run_id})
  end

  # A follow-up's claim (M60_WATCHER_CODING_RUNS.md §4.2): the trigger, the job
  # and its run, and the trigger's move to `started`, in one BEGIN IMMEDIATE,
  # through the claim every job run takes, so one job holds one run. A job that
  # cannot take one refuses the trigger in the same commit.
  defp claim_follow_up_run_tx(conn, trigger_id, run_attrs, now) do
    CuesSql.with_immediate_transaction(conn, fn ->
      with {:ok, trigger} <- CuesFollowUpSql.claimable(conn, trigger_id) do
        claim_follow_up_job(conn, trigger, Map.put(run_attrs, :trigger, "watcher"), now)
      end
    end)
  end

  defp claim_follow_up_job(conn, trigger, run_attrs, now) do
    job_attrs = %{state: "running", updated_at: now}
    fetched = fetch_claimable_job(conn, trigger.job_id)

    case claim_in_tx(conn, trigger.job_id, job_attrs, run_attrs, fetched) do
      {:ok, {job, run}} ->
        with {:ok, started} <- CuesFollowUpSql.mark_started(conn, trigger.id, run.id, now),
             do: {:ok, {:started, %{job: job, run: run, trigger: started}}}

      {:error, reason} when reason in [:not_runnable, :already_running] ->
        refuse_follow_up(conn, trigger, reason)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp refuse_follow_up(conn, trigger, reason) do
    with {:ok, sentence} <- follow_up_refusal(conn, trigger.job_id, reason),
         {:ok, refused} <- CuesFollowUpSql.refuse_starting(conn, trigger.id, sentence) do
      {:ok, {:refused, refused}}
    end
  end

  @follow_up_running "Not started: it is already running."

  # Fermix's sentence for a follow-up whose job could not take its run, read
  # from the job row in the claim's transaction.
  defp follow_up_refusal(_conn, _job_id, :already_running), do: {:ok, @follow_up_running}

  defp follow_up_refusal(conn, job_id, :not_runnable) do
    case fetch_scheduled_job(conn, job_id) do
      {:ok, %{state: "running"}} -> {:ok, @follow_up_running}
      {:ok, %{enabled?: false}} -> {:ok, "Not started: the follow-up is paused."}
      {:ok, %{state: state}} -> {:ok, "Not started: the follow-up's job is #{state}."}
      {:error, :not_found} -> {:ok, "Not started: the follow-up's job is gone."}
      {:error, reason} -> {:error, reason}
    end
  end

  defp transact_claim(conn, claim_fun) do
    with :ok <- execute(conn, "BEGIN IMMEDIATE", []),
         result <- claim_fun.(),
         :ok <- finish_job_claim(conn, result) do
      result
    else
      {:error, :busy} -> {:error, :busy}
      {:error, reason} -> rollback_job_claim(conn, reason)
    end
  end

  defp claim_in_tx(conn, id, job_attrs, run_attrs, fetch_result) do
    with {:ok, job} <- fetch_result,
         :ok <- ensure_no_active_job_run(conn, id),
         {:ok, claimed_job} <- upsert_scheduled_job_row(conn, Map.merge(job, job_attrs)),
         {:ok, run} <- upsert_job_run_row(conn, run_attrs) do
      {:ok, {claimed_job, run}}
    end
  end

  defp fetch_claimable_due_job(conn, id, now) do
    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@scheduled_job_column_list}
             FROM scheduled_jobs
             WHERE id = ?
               AND enabled = 1
               AND state = 'scheduled'
               AND (
                 (next_run_at IS NOT NULL AND next_run_at <= ?)
                 OR (expires_at IS NOT NULL AND expires_at <= ?)
               )
             LIMIT 1
             """,
             [id, timestamp_string(now), timestamp_string(now)]
           ) do
      case rows do
        [row] -> {:ok, scheduled_job_row(row)}
        [] -> {:error, :not_due}
      end
    end
  end

  defp fetch_claimable_job(conn, id) do
    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@scheduled_job_column_list}
             FROM scheduled_jobs
             WHERE id = ?
               AND enabled = 1
               AND state = 'scheduled'
             LIMIT 1
             """,
             [id]
           ) do
      case rows do
        [row] -> {:ok, scheduled_job_row(row)}
        [] -> {:error, :not_runnable}
      end
    end
  end

  defp ensure_no_active_job_run(conn, id) do
    with {:ok, [[count]]} <-
           query_all(
             conn,
             """
             SELECT COUNT(*)
             FROM job_runs
             WHERE job_id = ?
               AND status IN ('queued', 'running')
             """,
             [id]
           ) do
      if count == 0 do
        :ok
      else
        {:error, :already_running}
      end
    end
  end

  defp finish_job_claim(conn, {:ok, {_job, _run}}) do
    execute(conn, "COMMIT", [])
  end

  defp finish_job_claim(_conn, {:error, reason}), do: {:error, reason}

  defp rollback_job_claim(conn, reason) do
    _rollback_result = execute(conn, "ROLLBACK", [])
    {:error, reason}
  end

  # A run's final write and its job's release in one BEGIN IMMEDIATE
  # transaction, as `claim_in_tx/5` took the job and inserted the run together.
  # A BEGIN that fails (`:busy`) never opened the transaction, so it returns as
  # is; every failure inside it rolls both writes back.
  defp settle_job_run_tx(conn, attrs, settle_by) do
    with :ok <- execute(conn, "BEGIN IMMEDIATE", []) do
      conn
      |> settle_job_run_in_tx(attrs, settle_by)
      |> finish_job_settle(conn)
    end
  end

  # The retry is decided from the run row as written (its `tools_started_at`)
  # and the job as released, so it reads what this transaction holds; the
  # heal follows the retry, which decides whether there is a failure to take.
  defp settle_job_run_in_tx(conn, attrs, settle_by) do
    facts = Map.get(attrs, :heal_facts, %{})

    with :ok <- ensure_job_run_active(conn, attrs.id),
         :ok <- ensure_not_cue_run(conn, attrs.id),
         {:ok, run} <- upsert_job_run_row(conn, attrs),
         :ok <- release_settled_job(conn, run),
         {:ok, job} <- fetch_scheduled_job(conn, run.job_id),
         {:ok, retry} <- JobRetriesSql.settle(conn, job, run, settle_by),
         {:ok, settlement} <- JobHealsSql.settle(conn, job, run, retry, facts) do
      {:ok, {run, job, settlement}}
    end
  end

  # A cue run's final write, its job's release and its delivery's move (M60
  # §9.4), in the one transaction `settle_job_run_tx/2` uses for the first two.
  defp settle_cue_run_tx(conn, attrs, settle_by) do
    with :ok <- execute(conn, "BEGIN IMMEDIATE", []) do
      conn
      |> settle_cue_run_in_tx(attrs, settle_by)
      |> finish_job_settle(conn)
    end
  end

  defp settle_cue_run_in_tx(conn, attrs, settle_by) do
    with :ok <- ensure_job_run_active(conn, attrs.id),
         {:ok, "cue"} <- active_run_trigger(conn, attrs.id),
         {:ok, run} <- upsert_job_run_row(conn, attrs),
         :ok <- release_cue_job(conn, run),
         {:ok, settlement} <- CuesRunsSql.settle_delivery(conn, run, settle_by, run.completed_at),
         {:ok, job} <- fetch_scheduled_job(conn, run.job_id) do
      {:ok, {run, job, settlement}}
    else
      {:ok, _other_trigger} -> {:error, :not_a_cue_run}
      {:error, reason} -> {:error, reason}
    end
  end

  # A cue run settles only through `settle_cue_run_tx/3`, which moves its
  # delivery; this refusal keeps every other settle from releasing one alone.
  defp ensure_not_cue_run(conn, id) do
    case active_run_trigger(conn, id) do
      {:ok, "cue"} -> {:error, :cue_run}
      {:ok, _trigger} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp active_run_trigger(conn, id) do
    with {:ok, [[trigger]]} <-
           query_all(conn, "SELECT trigger FROM job_runs WHERE id = ? LIMIT 1", [id]) do
      {:ok, trigger}
    end
  end

  # A cue run's release (M60 §9.4): only `running` goes back to `scheduled`.
  # `last_run_at`, `last_status` and `last_error` stay as the job's non-cue
  # runs left them: a cue run's error can quote text the model wrote from a
  # cue, and `list_jobs` returns `last_error` unframed.
  defp release_cue_job(conn, run) do
    execute(
      conn,
      """
      UPDATE scheduled_jobs
      SET state = CASE WHEN state = 'running' THEN 'scheduled' ELSE state END,
          updated_at = ?
      WHERE id = ?
      """,
      [timestamp_string(run.updated_at), run.job_id]
    )
  end

  defp ensure_job_run_active(conn, id) do
    with {:ok, rows} <- query_all(conn, "SELECT status FROM job_runs WHERE id = ? LIMIT 1", [id]) do
      case rows do
        [[status]] when status in ["queued", "running"] -> :ok
        _settled_or_missing -> {:error, :run_not_active}
      end
    end
  end

  # Column-targeted, never a whole row from an earlier read: `running` goes
  # back to `scheduled`, any other state is kept, and the run's outcome goes in
  # last_*. A one-off is done only if its claim consumed it (next_run_at
  # cleared) and no edit made mid-run has set a new instant since.
  defp release_settled_job(conn, run) do
    execute(
      conn,
      """
      UPDATE scheduled_jobs
      SET state = CASE
            WHEN schedule_kind = 'once' AND next_run_at IS NULL THEN 'completed'
            WHEN state = 'running' THEN 'scheduled'
            ELSE state
          END,
          enabled = CASE WHEN schedule_kind = 'once' AND next_run_at IS NULL THEN 0 ELSE enabled END,
          last_run_at = ?,
          last_status = ?,
          last_error = ?,
          updated_at = ?
      WHERE id = ?
      """,
      [
        timestamp_string(run.completed_at),
        run.status,
        run.error,
        timestamp_string(run.updated_at),
        run.job_id
      ]
    )
  end

  defp finish_job_settle({:ok, _settled} = result, conn) do
    case execute(conn, "COMMIT", []) do
      :ok -> result
      {:error, reason} -> rollback_job_settle(conn, reason)
    end
  end

  defp finish_job_settle({:error, reason}, conn), do: rollback_job_settle(conn, reason)

  defp rollback_job_settle(conn, reason) do
    _rollback_result = execute(conn, "ROLLBACK", [])
    {:error, reason}
  end

  defp delete_scheduled_job_if_idle_tx(conn, id) do
    with :ok <- execute(conn, "BEGIN IMMEDIATE", []),
         result <- delete_scheduled_job_if_idle_in_tx(conn, id),
         :ok <- finish_scheduled_job_delete(conn, result) do
      result
    else
      {:error, :busy} -> {:error, :busy}
      {:error, reason} -> rollback_scheduled_job_delete(conn, reason)
    end
  end

  defp delete_scheduled_job_if_idle_in_tx(conn, id) do
    with {:ok, _job} <- fetch_scheduled_job(conn, id),
         :ok <- ensure_job_idle_for_delete(conn, id) do
      delete_scheduled_job_row(conn, id)
    end
  end

  defp ensure_job_idle_for_delete(conn, id) do
    case ensure_no_active_job_run(conn, id) do
      :ok -> :ok
      {:error, :already_running} -> {:error, :job_running}
      {:error, reason} -> {:error, reason}
    end
  end

  defp finish_scheduled_job_delete(conn, :ok) do
    execute(conn, "COMMIT", [])
  end

  defp finish_scheduled_job_delete(_conn, {:error, reason}), do: {:error, reason}

  defp rollback_scheduled_job_delete(conn, reason) do
    _rollback_result = execute(conn, "ROLLBACK", [])
    {:error, reason}
  end

  defp upsert_scheduled_job_row(conn, attrs) do
    job = normalize_scheduled_job_attrs(attrs)

    with :ok <-
           execute(
             conn,
             """
             INSERT INTO scheduled_jobs (
               id,
               name,
               description,
               schedule_kind,
               schedule_expr,
               timezone,
               next_run_at,
               task_prompt,
               skill_name,
               session_mode,
               provider,
               model,
               max_iterations,
               timeout_seconds,
               inactivity_timeout_seconds,
               capability_policy_json,
               allowed_tools_json,
               memory_source_id,
               memory_read_scopes_json,
               memory_write_scope,
               main_visible,
               delivery_mode,
               delivery_target_json,
               silent_marker,
               enabled,
               state,
               last_run_at,
               last_status,
               last_error,
               created_by_agent_id,
               created_by_session_id,
               expires_at,
               created_by_channel,
               created_by_trust,
               created_at,
               updated_at
             )
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
             ON CONFLICT(id)
             DO UPDATE SET
               name = excluded.name,
               description = excluded.description,
               schedule_kind = excluded.schedule_kind,
               schedule_expr = excluded.schedule_expr,
               timezone = excluded.timezone,
               next_run_at = excluded.next_run_at,
               task_prompt = excluded.task_prompt,
               skill_name = excluded.skill_name,
               session_mode = excluded.session_mode,
               provider = excluded.provider,
               model = excluded.model,
               max_iterations = excluded.max_iterations,
               timeout_seconds = excluded.timeout_seconds,
               inactivity_timeout_seconds = excluded.inactivity_timeout_seconds,
               capability_policy_json = excluded.capability_policy_json,
               allowed_tools_json = excluded.allowed_tools_json,
               memory_source_id = excluded.memory_source_id,
               memory_read_scopes_json = excluded.memory_read_scopes_json,
               memory_write_scope = excluded.memory_write_scope,
               main_visible = excluded.main_visible,
               delivery_mode = excluded.delivery_mode,
               delivery_target_json = excluded.delivery_target_json,
               silent_marker = excluded.silent_marker,
               enabled = excluded.enabled,
               state = excluded.state,
               last_run_at = excluded.last_run_at,
               last_status = excluded.last_status,
               last_error = excluded.last_error,
               created_by_agent_id = excluded.created_by_agent_id,
               created_by_session_id = excluded.created_by_session_id,
               expires_at = excluded.expires_at,
               created_by_channel = excluded.created_by_channel,
               created_by_trust = excluded.created_by_trust,
               updated_at = excluded.updated_at
             """,
             scheduled_job_upsert_params(job)
           ),
         {:ok, row} <- fetch_scheduled_job(conn, job.id) do
      {:ok, row}
    end
  end

  defp fetch_scheduled_job(conn, id) do
    with {:ok, rows} <-
           query_all(
             conn,
             "SELECT #{@scheduled_job_column_list} FROM scheduled_jobs WHERE id = ? LIMIT 1",
             [id]
           ) do
      case rows do
        [row] -> {:ok, scheduled_job_row(row)}
        [] -> {:error, :not_found}
      end
    end
  end

  # An owner write, and what it supersedes: a write that moves the job's
  # definition closes its waiting heal proposal in the same transaction (M106
  # §5.7), since that proposal was drawn for the version the write replaced;
  # and every write marks the job's diagnosing heal written-under (JOB-12).
  defp update_scheduled_job_fields_row(conn, id, assignments) do
    result =
      CuesSql.with_immediate_transaction(conn, fn ->
        with {:ok, before} <- fetch_scheduled_job(conn, id),
             :ok <- write_scheduled_job_fields(conn, id, assignments),
             {:ok, job} <- fetch_scheduled_job(conn, id),
             {:ok, superseded} <- supersede_moved(conn, before, job),
             :ok <- JobHealsSql.mark_written_under(conn, id, job.updated_at) do
          {:ok, {job, superseded}}
        end
      end)

    with {:ok, {job, superseded}} <- result, do: {:ok, job, superseded}
  end

  # A watcher's follow-up is a job: an edit that changes what its Always allow
  # is bound to clears that approval in the same transaction
  # (M60_WATCHER_CODING_RUNS.md §5), whichever path changed the job.
  # The owner's pause, resume and edits each leave the job with no retry (M106
  # §5.3), in their own transaction, so an old retry never fires after one.
  defp write_scheduled_job_fields(conn, id, assignments) do
    {columns, values} = Enum.unzip(assignments)
    set_sql = Enum.map_join(columns, ", ", &"#{&1} = ?")
    update = "UPDATE scheduled_jobs SET #{set_sql} WHERE id = ?"

    with :ok <- execute(conn, update, values ++ [id]),
         :ok <- CuesFollowUpAllowSql.clear_stale_approval(conn, {:follow_up_job, id}) do
      JobRetriesSql.delete(conn, id)
    end
  end

  defp supersede_moved(conn, before, job) do
    if HealDecision.job_version(before) == HealDecision.job_version(job),
      do: {:ok, []},
      else: JobHealsSql.supersede_proposals(conn, job.id, job.updated_at)
  end

  # A job write that belongs to a heal (`heal_job_write/5`): the caller's
  # right and the job read in this transaction; the job written only while it
  # is the version the write was drawn for, then the heal written, so a
  # failure of either (a lease lost, a constraint) rolls both back.
  defp heal_job_write_tx(conn, heal_id, job_id, assignments, claim) do
    CuesSql.with_immediate_transaction(conn, fn ->
      with {:ok, heal, version} <- JobHealsSql.claimant(conn, heal_id, job_id, claim),
           {:ok, job} <- fetch_scheduled_job(conn, job_id) do
        heal_job_write_fenced(conn, {heal, version}, job, assignments, claim)
      end
    end)
  end

  # Two guards, neither redundant. The mark sees every owner write since the
  # heal run's claim when it happens, a write that left the definition's value
  # as the run read it included (a pause then a resume, an edit and back:
  # JOB-12), which a compare by value cannot see. The digest compare sees
  # what no mark can: a proposal answered after its heal run (a waiting heal
  # holds no claim to mark, and its other guard is the supersede in the
  # owner's write), and any change to the job made outside the owner-write
  # path (a Scheduler's own write of `enabled?`).
  defp heal_job_write_fenced(conn, {heal, version}, job, assignments, claim) do
    if written_under?(heal, claim) or HealDecision.job_version(job) != version,
      do: JobHealsSql.moved_on(conn, heal, claim),
      else: heal_job_write_in_tx(conn, heal.id, job.id, assignments, claim)
  end

  defp written_under?(%{owner_wrote_at: %DateTime{}}, {:heal_run, _token, _record, _now}),
    do: true

  defp written_under?(_heal, _claim), do: false

  defp heal_job_write_in_tx(conn, heal_id, job_id, assignments, claim) do
    with :ok <- write_scheduled_job_fields(conn, job_id, assignments),
         {:ok, heal} <- JobHealsSql.claim_written(conn, heal_id, claim),
         {:ok, job} <- fetch_scheduled_job(conn, job_id) do
      {:ok, {:written, job, heal}}
    end
  end

  # The Scheduler's own writes of a job (`advance_stale_scheduled_job/4`,
  # `expire_scheduled_job/3`, `disable_scheduled_job/4`): each one UPDATE of
  # the columns it moves, guarded on what the due scan read, and so one
  # statement with no transaction around it. `RETURNING *` reads the row as
  # written in that statement; no row returned is a write that landed first.
  # None goes through `write_scheduled_job_fields/3`: an owner's write clears
  # the job's retry and a stale follow-up approval, and these leave both.
  defp advance_stale_scheduled_job_row(conn, id, stale_at, next_run_at, now) do
    guarded_scheduled_job_write(
      conn,
      """
      UPDATE scheduled_jobs
      SET next_run_at = ?, updated_at = ?
      WHERE id = ? AND enabled = 1 AND state = 'scheduled' AND next_run_at = ?
      RETURNING *
      """,
      [timestamp_string(next_run_at), timestamp_string(now), id, timestamp_string(stale_at)]
    )
  end

  # The expiry compares instants (`julianday`), as the Scheduler's own check
  # does: a stored `expires_at` and `now` can differ in their fraction digits,
  # and as text "…:00Z" sorts after "…:00.5Z".
  defp expire_scheduled_job_row(conn, id, now) do
    stamp = timestamp_string(now)

    guarded_scheduled_job_write(
      conn,
      """
      UPDATE scheduled_jobs
      SET enabled = 0, state = 'completed', next_run_at = NULL, last_status = 'expired',
          last_error = NULL, updated_at = ?
      WHERE id = ? AND enabled = 1 AND state = 'scheduled'
        AND expires_at IS NOT NULL AND julianday(expires_at) <= julianday(?)
      RETURNING *
      """,
      [stamp, id, stamp]
    )
  end

  defp disable_scheduled_job_row(conn, id, {schedule_expr, timezone}, last_error, now) do
    guarded_scheduled_job_write(
      conn,
      """
      UPDATE scheduled_jobs
      SET state = 'disabled', enabled = 0, last_error = ?, updated_at = ?
      WHERE id = ? AND enabled = 1 AND state = 'scheduled'
        AND schedule_expr = ? AND timezone = ?
      RETURNING *
      """,
      [last_error, timestamp_string(now), id, schedule_expr, timezone]
    )
  end

  defp guarded_scheduled_job_write(conn, update, params) do
    case query_all(conn, update, params) do
      {:ok, [row]} -> {:ok, scheduled_job_row(row)}
      {:ok, []} -> {:ok, :unchanged}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_scheduled_jobs(conn, selector) do
    {where_sql, params} = scheduled_job_where_clause(selector)

    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@scheduled_job_column_list}
             FROM scheduled_jobs
             WHERE #{where_sql}
             ORDER BY created_at DESC, id ASC
             """,
             params
           ) do
      {:ok, Enum.map(rows, &scheduled_job_row/1)}
    end
  end

  defp delete_scheduled_job_row(conn, id) do
    execute(conn, "DELETE FROM scheduled_jobs WHERE id = ?", [id])
  end

  defp upsert_job_run_row(conn, attrs) do
    run = normalize_job_run_attrs(attrs)

    with :ok <-
           execute(
             conn,
             """
             INSERT INTO job_runs (
               id,
               job_id,
               session_id,
               trigger,
               status,
               claimed_at,
               started_at,
               completed_at,
               prompt_snapshot,
               job_config_snapshot_json,
               capability_policy_snapshot_json,
               output_ref,
               final_response,
               error,
               delivery_status,
               delivery_error,
               iterations,
               token_usage_json,
               latency_json,
               created_at,
               updated_at,
               tool_failures,
               tools_started_at,
               cue_delivery_id
             )
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
             ON CONFLICT(id)
             DO UPDATE SET
               job_id = excluded.job_id,
               session_id = excluded.session_id,
               trigger = excluded.trigger,
               status = excluded.status,
               claimed_at = excluded.claimed_at,
               started_at = excluded.started_at,
               completed_at = excluded.completed_at,
               prompt_snapshot = excluded.prompt_snapshot,
               job_config_snapshot_json = excluded.job_config_snapshot_json,
               capability_policy_snapshot_json = excluded.capability_policy_snapshot_json,
               output_ref = excluded.output_ref,
               final_response = excluded.final_response,
               error = excluded.error,
               delivery_status = excluded.delivery_status,
               delivery_error = excluded.delivery_error,
               iterations = excluded.iterations,
               token_usage_json = excluded.token_usage_json,
               latency_json = excluded.latency_json,
               updated_at = excluded.updated_at,
               tool_failures = excluded.tool_failures,
               tools_started_at = coalesce(job_runs.tools_started_at, excluded.tools_started_at),
               cue_delivery_id = coalesce(job_runs.cue_delivery_id, excluded.cue_delivery_id)
             """,
             job_run_upsert_params(run)
           ),
         :ok <- upsert_job_run_facts(conn, run),
         {:ok, row} <- fetch_job_run(conn, run.id) do
      {:ok, row}
    end
  end

  # A run's facts (M106 §5.1, §6) are written with its row, in the caller's
  # transaction, and once: a stored kind, timeline or tally is never replaced
  # or cleared by a later whole-row write. A run with none writes no row.
  defp upsert_job_run_facts(_conn, %{failure_kind: nil, tool_timeline: nil, tool_tally: nil}),
    do: :ok

  defp upsert_job_run_facts(conn, run) do
    execute(
      conn,
      """
      INSERT INTO job_run_facts (run_id, failure_kind, tool_timeline_json, tool_tally_json)
      VALUES (?, ?, ?, ?)
      ON CONFLICT(run_id)
      DO UPDATE SET
        failure_kind = coalesce(job_run_facts.failure_kind, excluded.failure_kind),
        tool_timeline_json = coalesce(job_run_facts.tool_timeline_json, excluded.tool_timeline_json),
        tool_tally_json = coalesce(job_run_facts.tool_tally_json, excluded.tool_tally_json)
      """,
      [
        run.id,
        run.failure_kind,
        encode_metadata(run.tool_timeline),
        encode_metadata(run.tool_tally)
      ]
    )
  end

  # A bare run write and its facts in one transaction, as a settle writes
  # them. A BEGIN that fails (`:busy`) never opened the transaction, so it
  # returns as is; every failure inside it rolls both writes back.
  defp upsert_job_run_tx(conn, attrs) do
    with :ok <- execute(conn, "BEGIN IMMEDIATE", []) do
      conn
      |> upsert_job_run_row(attrs)
      |> finish_job_settle(conn)
    end
  end

  defp fetch_job_run(conn, id) do
    with {:ok, rows} <- query_all(conn, "#{@job_run_select} WHERE r.id = ? LIMIT 1", [id]) do
      case rows do
        [row] -> {:ok, job_run_row(row)}
        [] -> {:error, :not_found}
      end
    end
  end

  defp fetch_job_runs(conn, selector, limit) do
    {where_sql, params} = job_run_where_clause(selector)

    with {:ok, rows} <-
           query_all(
             conn,
             """
             #{@job_run_select}
             WHERE #{where_sql}
             ORDER BY r.created_at DESC, r.id ASC
             LIMIT ?
             """,
             params ++ [limit]
           ) do
      {:ok, Enum.map(rows, &job_run_row/1)}
    end
  end

  # Oldest first within each group: the longest-abandoned run is the one
  # blocking its job, so a backlog larger than the caller's bound drains in the
  # order it wedged, active rows ahead of pending deliveries.
  defp fetch_unsettled_job_runs(conn, limit) do
    with {:ok, rows} <- query_all(conn, @unsettled_job_runs_sql, [limit, limit, limit]) do
      {:ok, Enum.map(rows, &job_run_row/1)}
    end
  end

  # Machine admission has already committed. Only the home can claim the
  # originating continuation and expose the new run to delivery.
  defp admit_harness_run_tx(conn, attrs, executor_id) do
    run = normalize_harness_run_attrs(attrs)

    StoreSql.in_transaction(conn, fn ->
      admit_harness_run_in_tx(conn, run, executor_id)
    end)
  end

  defp admit_harness_run_in_tx(conn, run, executor_id) do
    with :ok <- CodingSql.project_run(conn, run.id, executor_id, run.status),
         :ok <- ensure_sole_continuation(conn, run),
         {:ok, row} <- insert_harness_run_row(conn, run),
         :ok <- insert_harness_run_continuation(conn, run) do
      {:ok, row}
    end
  end

  defp ensure_sole_continuation(conn, %{sole_continuation: true, continued_from_run_id: parent})
       when is_binary(parent) do
    case fetch_harness_run_children(conn, parent) do
      {:ok, []} -> :ok
      {:ok, [_child | _rest]} -> {:error, {:already_continued, parent}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp ensure_sole_continuation(_conn, _run), do: :ok

  defp insert_harness_run_continuation(conn, %{continued_from_run_id: parent, id: id})
       when is_binary(parent) do
    execute(
      conn,
      "INSERT INTO harness_run_continuations (run_id, continued_from_run_id) VALUES (?, ?)",
      [id, parent]
    )
  end

  defp insert_harness_run_continuation(_conn, _run), do: :ok

  defp fetch_harness_run_children(conn, parent) do
    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT run_id FROM harness_run_continuations
             WHERE continued_from_run_id = ?
             ORDER BY run_id ASC
             """,
             [parent]
           ) do
      {:ok, Enum.map(rows, fn [run_id] -> run_id end)}
    end
  end

  defp insert_harness_run_row(conn, run) do
    with :ok <-
           execute(
             conn,
             """
             INSERT INTO harness_runs (
               id,
               vendor,
               rail,
               status,
               reason,
               cwd,
               worktree_root,
               lock_roots_json,
               artifacts_dir,
               resumable,
               vendor_session_id,
               exit_code,
               framing_errors,
               artifact_truncated,
               usage_json,
               diagnostics_tail,
               origin_kind,
               origin_session_id,
               parent_job_id,
               delivery_mode,
               platform,
               destination,
               thread,
               send_opts_json,
               delivery_status,
               delivery_attempts,
               next_delivery_at,
               last_delivery_error,
               created_at,
               started_at,
               first_event_at,
               last_event_at,
               completed_at,
               delivered_at,
               continuation_depth,
               client_origin_json,
               vendor_config_json
             )
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
             """,
             harness_run_insert_params(run)
           ),
         {:ok, row} <- fetch_harness_run(conn, run.id) do
      {:ok, row}
    end
  end

  defp project_terminal_run(conn, id, status, fields) do
    StoreSql.in_transaction(conn, fn ->
      with {:ok, row} <- terminalize_harness_run_row(conn, id, status, fields),
           :ok <- execute(conn, "UPDATE coding_routes SET state=? WHERE run_id=?", [status, id]) do
        {:ok, row}
      end
    end)
  end

  # Terminal transition: a single guarded UPDATE (`WHERE status IN active`) so a
  # re-terminalize touches zero rows. `Sqlite3.changes/1` after the UPDATE tells
  # a real transition (1) from a rejected one (0), which is then classified as
  # `:not_found` vs `:already_terminal`.
  defp terminalize_harness_run_row(conn, id, status, fields) do
    # `status` is written here and nowhere else (it is not in the generic
    # updatable-column allowlist). Prepend it to the set clause so the terminal
    # transition is the single status writer; `completed_at` defaults to now.
    set_fields = Map.put_new(fields, :completed_at, DateTime.utc_now())
    {set_sql, params} = harness_run_set_clause(set_fields)

    with :ok <-
           execute(
             conn,
             "UPDATE harness_runs SET status = ?, #{set_sql} " <>
               "WHERE id = ? AND status IN (#{@harness_active_status_sql})",
             [status | params] ++ [id]
           ) do
      interpret_harness_terminalize(conn, id)
    end
  end

  defp interpret_harness_terminalize(conn, id) do
    case Sqlite3.changes(conn) do
      {:ok, 1} -> fetch_harness_run(conn, id)
      {:ok, 0} -> harness_terminalize_rejection(conn, id)
      {:error, reason} -> {:error, reason}
    end
  end

  defp harness_terminalize_rejection(conn, id) do
    case fetch_harness_run(conn, id) do
      {:ok, _row} -> {:error, :already_terminal}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  # `status` transitions only through `terminalize_harness_run_row/4` (the single
  # guarded writer). The generic update path must never carry `:status`, or a
  # terminal row could be silently resurrected to an active status — re-acquiring
  # a phantom workspace lock and capacity outside admission.
  defp update_harness_run_row(_conn, _id, %{status: _status}) do
    {:error, :status_not_updatable}
  end

  defp update_harness_run_row(conn, id, fields) do
    {set_sql, params} = harness_run_set_clause(fields)

    with :ok <-
           execute(conn, "UPDATE harness_runs SET #{set_sql} WHERE id = ?", params ++ [id]) do
      fetch_harness_run(conn, id)
    end
  end

  # `starting` → `running` on first event: a single guarded UPDATE so a terminal
  # or already-`running` row is never resurrected to an active status out of band.
  # `status` is written only here and in `terminalize_harness_run_row/4` (the
  # generic update path rejects it). The row is fetched regardless of whether the
  # guard matched, so a no-op flip returns the current row rather than an error.
  defp mark_harness_run_running_row(conn, id) do
    with :ok <-
           execute(
             conn,
             "UPDATE harness_runs SET status = 'running' WHERE id = ? AND status = 'starting'",
             [id]
           ) do
      fetch_harness_run(conn, id)
    end
  end

  defp fetch_harness_run(conn, id) do
    with {:ok, rows} <-
           query_all(
             conn,
             "SELECT #{@harness_run_column_list} FROM harness_runs WHERE id = ? LIMIT 1",
             [id]
           ) do
      case rows do
        [row] -> {:ok, harness_run_row(row)}
        [] -> {:error, :not_found}
      end
    end
  end

  defp fetch_harness_runs(conn, selector, limit) do
    {where_sql, params} = harness_run_where_clause(selector)

    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@harness_run_column_list}
             FROM harness_runs
             WHERE #{where_sql}
             ORDER BY created_at DESC, id ASC
             LIMIT ?
             """,
             params ++ [limit]
           ) do
      {:ok, Enum.map(rows, &harness_run_row/1)}
    end
  end

  defp fetch_active_harness_runs(conn) do
    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@harness_run_column_list}
             FROM harness_runs
             WHERE status IN (#{@harness_active_status_sql})
             ORDER BY created_at ASC, id ASC
             """,
             []
           ) do
      {:ok, Enum.map(rows, &harness_run_row/1)}
    end
  end

  defp fetch_pending_harness_deliveries(conn, now) do
    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@harness_run_column_list}
             FROM harness_runs
             WHERE delivery_status = 'pending'
               AND status NOT IN (#{@harness_active_status_sql})
               AND (next_delivery_at IS NULL OR next_delivery_at <= ?)
             ORDER BY created_at ASC, id ASC
             """,
             [timestamp_string(now)]
           ) do
      {:ok, Enum.map(rows, &harness_run_row/1)}
    end
  end

  defp fetch_unresolved_harness_vendor_config(conn) do
    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@harness_run_column_list}
             FROM harness_runs
             WHERE vendor_config_changes_json IS NOT NULL
               AND vendor_config_cleared_at IS NULL
             ORDER BY created_at ASC, id ASC
             """,
             []
           ) do
      {:ok, Enum.map(rows, &harness_run_row/1)}
    end
  end

  defp upsert_memory_source_row(conn, attrs) do
    source = normalize_memory_source_attrs(attrs)

    with :ok <-
           execute(
             conn,
             """
             INSERT INTO memory_sources (
               id,
               source_type,
               name,
               description,
               owner_agent_id,
               visibility,
               schedule_summary,
               status,
               last_run_at,
               last_status,
               memory_scope,
               output_scope,
               metadata_json,
               created_at,
               updated_at
             )
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
             ON CONFLICT(id)
             DO UPDATE SET
               source_type = excluded.source_type,
               name = excluded.name,
               description = excluded.description,
               owner_agent_id = excluded.owner_agent_id,
               visibility = excluded.visibility,
               schedule_summary = excluded.schedule_summary,
               status = excluded.status,
               last_run_at = excluded.last_run_at,
               last_status = excluded.last_status,
               memory_scope = excluded.memory_scope,
               output_scope = excluded.output_scope,
               metadata_json = excluded.metadata_json,
               updated_at = excluded.updated_at
             """,
             memory_source_upsert_params(source)
           ),
         {:ok, row} <- fetch_memory_source(conn, source.id) do
      {:ok, row}
    end
  end

  defp fetch_memory_source(conn, id) do
    with {:ok, rows} <-
           query_all(
             conn,
             "SELECT #{@memory_source_column_list} FROM memory_sources WHERE id = ? LIMIT 1",
             [id]
           ) do
      case rows do
        [row] -> {:ok, memory_source_row(row)}
        [] -> {:error, :not_found}
      end
    end
  end

  defp fetch_memory_sources(conn, selector) do
    {where_sql, params} = memory_source_where_clause(selector)

    with {:ok, rows} <-
           query_all(
             conn,
             """
             SELECT #{@memory_source_column_list}
             FROM memory_sources
             WHERE #{where_sql}
             ORDER BY source_type ASC, name ASC, id ASC
             """,
             params
           ) do
      {:ok, Enum.map(rows, &memory_source_row/1)}
    end
  end

  defp query_all(conn, sql, params) do
    with_statement(conn, sql, fn stmt ->
      with :ok <- bind(stmt, params),
           {:ok, rows} <- Sqlite3.fetch_all(conn, stmt) do
        {:ok, rows}
      end
    end)
  end

  defp execute(conn, sql, params) do
    with_statement(conn, sql, fn stmt ->
      with :ok <- bind(stmt, params),
           result <- Sqlite3.step(conn, stmt) do
        step_result(result)
      end
    end)
  end

  defp bind(_stmt, []), do: :ok
  defp bind(stmt, params), do: Sqlite3.bind(stmt, params)

  defp step_result(:done), do: :ok
  defp step_result(:busy), do: {:error, :busy}
  defp step_result({:row, _row}), do: :ok
  defp step_result({:error, reason}), do: {:error, reason}

  defp with_statement(conn, sql, fun) do
    case Sqlite3.prepare(conn, sql) do
      {:ok, stmt} ->
        result = fun.(stmt)

        case Sqlite3.release(conn, stmt) do
          :ok -> result
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp normalize_message_attrs(attrs) do
    %{
      agent_id: fetch_string!(attrs, :agent_id),
      owner_id: fetch_string!(attrs, :owner_id),
      channel: fetch_string!(attrs, :channel),
      chat_id: fetch_string!(attrs, :chat_id),
      thread_scope: Scope.normalize_thread_scope(Map.fetch!(attrs, :thread_scope)),
      sender: fetch_string!(attrs, :sender),
      role: fetch_string!(attrs, :role),
      kind: fetch_string!(attrs, :kind),
      content: fetch_string!(attrs, :content),
      metadata: Map.get(attrs, :metadata),
      created_at: timestamp_string(Map.get(attrs, :created_at, DateTime.utc_now()))
    }
  end

  defp normalize_memory_attrs(attrs) do
    %{
      agent_id: fetch_string!(attrs, :agent_id),
      owner_id: fetch_string!(attrs, :owner_id),
      scope_type: fetch_string!(attrs, :scope_type),
      scope_id: fetch_string!(attrs, :scope_id),
      category: fetch_string!(attrs, :category),
      key: fetch_string!(attrs, :key),
      value: fetch_string!(attrs, :value),
      confidence: Map.get(attrs, :confidence, 1.0),
      promote_target: Map.get(attrs, :promote_target, "none"),
      source_message_id: Map.get(attrs, :source_message_id),
      source_id: optional_string!(attrs, :source_id),
      source_type: optional_string!(attrs, :source_type),
      source_name: optional_string!(attrs, :source_name),
      source_description: optional_string!(attrs, :source_description),
      session_id: optional_string!(attrs, :session_id),
      run_id: optional_string!(attrs, :run_id),
      created_at: timestamp_string(Map.get(attrs, :created_at, DateTime.utc_now())),
      updated_at: timestamp_string(Map.get(attrs, :updated_at, DateTime.utc_now()))
    }
  end

  defp normalize_resource_attrs(attrs) do
    %{
      agent_id: fetch_string!(attrs, :agent_id),
      resource_type: fetch_string!(attrs, :resource_type),
      scope_id: fetch_string!(attrs, :scope_id),
      resource_path: optional_string!(attrs, :resource_path),
      current_revision: fetch_non_negative_integer!(attrs, :current_revision),
      updated_at: timestamp_string(Map.get(attrs, :updated_at, DateTime.utc_now()))
    }
  end

  defp normalize_resource_selector(selector) do
    %{
      agent_id: fetch_string!(selector, :agent_id),
      resource_type: fetch_string!(selector, :resource_type),
      scope_id: fetch_string!(selector, :scope_id)
    }
  end

  defp normalize_resource_list_selector(selector) do
    selector
    |> Map.take([:agent_id])
    |> Enum.into(%{}, fn {key, value} -> {key, fetch_string_value!(key, value)} end)
  end

  defp normalize_revision_attrs(attrs) do
    %{
      agent_id: fetch_string!(attrs, :agent_id),
      resource_type: fetch_string!(attrs, :resource_type),
      scope_id: fetch_string!(attrs, :scope_id),
      revision: fetch_positive_integer!(attrs, :revision),
      parent_revision: optional_positive_integer!(attrs, :parent_revision),
      content_hash: fetch_string!(attrs, :content_hash),
      content: fetch_string!(attrs, :content),
      byte_size: fetch_non_negative_integer!(attrs, :byte_size),
      mutation_source: fetch_string!(attrs, :mutation_source),
      provenance: Map.get(attrs, :provenance),
      created_at: timestamp_string(Map.get(attrs, :created_at, DateTime.utc_now()))
    }
  end

  defp normalize_scheduled_job_attrs(attrs) do
    %{
      id: fetch_string!(attrs, :id),
      name: fetch_string!(attrs, :name),
      description: optional_string!(attrs, :description),
      schedule_kind: fetch_string!(attrs, :schedule_kind),
      schedule_expr: fetch_string!(attrs, :schedule_expr),
      timezone: fetch_string!(attrs, :timezone),
      next_run_at: optional_timestamp_string(Map.get(attrs, :next_run_at)),
      task_prompt: fetch_string!(attrs, :task_prompt),
      skill_name: optional_string!(attrs, :skill_name),
      session_mode: string_with_default!(attrs, :session_mode, "isolated"),
      provider: optional_string!(attrs, :provider),
      model: optional_string!(attrs, :model),
      max_iterations:
        positive_integer_with_default!(
          attrs,
          :max_iterations,
          IterationLimits.scheduled_job_default()
        ),
      timeout_seconds: optional_positive_integer!(attrs, :timeout_seconds),
      inactivity_timeout_seconds: optional_positive_integer!(attrs, :inactivity_timeout_seconds),
      capability_policy:
        list_of_strings!(Map.get(attrs, :capability_policy, []), :capability_policy),
      allowed_tools: list_of_strings!(Map.get(attrs, :allowed_tools, []), :allowed_tools),
      memory_source_id: fetch_string!(attrs, :memory_source_id),
      memory_read_scopes:
        list_of_strings!(Map.get(attrs, :memory_read_scopes, []), :memory_read_scopes),
      memory_write_scope: optional_string!(attrs, :memory_write_scope),
      main_visible?: bool_with_default!(attrs, :main_visible?, true),
      delivery_mode: string_with_default!(attrs, :delivery_mode, "none"),
      delivery_target: Map.get(attrs, :delivery_target),
      silent_marker: string_with_default!(attrs, :silent_marker, "[SILENT]"),
      enabled?: bool_with_default!(attrs, :enabled?, true),
      state: string_with_default!(attrs, :state, "scheduled"),
      last_run_at: optional_timestamp_string(Map.get(attrs, :last_run_at)),
      last_status: optional_string!(attrs, :last_status),
      last_error: optional_string!(attrs, :last_error),
      created_by_agent_id: string_with_default!(attrs, :created_by_agent_id, "main"),
      created_by_session_id: optional_string!(attrs, :created_by_session_id),
      created_by_channel: optional_string!(attrs, :created_by_channel),
      created_by_trust: fetch_string!(attrs, :created_by_trust),
      expires_at: optional_timestamp_string(Map.get(attrs, :expires_at)),
      created_at: timestamp_string(Map.get(attrs, :created_at, DateTime.utc_now())),
      updated_at: timestamp_string(Map.get(attrs, :updated_at, DateTime.utc_now()))
    }
  end

  defp normalize_job_run_attrs(attrs) do
    %{
      id: fetch_string!(attrs, :id),
      job_id: fetch_string!(attrs, :job_id),
      session_id: fetch_string!(attrs, :session_id),
      trigger: fetch_string!(attrs, :trigger),
      status: fetch_string!(attrs, :status),
      claimed_at: optional_timestamp_string(Map.get(attrs, :claimed_at)),
      started_at: optional_timestamp_string(Map.get(attrs, :started_at)),
      completed_at: optional_timestamp_string(Map.get(attrs, :completed_at)),
      prompt_snapshot: optional_string!(attrs, :prompt_snapshot),
      job_config_snapshot: Map.get(attrs, :job_config_snapshot),
      capability_policy_snapshot: Map.get(attrs, :capability_policy_snapshot),
      output_ref: optional_string!(attrs, :output_ref),
      final_response: optional_string!(attrs, :final_response),
      error: optional_string!(attrs, :error),
      delivery_status: string_with_default!(attrs, :delivery_status, "none"),
      delivery_error: optional_string!(attrs, :delivery_error),
      iterations: optional_non_negative_integer!(attrs, :iterations),
      tool_failures: optional_non_negative_integer!(attrs, :tool_failures),
      token_usage: Map.get(attrs, :token_usage),
      latency: Map.get(attrs, :latency),
      created_at: timestamp_string(Map.get(attrs, :created_at, DateTime.utc_now())),
      updated_at: timestamp_string(Map.get(attrs, :updated_at, DateTime.utc_now())),
      # Write-once (the upsert keeps a stored value): the cue claim sets the
      # delivery, the mandate gate sets the marker in its own Repo call, and a
      # runner's later whole-row write never clears either. A run's failure
      # kind, tool timeline and tool tally go to `job_run_facts`, kept the
      # same way (`upsert_job_run_facts/2`).
      tools_started_at: optional_timestamp_string(Map.get(attrs, :tools_started_at)),
      cue_delivery_id: optional_non_negative_integer!(attrs, :cue_delivery_id),
      failure_kind: optional_string!(attrs, :failure_kind),
      tool_timeline: optional_list!(attrs, :tool_timeline),
      tool_tally: optional_list!(attrs, :tool_tally)
    }
  end

  defp normalize_harness_run_attrs(attrs) do
    %{
      id: fetch_string!(attrs, :id),
      vendor: fetch_string!(attrs, :vendor),
      rail: fetch_string!(attrs, :rail),
      status: fetch_string!(attrs, :status),
      reason: optional_string!(attrs, :reason),
      cwd: fetch_string!(attrs, :cwd),
      worktree_root: fetch_string!(attrs, :worktree_root),
      lock_roots: fetch_lock_roots!(attrs),
      artifacts_dir: fetch_string!(attrs, :artifacts_dir),
      resumable: bool_with_default!(attrs, :resumable, true),
      vendor_session_id: optional_string!(attrs, :vendor_session_id),
      exit_code: optional_non_negative_integer!(attrs, :exit_code),
      framing_errors: non_negative_integer_with_default!(attrs, :framing_errors, 0),
      artifact_truncated: bool_with_default!(attrs, :artifact_truncated, false),
      usage: Map.get(attrs, :usage),
      diagnostics_tail: optional_string!(attrs, :diagnostics_tail),
      origin_kind: fetch_string!(attrs, :origin_kind),
      origin_session_id: fetch_string!(attrs, :origin_session_id),
      continuation_depth: non_negative_integer_with_default!(attrs, :continuation_depth, 0),
      # Not columns: the chain's parent link is written beside the row
      # (`harness_run_continuations`), and `sole_continuation` asks the admit to
      # refuse a second child of that parent.
      continued_from_run_id: optional_string!(attrs, :continued_from_run_id),
      sole_continuation: bool_with_default!(attrs, :sole_continuation, false),
      client_origin: Map.get(attrs, :client_origin),
      vendor_config: Map.get(attrs, :vendor_config),
      parent_job_id: optional_string!(attrs, :parent_job_id),
      delivery_mode: fetch_string!(attrs, :delivery_mode),
      platform: optional_string!(attrs, :platform),
      destination: optional_string!(attrs, :destination),
      thread: optional_string!(attrs, :thread),
      send_opts: Map.get(attrs, :send_opts),
      delivery_status: string_with_default!(attrs, :delivery_status, "pending"),
      delivery_attempts: non_negative_integer_with_default!(attrs, :delivery_attempts, 0),
      next_delivery_at: optional_timestamp_string(Map.get(attrs, :next_delivery_at)),
      last_delivery_error: optional_string!(attrs, :last_delivery_error),
      created_at: timestamp_string(Map.get(attrs, :created_at, DateTime.utc_now())),
      started_at: optional_timestamp_string(Map.get(attrs, :started_at)),
      first_event_at: optional_timestamp_string(Map.get(attrs, :first_event_at)),
      last_event_at: optional_timestamp_string(Map.get(attrs, :last_event_at)),
      completed_at: optional_timestamp_string(Map.get(attrs, :completed_at)),
      delivered_at: optional_timestamp_string(Map.get(attrs, :delivered_at))
    }
  end

  defp normalize_memory_source_attrs(attrs) do
    %{
      id: fetch_string!(attrs, :id),
      source_type: fetch_string!(attrs, :source_type),
      name: fetch_string!(attrs, :name),
      description: optional_string!(attrs, :description),
      owner_agent_id: string_with_default!(attrs, :owner_agent_id, "main"),
      visibility: string_with_default!(attrs, :visibility, "main_visible"),
      schedule_summary: optional_string!(attrs, :schedule_summary),
      status: string_with_default!(attrs, :status, "enabled"),
      last_run_at: optional_timestamp_string(Map.get(attrs, :last_run_at)),
      last_status: optional_string!(attrs, :last_status),
      memory_scope: fetch_string!(attrs, :memory_scope),
      output_scope: optional_string!(attrs, :output_scope),
      metadata: Map.get(attrs, :metadata),
      created_at: timestamp_string(Map.get(attrs, :created_at, DateTime.utc_now())),
      updated_at: timestamp_string(Map.get(attrs, :updated_at, DateTime.utc_now()))
    }
  end

  defp normalize_commit_revision_attrs(attrs) do
    attrs
    |> Map.put(:revision, 1)
    |> Map.put(:parent_revision, nil)
    |> normalize_revision_attrs()
    |> Map.put(:resource_path, optional_string!(attrs, :resource_path))
  end

  defp normalize_revision_selector(selector) do
    selector
    |> normalize_resource_selector()
    |> Map.put(:revision, fetch_positive_integer!(selector, :revision))
  end

  defp normalize_message_selector(selector) do
    %{
      agent_id: fetch_string!(selector, :agent_id),
      owner_id: optional_string!(selector, :owner_id),
      channel: fetch_string!(selector, :channel),
      chat_id: fetch_string!(selector, :chat_id),
      thread_scope: Scope.normalize_thread_scope(Map.fetch!(selector, :thread_scope))
    }
  end

  defp normalize_memory_review_selector(selector) do
    %{
      agent_id: fetch_string!(selector, :agent_id),
      owner_id: fetch_string!(selector, :owner_id),
      channel: fetch_string!(selector, :channel),
      chat_id: fetch_string!(selector, :chat_id),
      thread_scope: Scope.normalize_thread_scope(Map.fetch!(selector, :thread_scope))
    }
  end

  defp normalize_message_search_selector(selector) do
    selector
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Enum.into(%{}, fn
      {:thread_scope, value} -> {:thread_scope, Scope.normalize_thread_scope(value)}
      {key, value} -> {key, fetch_string_value!(key, value)}
    end)
  end

  defp normalize_message_fetch_selector(selector) do
    with {:ok, required} <- required_message_selector(selector) do
      {:ok, Map.merge(required, optional_message_fetch_filters(selector))}
    end
  end

  defp required_message_selector(selector) do
    Enum.reduce_while([:agent_id, :channel, :chat_id, :thread_scope], {:ok, %{}}, fn key,
                                                                                     {:ok, acc} ->
      case Map.fetch(selector, key) do
        {:ok, nil} ->
          {:halt, {:error, {:missing_required_message_selector_key, key}}}

        {:ok, value} ->
          {:cont, {:ok, Map.put(acc, key, normalize_message_selector_value!(key, value))}}

        :error ->
          {:halt, {:error, {:missing_required_message_selector_key, key}}}
      end
    end)
  end

  defp optional_message_fetch_filters(selector) do
    [:owner_id, :sender, :role, :kind]
    |> Enum.reduce(%{}, fn key, acc ->
      case Map.fetch(selector, key) do
        {:ok, nil} -> acc
        {:ok, value} -> Map.put(acc, key, fetch_string_value!(key, value))
        :error -> acc
      end
    end)
  end

  defp normalize_message_selector_value!(:thread_scope, value) do
    Scope.normalize_thread_scope(value)
  end

  defp normalize_message_selector_value!(key, value), do: fetch_string_value!(key, value)

  defp message_insert_params(message) do
    [
      message.agent_id,
      message.owner_id,
      message.channel,
      message.chat_id,
      message.thread_scope,
      message.sender,
      message.role,
      message.kind,
      message.content,
      encode_metadata(message.metadata),
      message.created_at
    ]
  end

  defp memory_insert_params(memory) do
    [
      memory.agent_id,
      memory.owner_id,
      memory.scope_type,
      memory.scope_id,
      memory.category,
      memory.key,
      memory.value,
      memory.confidence,
      memory.promote_target,
      memory.source_message_id,
      memory.source_id,
      memory.source_type,
      memory.source_name,
      memory.source_description,
      memory.session_id,
      memory.run_id,
      memory.created_at,
      memory.updated_at
    ]
  end

  defp resource_upsert_params(resource) do
    [
      resource.agent_id,
      resource.resource_type,
      resource.scope_id,
      resource.resource_path,
      resource.current_revision,
      resource.updated_at
    ]
  end

  defp revision_insert_params(revision) do
    [
      revision.agent_id,
      revision.resource_type,
      revision.scope_id,
      revision.revision,
      revision.parent_revision,
      revision.content_hash,
      revision.content,
      revision.byte_size,
      revision.mutation_source,
      encode_metadata(revision.provenance),
      revision.created_at
    ]
  end

  # The columns an owner write may set in place, each stored as the upsert
  # stores it. Run bookkeeping (last_*) and identity columns are absent on
  # purpose: no owner write may carry them.
  @owner_text_fields [
    :task_prompt,
    :description,
    :skill_name,
    :provider,
    :model,
    :delivery_mode,
    :schedule_kind,
    :schedule_expr,
    :state
  ]

  # Every field an owner write may set: the text fields and those below. A
  # field not listed here is refused before any clause reads it, so a new
  # editable field joins this list (and with it the heal's version of a job,
  # `Jobs.HealDecision.version_fields/0`, which a test holds to it).
  @owner_job_fields @owner_text_fields ++
                      [
                        :enabled?,
                        :next_run_at,
                        :updated_at,
                        :delivery_target,
                        :allowed_tools,
                        :timeout_seconds
                      ]

  @doc """
  The fields an owner's write may set on a scheduled job in place
  (`update_scheduled_job_fields/3`, `heal_job_write/5`), and no other: the list
  a heal's version of a job is held to (`Jobs.HealDecision.version_fields/0`).
  """
  @spec owner_job_fields() :: [atom()]
  def owner_job_fields, do: @owner_job_fields

  defp scheduled_job_field_assignments!(fields) do
    fields
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.map(&owner_field!/1)
    |> Enum.map(&scheduled_job_field_assignment!/1)
  end

  defp owner_field!({key, value} = field) do
    if key in @owner_job_fields,
      do: field,
      else:
        raise(ArgumentError,
          message:
            "not an owner-editable scheduled job field: #{inspect(key)} = #{inspect(value)}"
        )
  end

  defp scheduled_job_field_assignment!({:enabled?, value}) when is_boolean(value),
    do: {"enabled", bool_to_int(value)}

  defp scheduled_job_field_assignment!({:next_run_at, value}),
    do: {"next_run_at", optional_timestamp_string(value)}

  defp scheduled_job_field_assignment!({:updated_at, %DateTime{} = value}),
    do: {"updated_at", timestamp_string(value)}

  defp scheduled_job_field_assignment!({:delivery_target, value})
       when is_map(value) or is_nil(value),
       do: {"delivery_target_json", encode_metadata(value)}

  # A watcher's follow-up changes its tools in place
  # (`Jobs.Registry.update_follow_up_job/3`); no other write sets them. A
  # job's time limit is set in place by that write, by `update_job`'s edit
  # (`Jobs.Registry.update_job/3`), and by a heal's raised limit through it
  # (M106 §5.6).
  defp scheduled_job_field_assignment!({:allowed_tools, [_ | _] = value}),
    do: {"allowed_tools_json", encode_metadata(value)}

  defp scheduled_job_field_assignment!({:timeout_seconds, value})
       when is_integer(value) and value > 0,
       do: {"timeout_seconds", value}

  defp scheduled_job_field_assignment!({key, value})
       when key in @owner_text_fields and (is_binary(value) or is_nil(value)),
       do: {Atom.to_string(key), value}

  defp scheduled_job_field_assignment!({key, value}) do
    raise ArgumentError,
          "not an owner-editable scheduled job field: #{inspect(key)} = #{inspect(value)}"
  end

  defp scheduled_job_upsert_params(job) do
    [
      job.id,
      job.name,
      job.description,
      job.schedule_kind,
      job.schedule_expr,
      job.timezone,
      job.next_run_at,
      job.task_prompt,
      job.skill_name,
      job.session_mode,
      job.provider,
      job.model,
      job.max_iterations,
      job.timeout_seconds,
      job.inactivity_timeout_seconds,
      encode_metadata(job.capability_policy),
      encode_metadata(job.allowed_tools),
      job.memory_source_id,
      encode_metadata(job.memory_read_scopes),
      job.memory_write_scope,
      bool_to_int(job.main_visible?),
      job.delivery_mode,
      encode_metadata(job.delivery_target),
      job.silent_marker,
      bool_to_int(job.enabled?),
      job.state,
      job.last_run_at,
      job.last_status,
      job.last_error,
      job.created_by_agent_id,
      job.created_by_session_id,
      job.expires_at,
      job.created_by_channel,
      job.created_by_trust,
      job.created_at,
      job.updated_at
    ]
  end

  defp job_run_upsert_params(run) do
    [
      run.id,
      run.job_id,
      run.session_id,
      run.trigger,
      run.status,
      run.claimed_at,
      run.started_at,
      run.completed_at,
      run.prompt_snapshot,
      encode_metadata(run.job_config_snapshot),
      encode_metadata(run.capability_policy_snapshot),
      run.output_ref,
      run.final_response,
      run.error,
      run.delivery_status,
      run.delivery_error,
      run.iterations,
      encode_metadata(run.token_usage),
      encode_metadata(run.latency),
      run.created_at,
      run.updated_at,
      run.tool_failures,
      run.tools_started_at,
      run.cue_delivery_id
    ]
  end

  defp harness_run_insert_params(run) do
    [
      run.id,
      run.vendor,
      run.rail,
      run.status,
      run.reason,
      run.cwd,
      run.worktree_root,
      Jason.encode!(run.lock_roots),
      run.artifacts_dir,
      bool_to_int(run.resumable),
      run.vendor_session_id,
      run.exit_code,
      run.framing_errors,
      bool_to_int(run.artifact_truncated),
      encode_metadata(run.usage),
      run.diagnostics_tail,
      run.origin_kind,
      run.origin_session_id,
      run.parent_job_id,
      run.delivery_mode,
      run.platform,
      run.destination,
      run.thread,
      encode_metadata(run.send_opts),
      run.delivery_status,
      run.delivery_attempts,
      run.next_delivery_at,
      run.last_delivery_error,
      run.created_at,
      run.started_at,
      run.first_event_at,
      run.last_event_at,
      run.completed_at,
      run.delivered_at,
      run.continuation_depth,
      encode_metadata(run.client_origin),
      encode_metadata(run.vendor_config)
    ]
  end

  # Dynamic UPDATE set-clause. Column names come only from the allowlisted key
  # classes (never from data), so the interpolated fragment is injection-safe;
  # an unlisted key raises rather than silently dropping.
  defp harness_run_set_clause(fields) do
    {clauses, params} =
      fields
      |> Enum.map(&harness_run_set_entry/1)
      |> Enum.unzip()

    {Enum.join(clauses, ", "), params}
  end

  defp harness_run_set_entry({key, value}) when key in @harness_run_timestamp_cols do
    {"#{key} = ?", optional_timestamp_string(value)}
  end

  defp harness_run_set_entry({key, value}) when key in @harness_run_bool_cols do
    {"#{key} = ?", bool_to_int(value)}
  end

  defp harness_run_set_entry({:usage, value}) do
    {"usage_json = ?", encode_metadata(value)}
  end

  defp harness_run_set_entry({:vendor_config_changes, value}) do
    {"vendor_config_changes_json = ?", encode_metadata(value)}
  end

  defp harness_run_set_entry({key, value}) when key in @harness_run_plain_cols do
    {"#{key} = ?", value}
  end

  defp harness_run_set_entry({key, _value}) do
    raise ArgumentError, "harness_runs column #{inspect(key)} is not updatable"
  end

  defp memory_source_upsert_params(source) do
    [
      source.id,
      source.source_type,
      source.name,
      source.description,
      source.owner_agent_id,
      source.visibility,
      source.schedule_summary,
      source.status,
      source.last_run_at,
      source.last_status,
      source.memory_scope,
      source.output_scope,
      encode_metadata(source.metadata),
      source.created_at,
      source.updated_at
    ]
  end

  defp memory_lookup(memory) do
    %{
      agent_id: memory.agent_id,
      owner_id: memory.owner_id,
      scope_type: memory.scope_type,
      scope_id: memory.scope_id,
      key: memory.key
    }
  end

  defp resource_selector(resource) do
    %{
      agent_id: resource.agent_id,
      resource_type: resource.resource_type,
      scope_id: resource.scope_id
    }
  end

  defp resource_list_query(%{agent_id: agent_id}) do
    {
      """
      SELECT #{@resource_column_list}
      FROM resources
      WHERE agent_id = ?
      ORDER BY resource_type ASC, scope_id ASC
      """,
      [agent_id]
    }
  end

  defp resource_list_query(%{}) do
    {
      """
      SELECT #{@resource_column_list}
      FROM resources
      ORDER BY agent_id ASC, resource_type ASC, scope_id ASC
      """,
      []
    }
  end

  defp scheduled_job_where_clause(selector) do
    selector
    |> Enum.filter(fn {_key, value} -> not is_nil(value) end)
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.map_reduce([], fn
      {:enabled?, value}, params ->
        {"enabled = ?", params ++ [bool_to_int(value)]}

      {key, value}, params ->
        {"#{scheduled_job_column_name(key)} = ?", params ++ [value]}
    end)
    |> join_where_clause()
  end

  # Named on the run row (`r`, `@job_run_select`), never on its facts.
  defp job_run_where_clause(selector) do
    selector
    |> Enum.filter(fn {_key, value} -> not is_nil(value) end)
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.map_reduce([], fn {key, value}, params ->
      {"r.#{job_run_column_name(key)} = ?", params ++ [value]}
    end)
    |> join_where_clause()
  end

  defp harness_run_where_clause(selector) do
    selector
    |> Enum.filter(fn {_key, value} -> not is_nil(value) end)
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.map_reduce([], fn {key, value}, params ->
      {"#{harness_run_column_name(key)} = ?", params ++ [value]}
    end)
    |> join_where_clause()
  end

  defp memory_source_where_clause(selector) do
    selector
    |> Enum.filter(fn {_key, value} -> not is_nil(value) end)
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.map_reduce([], fn {key, value}, params ->
      {"#{memory_source_column_name(key)} = ?", params ++ [value]}
    end)
    |> join_where_clause()
  end

  defp revision_attrs_for_commit(revision, current) do
    revision
    |> Map.put(:revision, current.current_revision + 1)
    |> Map.put(:parent_revision, parent_revision(current.current_revision))
  end

  defp resource_attrs_for_commit(revision, inserted) do
    %{
      agent_id: revision.agent_id,
      resource_type: revision.resource_type,
      scope_id: revision.scope_id,
      resource_path: revision.resource_path,
      current_revision: inserted.revision
    }
  end

  defp parent_revision(0), do: nil
  defp parent_revision(revision), do: revision

  defp require_memory_key(selector) do
    case Map.fetch(selector, :key) do
      {:ok, value} when is_binary(value) -> {:ok, selector}
      {:ok, _value} -> {:error, {:invalid_memory_selector_key, :key}}
      :error -> {:error, {:missing_required_memory_selector_key, :key}}
    end
  end

  defp memory_where_clause(selector) do
    selector
    |> Enum.filter(fn {_key, value} -> not is_nil(value) end)
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.map_reduce([], &memory_where_term/2)
    |> join_where_clause()
  end

  defp search_memory_where_clause(selector) do
    selector
    |> Enum.filter(fn {_key, value} -> not is_nil(value) end)
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.map_reduce([], &search_memory_where_term/2)
    |> join_where_clause()
  end

  defp review_conversation_where_clause(selector) do
    selector
    |> Enum.filter(fn {_key, value} -> not is_nil(value) end)
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.map_reduce([], fn
      {:thread_scope, value}, params ->
        {"thread_scope = ?", params ++ [Scope.normalize_thread_scope(value)]}

      {key, value}, params ->
        {"#{message_column_name(key)} = ?", params ++ [fetch_string_value!(key, value)]}
    end)
    |> join_where_clause()
  end

  defp memory_where_term({:archived?, false}, params), do: {"archived_at IS NULL", params}
  defp memory_where_term({:archived?, true}, params), do: {"archived_at IS NOT NULL", params}
  defp memory_where_term({key, value}, params), do: {"#{column_name(key)} = ?", params ++ [value]}

  defp search_memory_where_term({:archived?, false}, params),
    do: {"memories.archived_at IS NULL", params}

  defp search_memory_where_term({:archived?, true}, params),
    do: {"memories.archived_at IS NOT NULL", params}

  # Leaves out one `source_type` (rows without one stay in): the main agent's
  # `all` search leaves out a cue task's notes (M60 §9.10).
  defp search_memory_where_term({:except_source_type, value}, params) when is_binary(value),
    do: {"(memories.source_type IS NULL OR memories.source_type <> ?)", params ++ [value]}

  defp search_memory_where_term({key, value}, params),
    do: {"memories.#{search_memory_column_name(key)} = ?", params ++ [value]}

  defp message_where_clause(selector) do
    selector
    |> normalize_message_search_selector()
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.map_reduce([], fn {key, value}, params ->
      {"messages.#{message_column_name(key)} = ?", params ++ [value]}
    end)
    |> join_where_clause()
  end

  defp message_fetch_where_clause(selector) do
    with {:ok, normalized} <- normalize_message_fetch_selector(selector) do
      clause =
        normalized
        |> Enum.sort_by(fn {key, _value} -> key end)
        |> Enum.map_reduce([], fn {key, value}, params ->
          {"messages.#{message_column_name(key)} = ?", params ++ [value]}
        end)
        |> join_where_clause()

      {:ok, clause}
    end
  end

  defp join_where_clause({[], params}), do: {"1 = 1", params}

  defp join_where_clause({clauses, params}) do
    {Enum.join(clauses, " AND "), params}
  end

  defp column_name(:key), do: "\"key\""
  defp column_name(:id), do: "id"

  defp column_name(key)
       when key in [
              :agent_id,
              :owner_id,
              :scope_type,
              :scope_id,
              :category,
              :source_id,
              :source_type,
              :session_id,
              :run_id,
              :archived_by
            ] do
    Atom.to_string(key)
  end

  defp search_memory_column_name(:key), do: "\"key\""
  defp search_memory_column_name(:id), do: "id"

  defp search_memory_column_name(key)
       when key in [
              :agent_id,
              :owner_id,
              :scope_type,
              :scope_id,
              :category,
              :source_id,
              :source_type,
              :session_id,
              :run_id,
              :archived_by
            ] do
    Atom.to_string(key)
  end

  defp scheduled_job_column_name(key)
       when key in [
              :id,
              :state,
              :schedule_kind,
              :created_by_agent_id,
              :memory_source_id,
              :delivery_mode
            ] do
    Atom.to_string(key)
  end

  defp job_run_column_name(key) when key in [:id, :job_id, :session_id, :trigger, :status] do
    Atom.to_string(key)
  end

  defp harness_run_column_name(key)
       when key in [
              :id,
              :vendor,
              :rail,
              :status,
              :origin_kind,
              :origin_session_id,
              :parent_job_id,
              :delivery_status,
              :task_id
            ] do
    Atom.to_string(key)
  end

  defp memory_source_column_name(key)
       when key in [:id, :source_type, :owner_agent_id, :visibility, :status] do
    Atom.to_string(key)
  end

  defp message_column_name(key)
       when key in [
              :agent_id,
              :owner_id,
              :channel,
              :chat_id,
              :thread_scope,
              :sender,
              :role,
              :kind
            ] do
    Atom.to_string(key)
  end

  defp memory_review_selector_params(selector) do
    [
      selector.agent_id,
      selector.owner_id,
      selector.channel,
      selector.chat_id,
      selector.thread_scope
    ]
  end

  defp empty_review_state do
    %{
      last_reviewed_message_id: nil,
      last_reviewed_at: nil,
      last_review_started_at: nil,
      last_review_completed_at: nil,
      last_review_status: nil,
      last_review_failed_at: nil,
      failure_count: 0
    }
  end

  defp active_review?(row, now, stale_after_ms) do
    started = row.last_review_started_at
    completed = row.last_review_completed_at
    failed = row.last_review_failed_at

    not is_nil(started) and newer_than?(started, completed) and newer_than?(started, failed) and
      DateTime.diff(now, started, :millisecond) < stale_after_ms
  end

  defp newer_than?(_started, nil), do: true
  defp newer_than?(started, other), do: DateTime.compare(started, other) == :gt

  defp upsert_memory_review_started(conn, selector, existing, now) do
    now_string = timestamp_string(now)

    with :ok <-
           execute(
             conn,
             """
             INSERT INTO memory_review_state (
               agent_id,
               owner_id,
               channel,
               chat_id,
               thread_scope,
               last_reviewed_message_id,
               last_reviewed_at,
               last_review_started_at,
               last_review_completed_at,
               last_review_status,
               last_review_failed_at,
               failure_count,
               updated_at
             )
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
             ON CONFLICT(agent_id, owner_id, channel, chat_id, thread_scope)
             DO UPDATE SET
               last_review_started_at = excluded.last_review_started_at,
               updated_at = excluded.updated_at
             """,
             memory_review_selector_params(selector) ++
               [
                 existing.last_reviewed_message_id,
                 optional_timestamp_string(existing.last_reviewed_at),
                 now_string,
                 optional_timestamp_string(existing.last_review_completed_at),
                 existing.last_review_status,
                 optional_timestamp_string(existing.last_review_failed_at),
                 existing.failure_count,
                 now_string
               ]
           ) do
      fetch_memory_review_state(conn, selector)
    end
  end

  defp message_row([
         id,
         agent_id,
         owner_id,
         channel,
         chat_id,
         thread_scope,
         sender,
         role,
         kind,
         content,
         metadata_json,
         created_at
       ]) do
    %{
      id: id,
      agent_id: agent_id,
      owner_id: owner_id,
      channel: channel,
      chat_id: chat_id,
      thread_scope: thread_scope,
      sender: sender,
      role: role,
      kind: kind,
      content: content,
      metadata: decode_metadata(metadata_json),
      created_at: parse_timestamp!(created_at)
    }
  end

  defp memory_row([
         id,
         agent_id,
         owner_id,
         scope_type,
         scope_id,
         category,
         key,
         value,
         confidence,
         promote_target,
         source_message_id,
         created_at,
         updated_at,
         source_id,
         source_type,
         source_name,
         source_description,
         session_id,
         run_id,
         archived_at,
         archived_by,
         archive_reason
       ]) do
    %{
      id: id,
      agent_id: agent_id,
      owner_id: owner_id,
      scope_type: scope_type,
      scope_id: scope_id,
      category: category,
      key: key,
      value: value,
      confidence: confidence * 1.0,
      promote_target: promote_target,
      source_message_id: source_message_id,
      source_id: source_id,
      source_type: source_type,
      source_name: source_name,
      source_description: source_description,
      session_id: session_id,
      run_id: run_id,
      archived_at: parse_optional_timestamp(archived_at),
      archived_by: archived_by,
      archive_reason: archive_reason,
      created_at: parse_timestamp!(created_at),
      updated_at: parse_timestamp!(updated_at)
    }
  end

  defp message_search_row([
         id,
         agent_id,
         owner_id,
         channel,
         chat_id,
         thread_scope,
         sender,
         role,
         kind,
         content,
         metadata_json,
         created_at,
         rank
       ]) do
    message_row([
      id,
      agent_id,
      owner_id,
      channel,
      chat_id,
      thread_scope,
      sender,
      role,
      kind,
      content,
      metadata_json,
      created_at
    ])
    |> Map.put(:rank, rank * 1.0)
  end

  defp memory_search_row([
         id,
         agent_id,
         owner_id,
         scope_type,
         scope_id,
         category,
         key,
         value,
         confidence,
         promote_target,
         source_message_id,
         created_at,
         updated_at,
         source_id,
         source_type,
         source_name,
         source_description,
         session_id,
         run_id,
         archived_at,
         archived_by,
         archive_reason,
         rank
       ]) do
    memory_row([
      id,
      agent_id,
      owner_id,
      scope_type,
      scope_id,
      category,
      key,
      value,
      confidence,
      promote_target,
      source_message_id,
      created_at,
      updated_at,
      source_id,
      source_type,
      source_name,
      source_description,
      session_id,
      run_id,
      archived_at,
      archived_by,
      archive_reason
    ])
    |> Map.put(:rank, rank * 1.0)
  end

  defp review_conversation_row([agent_id, owner_id, channel, chat_id, thread_scope]) do
    %{
      agent_id: agent_id,
      owner_id: owner_id,
      channel: channel,
      chat_id: chat_id,
      thread_scope: thread_scope
    }
  end

  defp memory_review_state_row([
         agent_id,
         owner_id,
         channel,
         chat_id,
         thread_scope,
         last_reviewed_message_id,
         last_reviewed_at,
         last_review_started_at,
         last_review_completed_at,
         last_review_status,
         last_review_failed_at,
         failure_count,
         updated_at
       ]) do
    %{
      agent_id: agent_id,
      owner_id: owner_id,
      channel: channel,
      chat_id: chat_id,
      thread_scope: thread_scope,
      last_reviewed_message_id: last_reviewed_message_id,
      last_reviewed_at: parse_optional_timestamp(last_reviewed_at),
      last_review_started_at: parse_optional_timestamp(last_review_started_at),
      last_review_completed_at: parse_optional_timestamp(last_review_completed_at),
      last_review_status: last_review_status,
      last_review_failed_at: parse_optional_timestamp(last_review_failed_at),
      failure_count: failure_count,
      updated_at: parse_timestamp!(updated_at)
    }
  end

  defp resource_row([
         id,
         agent_id,
         resource_type,
         scope_id,
         resource_path,
         current_revision,
         created_at,
         updated_at
       ]) do
    %{
      id: id,
      agent_id: agent_id,
      resource_type: resource_type,
      scope_id: scope_id,
      resource_path: resource_path,
      current_revision: current_revision,
      created_at: parse_timestamp!(created_at),
      updated_at: parse_timestamp!(updated_at)
    }
  end

  defp resource_revision_row([
         id,
         agent_id,
         resource_type,
         scope_id,
         revision,
         parent_revision,
         content_hash,
         content,
         byte_size,
         mutation_source,
         provenance_json,
         created_at
       ]) do
    %{
      id: id,
      agent_id: agent_id,
      resource_type: resource_type,
      scope_id: scope_id,
      revision: revision,
      parent_revision: parent_revision,
      content_hash: content_hash,
      content: content,
      byte_size: byte_size,
      mutation_source: mutation_source,
      provenance: decode_metadata(provenance_json),
      created_at: parse_timestamp!(created_at)
    }
  end

  defp scheduled_job_row([
         id,
         name,
         description,
         schedule_kind,
         schedule_expr,
         timezone,
         next_run_at,
         task_prompt,
         skill_name,
         session_mode,
         provider,
         model,
         max_iterations,
         timeout_seconds,
         inactivity_timeout_seconds,
         capability_policy_json,
         allowed_tools_json,
         memory_source_id,
         memory_read_scopes_json,
         memory_write_scope,
         main_visible,
         delivery_mode,
         delivery_target_json,
         silent_marker,
         enabled,
         state,
         last_run_at,
         last_status,
         last_error,
         created_by_agent_id,
         created_by_session_id,
         created_at,
         updated_at,
         expires_at,
         created_by_channel,
         created_by_trust
       ]) do
    %{
      id: id,
      name: name,
      description: description,
      schedule_kind: schedule_kind,
      schedule_expr: schedule_expr,
      timezone: timezone,
      next_run_at: parse_optional_timestamp(next_run_at),
      task_prompt: task_prompt,
      skill_name: skill_name,
      session_mode: session_mode,
      provider: provider,
      model: model,
      max_iterations: max_iterations,
      timeout_seconds: timeout_seconds,
      inactivity_timeout_seconds: inactivity_timeout_seconds,
      capability_policy: decode_metadata(capability_policy_json) || [],
      allowed_tools: decode_metadata(allowed_tools_json) || [],
      memory_source_id: memory_source_id,
      memory_read_scopes: decode_metadata(memory_read_scopes_json) || [],
      memory_write_scope: memory_write_scope,
      main_visible?: int_to_bool(main_visible),
      delivery_mode: delivery_mode,
      delivery_target: decode_metadata(delivery_target_json),
      silent_marker: silent_marker,
      enabled?: int_to_bool(enabled),
      state: state,
      last_run_at: parse_optional_timestamp(last_run_at),
      last_status: last_status,
      last_error: last_error,
      created_by_agent_id: created_by_agent_id,
      created_by_session_id: created_by_session_id,
      created_by_channel: created_by_channel,
      created_by_trust: created_by_trust,
      expires_at: parse_optional_timestamp(expires_at),
      created_at: parse_timestamp!(created_at),
      updated_at: parse_timestamp!(updated_at)
    }
  end

  defp job_run_row([
         id,
         job_id,
         session_id,
         trigger,
         status,
         claimed_at,
         started_at,
         completed_at,
         prompt_snapshot,
         job_config_snapshot_json,
         capability_policy_snapshot_json,
         output_ref,
         final_response,
         error,
         delivery_status,
         delivery_error,
         iterations,
         token_usage_json,
         latency_json,
         created_at,
         updated_at,
         tool_failures,
         tools_started_at,
         cue_delivery_id,
         failure_kind,
         tool_timeline_json,
         tool_tally_json
       ]) do
    %{
      id: id,
      job_id: job_id,
      session_id: session_id,
      trigger: trigger,
      tools_started_at: parse_optional_timestamp(tools_started_at),
      cue_delivery_id: cue_delivery_id,
      failure_kind: failure_kind,
      tool_timeline: decode_metadata(tool_timeline_json),
      tool_tally: JobHealsSql.run_tally(id, tool_tally_json),
      status: status,
      claimed_at: parse_optional_timestamp(claimed_at),
      started_at: parse_optional_timestamp(started_at),
      completed_at: parse_optional_timestamp(completed_at),
      prompt_snapshot: prompt_snapshot,
      job_config_snapshot: decode_metadata(job_config_snapshot_json),
      capability_policy_snapshot: decode_metadata(capability_policy_snapshot_json),
      output_ref: output_ref,
      final_response: final_response,
      error: error,
      delivery_status: delivery_status,
      delivery_error: delivery_error,
      iterations: iterations,
      tool_failures: tool_failures,
      token_usage: decode_metadata(token_usage_json),
      latency: decode_metadata(latency_json),
      created_at: parse_timestamp!(created_at),
      updated_at: parse_timestamp!(updated_at)
    }
  end

  defp harness_run_row([
         id,
         vendor,
         rail,
         status,
         reason,
         cwd,
         worktree_root,
         lock_roots_json,
         artifacts_dir,
         resumable,
         vendor_session_id,
         exit_code,
         framing_errors,
         artifact_truncated,
         usage_json,
         diagnostics_tail,
         origin_kind,
         origin_session_id,
         parent_job_id,
         delivery_mode,
         platform,
         destination,
         thread,
         send_opts_json,
         delivery_status,
         delivery_attempts,
         next_delivery_at,
         last_delivery_error,
         task_id,
         task_url,
         next_poll_at,
         poll_deadline,
         created_at,
         started_at,
         first_event_at,
         last_event_at,
         completed_at,
         delivered_at,
         continuation_depth,
         client_origin_json,
         vendor_config_json,
         vendor_config_changes_json,
         vendor_config_cleared_at
       ]) do
    %{
      id: id,
      vendor: vendor,
      rail: rail,
      status: status,
      reason: reason,
      cwd: cwd,
      worktree_root: worktree_root,
      lock_roots: Jason.decode!(lock_roots_json),
      artifacts_dir: artifacts_dir,
      resumable: int_to_bool(resumable),
      vendor_session_id: vendor_session_id,
      exit_code: exit_code,
      framing_errors: framing_errors,
      artifact_truncated: int_to_bool(artifact_truncated),
      usage: decode_metadata(usage_json),
      diagnostics_tail: diagnostics_tail,
      origin_kind: origin_kind,
      origin_session_id: origin_session_id,
      continuation_depth: continuation_depth,
      client_origin: decode_metadata(client_origin_json),
      vendor_config: decode_metadata(vendor_config_json),
      vendor_config_changes: decode_metadata(vendor_config_changes_json),
      vendor_config_cleared_at: parse_optional_timestamp(vendor_config_cleared_at),
      parent_job_id: parent_job_id,
      delivery_mode: delivery_mode,
      platform: platform,
      destination: destination,
      thread: thread,
      send_opts: decode_metadata(send_opts_json),
      delivery_status: delivery_status,
      delivery_attempts: delivery_attempts,
      next_delivery_at: parse_optional_timestamp(next_delivery_at),
      last_delivery_error: last_delivery_error,
      task_id: task_id,
      task_url: task_url,
      next_poll_at: parse_optional_timestamp(next_poll_at),
      poll_deadline: parse_optional_timestamp(poll_deadline),
      created_at: parse_timestamp!(created_at),
      started_at: parse_optional_timestamp(started_at),
      first_event_at: parse_optional_timestamp(first_event_at),
      last_event_at: parse_optional_timestamp(last_event_at),
      completed_at: parse_optional_timestamp(completed_at),
      delivered_at: parse_optional_timestamp(delivered_at)
    }
  end

  defp memory_source_row([
         id,
         source_type,
         name,
         description,
         owner_agent_id,
         visibility,
         schedule_summary,
         status,
         last_run_at,
         last_status,
         memory_scope,
         output_scope,
         metadata_json,
         created_at,
         updated_at
       ]) do
    %{
      id: id,
      source_type: source_type,
      name: name,
      description: description,
      owner_agent_id: owner_agent_id,
      visibility: visibility,
      schedule_summary: schedule_summary,
      status: status,
      last_run_at: parse_optional_timestamp(last_run_at),
      last_status: last_status,
      memory_scope: memory_scope,
      output_scope: output_scope,
      metadata: decode_metadata(metadata_json),
      created_at: parse_timestamp!(created_at),
      updated_at: parse_timestamp!(updated_at)
    }
  end

  defp encode_metadata(nil), do: nil
  defp encode_metadata(metadata), do: Jason.encode!(metadata)

  defp decode_metadata(nil), do: nil
  defp decode_metadata(metadata_json), do: Jason.decode!(metadata_json)

  defp timestamp_string(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp timestamp_string(value) when is_binary(value), do: value

  defp optional_timestamp_string(nil), do: nil
  defp optional_timestamp_string(value), do: timestamp_string(value)

  defp parse_timestamp!(value) do
    {:ok, timestamp, _offset} = DateTime.from_iso8601(value)
    timestamp
  end

  defp parse_optional_timestamp(nil), do: nil
  defp parse_optional_timestamp(value), do: parse_timestamp!(value)

  defp fetch_string!(attrs, key) do
    value = Map.fetch!(attrs, key)

    fetch_string_value!(key, value)
  end

  defp fetch_string_value!(key, value) do
    if is_binary(value) do
      value
    else
      raise ArgumentError, "expected #{inspect(key)} to be a string, got: #{inspect(value)}"
    end
  end

  defp optional_string!(attrs, key) do
    case Map.get(attrs, key) do
      nil -> nil
      value -> fetch_string_value!(key, value)
    end
  end

  defp optional_list!(attrs, key) do
    case Map.get(attrs, key) do
      nil -> nil
      value when is_list(value) -> value
      value -> raise ArgumentError, "#{key} must be a list, got: #{inspect(value)}"
    end
  end

  defp fetch_non_negative_integer!(attrs, key) do
    value = Map.fetch!(attrs, key)
    non_negative_integer_value!(key, value)
  end

  defp fetch_positive_integer!(attrs, key) do
    value = Map.fetch!(attrs, key)
    positive_integer_value!(key, value)
  end

  defp optional_positive_integer!(attrs, key) do
    case Map.get(attrs, key) do
      nil -> nil
      value -> positive_integer_value!(key, value)
    end
  end

  defp optional_non_negative_integer!(attrs, key) do
    case Map.get(attrs, key) do
      nil -> nil
      value -> non_negative_integer_value!(key, value)
    end
  end

  defp positive_integer_with_default!(attrs, key, default) do
    case Map.get(attrs, key, default) do
      nil -> default
      value -> positive_integer_value!(key, value)
    end
  end

  defp non_negative_integer_with_default!(attrs, key, default) do
    case Map.get(attrs, key, default) do
      nil -> default
      value -> non_negative_integer_value!(key, value)
    end
  end

  defp fetch_lock_roots!(attrs) do
    attrs
    |> Map.fetch!(:lock_roots)
    |> list_of_strings!(:lock_roots)
  end

  defp string_with_default!(attrs, key, default) do
    case Map.get(attrs, key, default) do
      nil -> default
      value -> fetch_string_value!(key, value)
    end
  end

  defp bool_with_default!(attrs, key, default) do
    case Map.get(attrs, key, default) do
      nil ->
        default

      value when is_boolean(value) ->
        value

      value ->
        raise ArgumentError, "expected #{inspect(key)} to be a boolean, got: #{inspect(value)}"
    end
  end

  defp non_negative_integer_value!(_key, value) when is_integer(value) and value >= 0, do: value

  defp non_negative_integer_value!(key, value) do
    raise ArgumentError,
          "expected #{inspect(key)} to be a non-negative integer, got: #{inspect(value)}"
  end

  defp positive_integer_value!(_key, value) when is_integer(value) and value > 0, do: value

  defp positive_integer_value!(key, value) do
    raise ArgumentError,
          "expected #{inspect(key)} to be a positive integer, got: #{inspect(value)}"
  end

  defp list_of_strings!(values, _key) when is_list(values) do
    Enum.map(values, fn
      value when is_binary(value) -> value
      other -> raise ArgumentError, "expected list of strings, got: #{inspect(other)}"
    end)
  end

  defp list_of_strings!(value, key) do
    raise ArgumentError,
          "expected #{inspect(key)} to be a list of strings, got: #{inspect(value)}"
  end

  defp bool_to_int(true), do: 1
  defp bool_to_int(false), do: 0

  defp bool_to_int(value) do
    raise ArgumentError, "expected boolean, got: #{inspect(value)}"
  end

  defp int_to_bool(0), do: false
  defp int_to_bool(1), do: true
end
