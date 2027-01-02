defmodule FermixCore.Coding.Store.Schema do
  @moduledoc """
  Versioned separately by the two existing SQLite owners. Device tables are
  never copied with a home. Only the primary holds routes and delivery state.
  A provider transcript, login and prompt are not ledger entries.
  """

  @device """
  CREATE TABLE coding_executor (
    singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
    executor_id TEXT NOT NULL UNIQUE, adopted INTEGER NOT NULL DEFAULT 0
  );
  INSERT INTO coding_executor(singleton,executor_id) VALUES (1, 'ex_' || lower(hex(randomblob(16))));

  CREATE TABLE coding_runs (
    run_id TEXT PRIMARY KEY, vendor TEXT NOT NULL, status TEXT NOT NULL,
    worktree_root TEXT NOT NULL, lock_roots_json TEXT NOT NULL,
    lineage TEXT NOT NULL, account_id TEXT, native_id TEXT, created_at TEXT NOT NULL,
    outcome TEXT, transferred INTEGER NOT NULL DEFAULT 0
  );
  CREATE INDEX coding_lineage ON coding_runs(lineage, vendor, worktree_root, created_at);
  CREATE INDEX coding_native_runs ON coding_runs(vendor, native_id);

  CREATE TABLE coding_ledger_imports (
    source_id TEXT PRIMARY KEY, rows INTEGER NOT NULL, committed_at INTEGER NOT NULL
  );
  CREATE TABLE coding_reservations (
    holder TEXT PRIMARY KEY, source TEXT NOT NULL CHECK(source IN ('code','one_shot','external')),
    generation TEXT NOT NULL, request_id TEXT NOT NULL, state TEXT NOT NULL
    CHECK(state IN ('starting','running','waiting','stopping','idle','releasing','fenced')),
    process_group INTEGER, worker_generation TEXT, updated_at INTEGER NOT NULL
  );
  CREATE INDEX coding_capacity ON coding_reservations(source, state, updated_at);
  CREATE TABLE coding_writes (
    root TEXT PRIMARY KEY, holder TEXT NOT NULL REFERENCES coding_reservations(holder)
    ON DELETE CASCADE
  );
  CREATE INDEX coding_by_holder ON coding_writes(holder);

  CREATE TABLE coding_requests (
    home TEXT NOT NULL, actor TEXT NOT NULL, request_id TEXT NOT NULL,
    digest TEXT NOT NULL, action TEXT NOT NULL, expected_rev INTEGER NOT NULL,
    holder TEXT NOT NULL, task_id TEXT, turn_id TEXT, generation TEXT NOT NULL, phase TEXT NOT NULL,
    created_at INTEGER NOT NULL, PRIMARY KEY (home, actor, request_id)
  );
  CREATE TABLE coding_changes (
    home TEXT NOT NULL, seq INTEGER NOT NULL, event_id TEXT NOT NULL UNIQUE,
    owner TEXT NOT NULL, kind TEXT NOT NULL, task_id TEXT, turn_id TEXT, subject TEXT NOT NULL, revision INTEGER NOT NULL,
    outcome TEXT, created_at INTEGER NOT NULL, PRIMARY KEY(home, seq)
  );
  CREATE TABLE coding_offsets (
    home TEXT PRIMARY KEY, last_seq INTEGER NOT NULL DEFAULT 0, ack INTEGER NOT NULL DEFAULT 0
  );
  CREATE TABLE coding_project_roots (
    home TEXT NOT NULL, owner TEXT NOT NULL, folder_id TEXT NOT NULL, project_id TEXT,
    root TEXT NOT NULL, revision INTEGER NOT NULL, PRIMARY KEY (home, owner, folder_id),
    UNIQUE (home, owner, root)
  );
  CREATE TABLE coding_sources (
    home TEXT NOT NULL, owner TEXT NOT NULL, vendor TEXT NOT NULL, account_id TEXT NOT NULL,
    generation TEXT NOT NULL, cursor TEXT, observed_at INTEGER, coverage TEXT NOT NULL,
    PRIMARY KEY(home,owner,vendor,account_id)
  );
  CREATE TABLE coding_tasks (
    task_id TEXT PRIMARY KEY, home TEXT NOT NULL, owner TEXT NOT NULL, folder_id TEXT NOT NULL,
    worktree_root TEXT NOT NULL, title TEXT NOT NULL, primary_thread TEXT NOT NULL UNIQUE,
    project_id TEXT, membership TEXT NOT NULL, revision INTEGER NOT NULL,
    pinned INTEGER NOT NULL DEFAULT 0, archived INTEGER NOT NULL DEFAULT 0,
    source_task TEXT, source_revision INTEGER, artifact_id TEXT, purpose TEXT,
    parent_task TEXT, source_turn TEXT, updated_at INTEGER NOT NULL,
    CHECK(membership != 'explicit' OR project_id IS NOT NULL)
  );
  CREATE INDEX coding_recent ON coding_tasks(home, owner, updated_at DESC, task_id);
  CREATE TABLE coding_threads (
    thread_id TEXT PRIMARY KEY, task_id TEXT NOT NULL REFERENCES coding_tasks ON DELETE CASCADE,
    vendor TEXT NOT NULL, account_id TEXT NOT NULL, native_id TEXT,
    role TEXT NOT NULL CHECK(role IN ('primary','review','helper')),
    model_provider TEXT, model TEXT, mode TEXT, source TEXT NOT NULL,
    parent_turn TEXT, cursor TEXT, observed_at INTEGER, UNIQUE(vendor,account_id,native_id)
  );
  CREATE UNIQUE INDEX coding_primary ON coding_threads(task_id) WHERE role='primary';
  CREATE TABLE coding_turns (
    turn_id TEXT PRIMARY KEY, task_id TEXT NOT NULL REFERENCES coding_tasks ON DELETE CASCADE,
    seq INTEGER NOT NULL, thread_id TEXT NOT NULL REFERENCES coding_threads ON DELETE CASCADE,
    actor TEXT NOT NULL, intent TEXT NOT NULL, requested_model TEXT, observed_model TEXT,
    native_turn TEXT, cursor_start TEXT, cursor_end TEXT, parent_turn TEXT, base TEXT,
    fingerprint TEXT, status TEXT NOT NULL, started_at INTEGER NOT NULL,
    ended_at INTEGER, outcome TEXT, UNIQUE(task_id, seq)
  );
  CREATE UNIQUE INDEX coding_live ON coding_turns(task_id)
    WHERE ended_at IS NULL AND intent != 'external';
  CREATE TABLE coding_briefs (
    owner TEXT NOT NULL, project_id TEXT NOT NULL, task_id TEXT NOT NULL,
    revision INTEGER NOT NULL, sources TEXT NOT NULL, facts TEXT NOT NULL,
    updated_at INTEGER NOT NULL, expires_at INTEGER NOT NULL,
    PRIMARY KEY(owner,project_id,task_id)
  );
  """

  @catalog """
  ALTER TABLE coding_project_roots ADD COLUMN approved INTEGER NOT NULL DEFAULT 0;
  ALTER TABLE coding_threads ADD COLUMN holder TEXT NOT NULL DEFAULT 'unknown';
  ALTER TABLE coding_threads ADD COLUMN source_path TEXT;
  ALTER TABLE coding_threads ADD COLUMN fingerprint TEXT;
  CREATE TABLE coding_suppressed (
    home TEXT NOT NULL, owner TEXT NOT NULL, vendor TEXT NOT NULL,
    account_id TEXT NOT NULL, native_id TEXT NOT NULL,
    PRIMARY KEY(home,owner,vendor,account_id,native_id)
  );
  CREATE TABLE coding_helpers (
    home TEXT NOT NULL,owner TEXT NOT NULL,vendor TEXT NOT NULL,account_id TEXT NOT NULL,
    native_id TEXT NOT NULL,parent_id TEXT NOT NULL,source TEXT NOT NULL,observed_at INTEGER NOT NULL,
    PRIMARY KEY(home,owner,vendor,account_id,native_id)
  );
  CREATE TABLE coding_index (
    singleton INTEGER PRIMARY KEY CHECK(singleton=1), revision INTEGER NOT NULL, secret TEXT NOT NULL
  );
  INSERT INTO coding_index VALUES(1,1,lower(hex(randomblob(32))));
  CREATE TRIGGER coding_index_insert AFTER INSERT ON coding_tasks
    BEGIN UPDATE coding_index SET revision=revision+1; END;
  CREATE TRIGGER coding_index_update AFTER UPDATE ON coding_tasks
    BEGIN UPDATE coding_index SET revision=revision+1; END;
  CREATE TRIGGER coding_index_delete AFTER DELETE ON coding_tasks
    BEGIN UPDATE coding_index SET revision=revision+1; END;
  CREATE TRIGGER coding_access_update AFTER UPDATE OF approved ON coding_project_roots
    BEGIN UPDATE coding_index SET revision=revision+1; END;
  CREATE TRIGGER coding_deactivate AFTER DELETE ON coding_sources
    BEGIN UPDATE coding_index SET revision=revision+1; END;
  CREATE INDEX coding_child_task ON coding_threads(task_id,role);
  CREATE INDEX coding_lookup_turn ON coding_turns(task_id,seq DESC);
  CREATE TABLE coding_file_marks (
    home TEXT NOT NULL,owner TEXT NOT NULL,vendor TEXT NOT NULL,account_id TEXT NOT NULL,
    file_path TEXT NOT NULL, stamp TEXT NOT NULL,
    PRIMARY KEY(home,owner,vendor,account_id,file_path)
  );
  """

  @spec config_reviews() :: String.t()
  def config_reviews do
    """
    CREATE TABLE coding_config_reviews (
      source TEXT NOT NULL CHECK(source IN ('one_shot','code')),
      operation TEXT NOT NULL, directory TEXT NOT NULL, baseline TEXT,
      state TEXT NOT NULL CHECK(state IN ('watching','pending','accepted','reverted')),
      observed TEXT, decision TEXT, actor TEXT, resolved_at INTEGER,
      PRIMARY KEY(source,operation,directory)
    );
    CREATE INDEX coding_pending_configs ON coding_config_reviews(state,directory);
    """
  end

  @doc """
  A grant covers its folder and every folder inside it. `granted` records
  the owner's grant; `approved` is that coverage, so every reader keeps one
  column and a change of coverage moves each covered folder's revision.
  """
  @spec folder_grants() :: String.t()
  def folder_grants do
    """
    ALTER TABLE coding_project_roots ADD COLUMN granted INTEGER NOT NULL DEFAULT 0;
    UPDATE coding_project_roots SET granted=approved;
    UPDATE coding_project_roots SET approved=1,revision=revision+1
    WHERE approved=0 AND EXISTS(SELECT 1 FROM coding_project_roots g
      WHERE g.home=coding_project_roots.home AND g.owner=coding_project_roots.owner AND g.granted=1
        AND substr(coding_project_roots.root,1,length(g.root)+1)=g.root||'/');
    """
  end

  @doc "Why a source's list is incomplete, in the words an app reads."
  @spec coverage_reason() :: String.t()
  def coverage_reason, do: "ALTER TABLE coding_sources ADD COLUMN reason TEXT;"

  @doc """
  The boot of this computer a writer's process group was started in
  (`Coding.Executor.BootIdentity`), NULL where it could not be read.
  """
  @spec boot_identity() :: String.t()
  def boot_identity, do: "ALTER TABLE coding_reservations ADD COLUMN boot_id TEXT;"

  @doc """
  The provider's own words for a turn's failure (`FermixCoding.Wire.vendor_message/1`),
  or the CLI's (`FermixCoding.Wire.last_words/2`), beside the failure word, NULL where
  neither gave any.
  """
  @spec vendor_message() :: String.t()
  def vendor_message, do: "ALTER TABLE coding_turns ADD COLUMN vendor_message TEXT;"

  @doc """
  The limits of the owner's plan that a turn ran into, as its harness said them after it
  (`Coding.Store.LimitsReached`): JSON of one or more, each as the apps draw a limit. NULL
  where none was named.
  """
  @spec limits_reached() :: String.t()
  def limits_reached, do: "ALTER TABLE coding_turns ADD COLUMN limits_reached TEXT;"

  @doc """
  The vendor's own name for each model id an agent's CLI listed on this
  computer, and when it last listed it (`Coding.Store.ModelLabels`).
  """
  @spec model_labels() :: String.t()
  def model_labels do
    """
    CREATE TABLE coding_model_labels (
      agent TEXT NOT NULL, model TEXT NOT NULL, label TEXT NOT NULL, seen_at INTEGER NOT NULL,
      PRIMARY KEY(agent, model)
    ) WITHOUT ROWID;
    """
  end

  @doc """
  What each harness's program last offered to choose from as it opened a session on this
  computer, the account it was signed in to then, and when (`Coding.Store.ProgramOffers`).
  The offer is JSON, in the form it has on the wire (`FermixCoding.Wire.offer/1`).
  """
  @spec program_offers() :: String.t()
  def program_offers do
    """
    CREATE TABLE coding_program_offers (
      agent TEXT PRIMARY KEY, account TEXT NOT NULL, offer TEXT NOT NULL, offered_at INTEGER NOT NULL
    ) WITHOUT ROWID;
    """
  end

  @doc """
  Whether a session's title is the owner's own (`named` 1), which the
  agent's title never replaces; an archive or a project is filing and leaves
  the title to the agent. A session the owner filed before this mark counted
  a rename, an archive and a project alike (`membership` manual), so it
  keeps its title.
  """
  @spec owner_titles() :: String.t()
  def owner_titles do
    """
    ALTER TABLE coding_tasks ADD COLUMN named INTEGER NOT NULL DEFAULT 0;
    UPDATE coding_tasks SET named=1 WHERE membership='manual';
    """
  end

  @doc """
  When Fermix last named a session in its CLI (`Executor.Rename`), or Claude
  Code last wrote a title it made for a session Fermix runs
  (`Inventory.merge/4`), in seconds; while a rename runs, when its deadline
  ends. The CLI's own write of the name or title before then is Fermix's, as
  a turn's own tail is. NULL for a session with neither.
  """
  @spec rename_marks() :: String.t()
  def rename_marks, do: "ALTER TABLE coding_tasks ADD COLUMN renamed_at INTEGER;"

  @doc """
  The Git state of a session's folder as the computer that runs it last read
  it (`Coding.Store.GitState`): JSON of its branch, short commit, count of
  changed files and linked worktree, and of the hosted repository it is of
  where there is one, NULL before the first read and for a folder outside Git.
  """
  @spec git_state() :: String.t()
  def git_state, do: "ALTER TABLE coding_tasks ADD COLUMN git TEXT;"

  # The tasks a session found again under a second account made: each
  # dropped task and the one its session keeps, the owner's (renamed, then
  # filed or started in Fermix, then the most recently active). The kept
  # row takes every turn in the order they ran, the dropped rows' threads,
  # requests, questions and specs, and their filing where its own has none:
  # a copy the owner filed (`membership` manual) gives it that filing whole
  # (an ungrouped project too), since a discovered row's project is a guess
  # and the CLI sets its archive at each refresh.
  # A session holds one live turn and one slot, so any other turn ends as
  # one whose end nobody saw and any other slot is released. An event the
  # home has yet to read keeps naming its task: the home checks its id
  # against its fields.
  @merge_tasks """
  CREATE TEMP TABLE coding_merge AS
  WITH ranked AS (
    SELECT t.task_id, t.home, t.owner, h.vendor, h.native_id,
      ROW_NUMBER() OVER (PARTITION BY t.home, t.owner, h.vendor, h.native_id
        ORDER BY t.named DESC, (t.membership != 'discovered' OR t.pinned = 1) DESC,
          t.updated_at DESC, t.task_id) AS rank
    FROM coding_tasks t JOIN coding_threads h ON h.thread_id = t.primary_thread
    WHERE h.native_id IS NOT NULL
  )
  SELECT d.task_id AS dropped, k.task_id AS kept, d.rank AS rank FROM ranked d
  JOIN ranked k ON k.home = d.home AND k.owner = d.owner AND k.vendor = d.vendor
    AND k.native_id = d.native_id AND k.rank = 1
  WHERE d.rank > 1;
  CREATE TEMP TABLE coding_thread_merge AS
  SELECT d.thread_id AS dropped, MIN(k.thread_id) AS kept FROM coding_merge m
  JOIN coding_threads d ON d.task_id = m.dropped
  JOIN coding_threads k ON k.task_id = m.kept AND k.vendor = d.vendor AND k.native_id = d.native_id
  GROUP BY d.thread_id;
  CREATE TEMP TABLE coding_live_merge AS
  SELECT turn_id FROM (
    SELECT u.turn_id, ROW_NUMBER() OVER (PARTITION BY COALESCE(m.kept, u.task_id)
      ORDER BY COALESCE(m.rank, 1)) AS n
    FROM coding_turns u LEFT JOIN coding_merge m ON m.dropped = u.task_id
    WHERE u.ended_at IS NULL AND u.intent != 'external'
      AND u.task_id IN (SELECT kept FROM coding_merge UNION SELECT dropped FROM coding_merge))
  WHERE n > 1;
  UPDATE coding_questions SET state = 'expired'
  WHERE state IN ('pending','answering') AND turn_id IN (SELECT turn_id FROM coding_live_merge);
  UPDATE coding_turns SET status = 'unknown', outcome = 'unknown', ended_at = unixepoch()
  WHERE turn_id IN (SELECT turn_id FROM coding_live_merge);
  UPDATE coding_requests SET phase = 'settled'
  WHERE turn_id IN (SELECT turn_id FROM coding_live_merge);
  CREATE TEMP TABLE coding_turn_merge AS
  SELECT u.turn_id, COALESCE(m.kept, u.task_id) AS task_id,
    ROW_NUMBER() OVER (PARTITION BY COALESCE(m.kept, u.task_id)
      ORDER BY u.started_at, COALESCE(m.rank, 1), u.seq) AS seq,
    COALESCE(c.kept, u.thread_id) AS thread_id
  FROM coding_turns u
  LEFT JOIN coding_merge m ON m.dropped = u.task_id
  LEFT JOIN coding_thread_merge c ON c.dropped = u.thread_id
  WHERE u.task_id IN (SELECT kept FROM coding_merge UNION SELECT dropped FROM coding_merge);
  UPDATE coding_turns SET seq = -seq WHERE turn_id IN (SELECT turn_id FROM coding_turn_merge);
  UPDATE coding_turns SET (task_id, seq, thread_id) =
    (SELECT task_id, seq, thread_id FROM coding_turn_merge c WHERE c.turn_id = coding_turns.turn_id)
  WHERE turn_id IN (SELECT turn_id FROM coding_turn_merge);
  UPDATE coding_threads SET task_id = (SELECT kept FROM coding_merge WHERE dropped = task_id)
  WHERE task_id IN (SELECT dropped FROM coding_merge)
    AND thread_id NOT IN (SELECT dropped FROM coding_thread_merge);
  UPDATE coding_requests SET task_id = (SELECT kept FROM coding_merge WHERE dropped = task_id)
  WHERE task_id IN (SELECT dropped FROM coding_merge);
  UPDATE coding_requests SET holder = (SELECT kept FROM coding_thread_merge WHERE dropped = holder)
  WHERE holder IN (SELECT dropped FROM coding_thread_merge);
  UPDATE coding_questions SET task_id = (SELECT kept FROM coding_merge WHERE dropped = task_id)
  WHERE task_id IN (SELECT dropped FROM coding_merge);
  UPDATE coding_specs SET source_task = (SELECT kept FROM coding_merge WHERE dropped = source_task)
  WHERE source_task IN (SELECT dropped FROM coding_merge);
  UPDATE coding_tasks SET source_task = (SELECT kept FROM coding_merge WHERE dropped = source_task)
  WHERE source_task IN (SELECT dropped FROM coding_merge);
  UPDATE coding_tasks SET parent_task = (SELECT kept FROM coding_merge WHERE dropped = parent_task)
  WHERE parent_task IN (SELECT dropped FROM coding_merge);
  UPDATE coding_login_status SET alert_task = (SELECT kept FROM coding_merge WHERE dropped = alert_task)
  WHERE alert_task IN (SELECT dropped FROM coding_merge);
  CREATE TEMP TABLE coding_slot_merge AS
  SELECT dropped FROM (
    SELECT c.dropped, c.kept, ROW_NUMBER() OVER (PARTITION BY c.kept ORDER BY m.rank, c.dropped) AS n
    FROM coding_thread_merge c JOIN coding_reservations r ON r.holder = c.dropped
    JOIN coding_threads d ON d.thread_id = c.dropped JOIN coding_merge m ON m.dropped = d.task_id)
  WHERE n > 1 OR EXISTS(SELECT 1 FROM coding_reservations WHERE holder = kept);
  DELETE FROM coding_writes WHERE holder IN (SELECT dropped FROM coding_slot_merge);
  DELETE FROM coding_reservations WHERE holder IN (SELECT dropped FROM coding_slot_merge);
  UPDATE coding_writes SET holder = (SELECT kept FROM coding_thread_merge WHERE dropped = holder)
  WHERE holder IN (SELECT dropped FROM coding_thread_merge);
  UPDATE coding_reservations SET holder = (SELECT kept FROM coding_thread_merge WHERE dropped = holder)
  WHERE holder IN (SELECT dropped FROM coding_thread_merge);
  DELETE FROM coding_reviews WHERE review_id IN (SELECT dropped FROM coding_thread_merge);
  UPDATE coding_threads SET notify_turn = (SELECT d.notify_turn FROM coding_thread_merge c
    JOIN coding_threads d ON d.thread_id = c.dropped JOIN coding_merge m ON m.dropped = d.task_id
    WHERE c.kept = coding_threads.thread_id AND d.notify_turn IS NOT NULL ORDER BY m.rank LIMIT 1)
  WHERE notify_turn IS NULL AND thread_id IN (SELECT kept FROM coding_thread_merge);
  CREATE TEMP TABLE coding_filing_merge AS
  SELECT m.kept, (SELECT d.task_id FROM coding_merge m2 JOIN coding_tasks d ON d.task_id = m2.dropped
      WHERE m2.kept = m.kept AND d.membership = 'manual' ORDER BY m2.rank LIMIT 1) AS filed
  FROM (SELECT DISTINCT kept FROM coding_merge) m JOIN coding_tasks k ON k.task_id = m.kept
  WHERE k.membership != 'manual';
  DELETE FROM coding_filing_merge WHERE filed IS NULL;
  UPDATE coding_tasks SET (membership, project_id, archived) = (SELECT d.membership, d.project_id,
      d.archived FROM coding_filing_merge f JOIN coding_tasks d ON d.task_id = f.filed
    WHERE f.kept = coding_tasks.task_id)
  WHERE task_id IN (SELECT kept FROM coding_filing_merge);
  UPDATE coding_tasks SET
    project_id = CASE WHEN membership = 'manual' THEN project_id ELSE COALESCE(project_id,
      (SELECT d.project_id FROM coding_merge m JOIN coding_tasks d ON d.task_id = m.dropped
       WHERE m.kept = coding_tasks.task_id AND d.project_id IS NOT NULL ORDER BY m.rank LIMIT 1)) END,
    pinned = MAX(pinned, (SELECT MAX(d.pinned) FROM coding_merge m
      JOIN coding_tasks d ON d.task_id = m.dropped WHERE m.kept = coding_tasks.task_id)),
    archived = CASE WHEN membership = 'manual' THEN archived ELSE MIN(archived,
      (SELECT MIN(d.archived) FROM coding_merge m
       JOIN coding_tasks d ON d.task_id = m.dropped WHERE m.kept = coding_tasks.task_id)) END
  WHERE task_id IN (SELECT kept FROM coding_merge);
  CREATE TEMP TABLE coding_brief_merge AS
  SELECT m.kept, (SELECT m2.dropped FROM coding_merge m2
      JOIN coding_brief_jobs j ON j.task_id = m2.dropped AND j.project_id = k.project_id
      WHERE m2.kept = m.kept ORDER BY m2.rank LIMIT 1) AS dropped
  FROM (SELECT DISTINCT kept FROM coding_merge) m JOIN coding_tasks k ON k.task_id = m.kept
  WHERE NOT EXISTS(SELECT 1 FROM coding_brief_jobs WHERE task_id = m.kept)
    AND NOT EXISTS(SELECT 1 FROM coding_briefs WHERE task_id = m.kept);
  DELETE FROM coding_brief_merge WHERE dropped IS NULL;
  UPDATE coding_briefs SET task_id = (SELECT kept FROM coding_brief_merge WHERE dropped = task_id)
  WHERE task_id IN (SELECT dropped FROM coding_brief_merge);
  UPDATE coding_brief_jobs SET task_id = (SELECT kept FROM coding_brief_merge WHERE dropped = task_id)
  WHERE task_id IN (SELECT dropped FROM coding_brief_merge);
  DELETE FROM coding_brief_jobs WHERE task_id IN (SELECT dropped FROM coding_merge);
  DELETE FROM coding_briefs WHERE task_id IN (SELECT dropped FROM coding_merge);
  DELETE FROM coding_threads WHERE thread_id IN (SELECT dropped FROM coding_thread_merge);
  UPDATE coding_tasks SET revision = revision + 1, updated_at = MAX(updated_at, COALESCE(
    (SELECT MAX(d.updated_at) FROM coding_merge m JOIN coding_tasks d ON d.task_id = m.dropped
     WHERE m.kept = coding_tasks.task_id), updated_at))
  WHERE task_id IN (SELECT kept FROM coding_merge);
  DELETE FROM coding_tasks WHERE task_id IN (SELECT dropped FROM coding_merge);
  UPDATE coding_threads SET native_id = NULL, source_path = NULL, cursor = NULL,
    fingerprint = NULL, checked_stamp = NULL, notify_turn = NULL
  WHERE thread_id IN (SELECT thread_id FROM (
    SELECT h.thread_id, ROW_NUMBER() OVER (PARTITION BY h.vendor, h.native_id
      ORDER BY h.role = 'primary' DESC, t.updated_at DESC, h.thread_id) AS rank
    FROM coding_threads h JOIN coding_tasks t USING(task_id) WHERE h.native_id IS NOT NULL)
  WHERE rank > 1);
  DROP TABLE temp.coding_brief_merge;
  DROP TABLE temp.coding_filing_merge;
  DROP TABLE temp.coding_slot_merge;
  DROP TABLE temp.coding_live_merge;
  DROP TABLE temp.coding_turn_merge;
  DROP TABLE temp.coding_thread_merge;
  DROP TABLE temp.coding_merge;
  """

  # Each table keyed by the account again without it, in SQLite's order for
  # a rebuild: the new table, its rows, the old one dropped, the new one
  # renamed. Of the rows one key now covers, a source and a preference keep
  # the signed-in account's, a helper its last sighting; a session forgotten
  # under one account and listed under the other stays listed; file marks
  # are a cache, read again. No check holds a source back any more.
  @rekey """
  CREATE TABLE coding_sources_new (
    home TEXT NOT NULL, owner TEXT NOT NULL, vendor TEXT NOT NULL,
    generation TEXT NOT NULL, cursor TEXT, observed_at INTEGER, coverage TEXT NOT NULL, reason TEXT,
    PRIMARY KEY(home,owner,vendor)
  );
  INSERT OR IGNORE INTO coding_sources_new
    SELECT s.home,s.owner,s.vendor,s.generation,s.cursor,s.observed_at,
      CASE s.coverage WHEN 'checking' THEN 'indexing' ELSE s.coverage END,s.reason
    FROM coding_sources s LEFT JOIN coding_login_status l USING(home,owner,vendor)
    ORDER BY s.account_id IS l.account_id DESC, s.observed_at DESC, s.account_id;
  DROP TABLE coding_sources;
  ALTER TABLE coding_sources_new RENAME TO coding_sources;
  DROP TRIGGER coding_drop_watch;
  CREATE TABLE coding_threads_new (
    thread_id TEXT PRIMARY KEY, task_id TEXT NOT NULL REFERENCES coding_tasks ON DELETE CASCADE,
    vendor TEXT NOT NULL, native_id TEXT,
    role TEXT NOT NULL CHECK(role IN ('primary','review','helper')),
    model_provider TEXT, model TEXT, mode TEXT, source TEXT NOT NULL,
    parent_turn TEXT, cursor TEXT, observed_at INTEGER, holder TEXT NOT NULL DEFAULT 'unknown',
    source_path TEXT, fingerprint TEXT, effective TEXT, notify_turn TEXT, checked_stamp TEXT,
    quiet INTEGER NOT NULL DEFAULT 0, UNIQUE(vendor,native_id)
  );
  INSERT INTO coding_threads_new SELECT thread_id,task_id,vendor,native_id,role,model_provider,
    model,mode,source,parent_turn,cursor,observed_at,holder,source_path,fingerprint,effective,
    notify_turn,checked_stamp,quiet FROM coding_threads;
  DROP TABLE coding_threads;
  ALTER TABLE coding_threads_new RENAME TO coding_threads;
  CREATE UNIQUE INDEX coding_primary ON coding_threads(task_id) WHERE role='primary';
  CREATE INDEX coding_child_task ON coding_threads(task_id,role);
  CREATE INDEX coding_watched_turns ON coding_threads(notify_turn) WHERE notify_turn IS NOT NULL;
  CREATE TRIGGER coding_drop_watch AFTER UPDATE OF approved ON coding_project_roots
  WHEN new.approved=0 BEGIN
    UPDATE coding_threads SET notify_turn=NULL WHERE task_id IN
      (SELECT task_id FROM coding_tasks WHERE home=old.home AND owner=old.owner AND folder_id=old.folder_id);
  END;
  CREATE TRIGGER coding_deactivate AFTER DELETE ON coding_sources
    BEGIN UPDATE coding_index SET revision=revision+1; END;
  CREATE TRIGGER coding_source_restored AFTER UPDATE OF coverage ON coding_sources
    WHEN old.coverage='missing' AND new.coverage!='missing'
    BEGIN UPDATE coding_index SET revision=revision+1; END;
  CREATE TRIGGER coding_brief_source AFTER DELETE ON coding_sources BEGIN
    DELETE FROM coding_brief_jobs WHERE home=old.home AND owner=old.owner AND task_id IN
      (SELECT task_id FROM coding_threads WHERE vendor=old.vendor);
  END;
  CREATE TRIGGER coding_drop_profile_watch AFTER DELETE ON coding_sources BEGIN
    UPDATE coding_threads SET notify_turn=NULL WHERE vendor=old.vendor
      AND task_id IN (SELECT task_id FROM coding_tasks WHERE home=old.home AND owner=old.owner);
  END;
  CREATE TABLE coding_suppressed_new (
    home TEXT NOT NULL, owner TEXT NOT NULL, vendor TEXT NOT NULL, native_id TEXT NOT NULL,
    PRIMARY KEY(home,owner,vendor,native_id)
  );
  INSERT OR IGNORE INTO coding_suppressed_new SELECT home,owner,vendor,native_id FROM coding_suppressed s
    WHERE NOT EXISTS(SELECT 1 FROM coding_threads h JOIN coding_tasks t ON t.task_id = h.task_id
      WHERE t.home = s.home AND t.owner = s.owner AND h.vendor = s.vendor AND h.native_id = s.native_id);
  DROP TABLE coding_suppressed;
  ALTER TABLE coding_suppressed_new RENAME TO coding_suppressed;
  CREATE TABLE coding_helpers_new (
    home TEXT NOT NULL,owner TEXT NOT NULL,vendor TEXT NOT NULL,native_id TEXT NOT NULL,
    parent_id TEXT NOT NULL,source TEXT NOT NULL,observed_at INTEGER NOT NULL,
    PRIMARY KEY(home,owner,vendor,native_id)
  );
  INSERT OR IGNORE INTO coding_helpers_new
    SELECT home,owner,vendor,native_id,parent_id,source,observed_at FROM coding_helpers
    ORDER BY observed_at DESC, account_id;
  DROP TABLE coding_helpers;
  ALTER TABLE coding_helpers_new RENAME TO coding_helpers;
  CREATE TABLE coding_permissions_new (
    home TEXT NOT NULL,owner TEXT NOT NULL,vendor TEXT NOT NULL,
    preference TEXT NOT NULL,revision INTEGER NOT NULL,
    PRIMARY KEY(home,owner,vendor)
  );
  INSERT OR IGNORE INTO coding_permissions_new
    SELECT p.home,p.owner,p.vendor,p.preference,p.revision
    FROM coding_permissions p LEFT JOIN coding_login_status l USING(home,owner,vendor)
    ORDER BY p.account_id IS l.account_id DESC, p.revision DESC, p.account_id;
  DROP TABLE coding_permissions;
  ALTER TABLE coding_permissions_new RENAME TO coding_permissions;
  DROP TABLE coding_file_marks;
  CREATE TABLE coding_file_marks (
    home TEXT NOT NULL,owner TEXT NOT NULL,vendor TEXT NOT NULL,
    file_path TEXT NOT NULL, stamp TEXT NOT NULL,
    PRIMARY KEY(home,owner,vendor,file_path)
  );
  ALTER TABLE coding_login_status DROP COLUMN revision;
  """

  @doc """
  Code follows whatever account the CLI is signed in to: sessions, sources,
  preferences and what discovery keeps are keyed without it. The rows a
  session found again under a second account made become one, keeping
  every turn (`@merge_tasks`); a session another owner also holds stays
  with the most recently active row, and the other lets it go. Runs with
  foreign keys off, checked before it commits (`Harness.MachineStore`).
  """
  @spec any_account() :: String.t()
  def any_account, do: @merge_tasks <> @rekey

  @doc """
  Whether the other app that holds a session (`holder` external) sits at its
  prompt, working in none of it: 1 for a Claude session Claude Code's live
  list reports idle, 0 for any other hold.
  """
  @spec quiet_hold() :: String.t()
  def quiet_hold,
    do: "ALTER TABLE coding_threads ADD COLUMN quiet INTEGER NOT NULL DEFAULT 0;"

  @doc """
  The position of Claude Code's Ultracode switch a turn ran with, 1 on and 0
  off, NULL where the CLI offered none.
  """
  @spec ultracode() :: String.t()
  def ultracode, do: "ALTER TABLE coding_turns ADD COLUMN ultracode INTEGER;"

  @doc """
  The position of a harness's fast mode that the session's owner had chosen by a turn, 1 on
  and 0 off, NULL where they had chosen none.
  """
  @spec fast() :: String.t()
  def fast, do: "ALTER TABLE coding_turns ADD COLUMN fast INTEGER;"

  @doc """
  The folders a session works in beside its own, as its last turn in Code had them: their
  handles, a JSON list. NULL where Code has run none since it keeps them, and for a harness that
  takes none.
  """
  @spec extra_folders() :: String.t()
  def extra_folders, do: "ALTER TABLE coding_tasks ADD COLUMN extra_folders TEXT;"

  @doc """
  The session's turn that is a run's work, with its task and its thread, and what the run left
  for the home as it ended, a JSON object this computer does not read: NULL until then, and once
  the home has it. All four are NULL for a run that an adapter ran.
  """
  @spec run_turns() :: String.t()
  def run_turns do
    """
    ALTER TABLE coding_runs ADD COLUMN task_id TEXT;
    ALTER TABLE coding_runs ADD COLUMN thread_id TEXT;
    ALTER TABLE coding_runs ADD COLUMN turn_id TEXT;
    ALTER TABLE coding_runs ADD COLUMN report TEXT;
    CREATE INDEX coding_run_turn ON coding_runs(turn_id) WHERE turn_id IS NOT NULL;
    """
  end

  @doc """
  The last close of the process Fermix ran a session on, in seconds:
  `closing_at` when it began, NULL when nothing recorded that, and
  `closed_at` when the process was seen gone, NULL until it is.
  """
  @spec closing_marks() :: String.t()
  def closing_marks do
    """
    ALTER TABLE coding_threads ADD COLUMN closing_at INTEGER;
    ALTER TABLE coding_threads ADD COLUMN closed_at INTEGER;
    """
  end

  @doc """
  The child threads with role `review`, their turns and `coding_reviews` go;
  the session they hung on keeps its own threads and turns, and its row
  changes at its revision, since nothing a Send depends on moved. Foreign
  keys are off, so each table that names such a thread or turn is cleared by
  hand.

  A child that never settled may still have a process running: its slot is
  fenced, and the fence check (`Store.Recovery`) releases it once that
  process is gone. Its open check of the project's startup settings
  (`watching`) goes, as nothing else would ever close it; one that found
  them changed (`pending`) still waits for the owner. An event the home has
  yet to read stays, since the home checks its id against its fields.
  """
  @spec drop_reviews() :: String.t()
  def drop_reviews do
    """
    CREATE TEMP TABLE coding_drop_threads AS
      SELECT thread_id, task_id FROM coding_threads WHERE role = 'review';
    CREATE TEMP TABLE coding_drop_turns AS
      SELECT turn_id FROM coding_turns WHERE intent = 'review_once'
        OR thread_id IN (SELECT thread_id FROM coding_drop_threads);
    UPDATE coding_reservations SET state = 'fenced'
      WHERE holder IN (SELECT thread_id FROM coding_drop_threads);
    DELETE FROM coding_config_reviews WHERE source = 'code' AND state != 'pending'
      AND operation IN (SELECT turn_id FROM coding_drop_turns);
    DELETE FROM coding_questions WHERE turn_id IN (SELECT turn_id FROM coding_drop_turns);
    DELETE FROM coding_requests WHERE turn_id IN (SELECT turn_id FROM coding_drop_turns);
    DROP TABLE coding_reviews;
    DELETE FROM coding_turns WHERE turn_id IN (SELECT turn_id FROM coding_drop_turns);
    DELETE FROM coding_threads WHERE thread_id IN (SELECT thread_id FROM coding_drop_threads);
    UPDATE coding_tasks SET revision = revision
      WHERE task_id IN (SELECT task_id FROM coding_drop_threads);
    DROP TABLE temp.coding_drop_turns;
    DROP TABLE temp.coding_drop_threads;
    """
  end

  @doc """
  The recaps this computer owes its home (`Store.Recaps`), in place of the
  summaries a model wrote. A row says when a session was last used, how that
  turn ended and when it is asked (`due`, none when nothing is owed); the
  words themselves go to the home. `coding_recap_projects` is the home's word
  on which projects keep recaps here, and since when: a session last used
  before that is never asked, so an update asks for no old one. A change the
  home is told carries a recap's fields as JSON, and its ID follows them
  (`Store.Journal.identify/1`). A source's `no_recaps` is the CLI that can't
  give one.
  """
  @spec recaps() :: String.t()
  def recaps do
    """
    DROP TRIGGER IF EXISTS coding_brief_erase;
    DROP TRIGGER IF EXISTS coding_brief_membership;
    DROP TRIGGER IF EXISTS coding_brief_access;
    DROP TRIGGER IF EXISTS coding_brief_source;
    DROP TABLE coding_briefs;
    DROP TABLE coding_brief_jobs;
    DROP TABLE coding_brief_grants;
    CREATE TABLE coding_recap_projects (
      home TEXT NOT NULL, owner TEXT NOT NULL, project_id TEXT NOT NULL, since INTEGER NOT NULL,
      PRIMARY KEY(home,owner,project_id)
    );
    CREATE TABLE coding_recaps (
      task_id TEXT PRIMARY KEY REFERENCES coding_tasks ON DELETE CASCADE,
      turn_at INTEGER NOT NULL, outcome TEXT, due INTEGER, attempts INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX coding_recaps_due ON coding_recaps(due) WHERE due IS NOT NULL;
    ALTER TABLE coding_sources ADD COLUMN no_recaps TEXT;
    ALTER TABLE coding_changes ADD COLUMN recap TEXT;
    """
  end

  @doc """
  What a session's next recap is asked with, as JSON (`Coding.Recap.to_kept/1`),
  and with its project how often the home had dropped this computer's recaps of
  it (`settled/0`): another count says that it did so since.
  """
  @spec carried_recaps() :: String.t()
  def carried_recaps do
    """
    ALTER TABLE coding_recaps ADD COLUMN last TEXT;
    ALTER TABLE coding_recap_projects ADD COLUMN drops INTEGER NOT NULL DEFAULT 0;
    """
  end

  @doc """
  Until when a session is asked for no recap, whatever it is owed, in seconds:
  one is asked now, or its last ask ran out of time (`Store.Recaps`). NULL, or a
  time gone by, holds nothing back.
  """
  @spec held_recaps() :: String.t()
  def held_recaps, do: "ALTER TABLE coding_recaps ADD COLUMN not_before INTEGER;"

  @doc """
  When the newest list of who has a source's sessions open was read, in seconds:
  reads of it can overlap, and an older one says nothing any more
  (`Inventory.holders/5`).
  """
  @spec newest_lists() :: String.t()
  def newest_lists, do: "ALTER TABLE coding_sources ADD COLUMN listed_at INTEGER;"

  @doc """
  When another app's work in a Codex session was seen to end, in seconds: Codex
  says that a turn is over, so what it wrote by then is no sign of work
  (`Pages.written/0`). NULL until it was seen.
  """
  @spec work_ends() :: String.t()
  def work_ends, do: "ALTER TABLE coding_threads ADD COLUMN rested_at INTEGER;"

  @doc """
  Once, whether the app that holds a session (`holder` external) lets no one else
  write to it. No hold lets a turn in any more, whichever agent's the session is
  (`Pages.hold/1`), so nothing reads or writes `exclusive`. And the list's own
  order, so that a page is read in place.
  """
  @spec exclusive_holds() :: String.t()
  def exclusive_holds do
    """
    ALTER TABLE coding_threads ADD COLUMN exclusive INTEGER NOT NULL DEFAULT 0;
    UPDATE coding_threads SET exclusive=1 WHERE vendor='codex' AND holder='external';
    CREATE INDEX coding_listed ON coding_tasks(home,owner,archived,pinned,updated_at DESC,task_id);
    """
  end

  @doc """
  The rules an owner told Claude Code to always allow while the check is open, as
  a JSON list of the file each is saved in and what that file holds before and
  after, as digests (`Harness.VendorConfig.saved_rule/4`).
  """
  @spec confirmed_rules() :: String.t()
  def confirmed_rules, do: "ALTER TABLE coding_config_reviews ADD COLUMN confirmed TEXT;"

  @doc """
  The requests for approval that still wait, by their session: a start ends the
  ones a terminal's session asked before it (`Store.TerminalRequests`), and reads
  none of those that were answered to find them.
  """
  @spec waiting_requests() :: String.t()
  def waiting_requests do
    """
    CREATE INDEX coding_waiting ON coding_questions(task_id) WHERE state IN ('pending','answering');
    """
  end

  @doc """
  The calls of a terminal's session that its owner denied from a Fermix app, each
  by the harness's own ID, from the ending of its card on. The session's record
  says of such a call only that a hook refused it, and history then says who did
  (`Store.TerminalRequests`).
  """
  @spec denied_calls() :: String.t()
  def denied_calls do
    """
    ALTER TABLE coding_questions ADD COLUMN denied_call TEXT;
    CREATE INDEX coding_denied ON coding_questions(task_id,denied_call) WHERE denied_call IS NOT NULL;
    """
  end

  @doc """
  Whether a turn takes more of the owner's words while it runs, as its launch said
  (`t:FermixCore.Coding.Harness.plan/0`): every one before this was kept did.
  """
  @spec steered_turns() :: String.t()
  def steered_turns, do: "ALTER TABLE coding_turns ADD COLUMN steer INTEGER NOT NULL DEFAULT 1;"

  @doc """
  What a harness's program last said it can do with its sessions, of the actions a program has
  a word for (`Coding.Harnesses.reported/1`). None for one whose program says nothing of it.
  """
  @spec abilities() :: String.t()
  def abilities, do: "ALTER TABLE coding_sources ADD COLUMN abilities TEXT;"

  @doc """
  The marks of signed-out harnesses (`Harness.SignIn`) without a list of its own of which
  harnesses there are: `Coding.Harnesses` alone says so. An older engine writes its two as
  before.
  """
  @spec any_mark() :: String.t()
  def any_mark do
    """
    CREATE TEMP TABLE coding_kept_marks AS
      SELECT vendor, marked_at, run_id, sign_in_file, file_stat FROM coding_agent_marks;
    DROP TABLE coding_agent_marks;
    CREATE TABLE coding_agent_marks (
      vendor TEXT PRIMARY KEY,
      marked_at TEXT NOT NULL,
      run_id TEXT NOT NULL,
      sign_in_file TEXT,
      file_stat TEXT
    );
    INSERT INTO coding_agent_marks(vendor, marked_at, run_id, sign_in_file, file_stat)
      SELECT vendor, marked_at, run_id, sign_in_file, file_stat FROM coding_kept_marks;
    DROP TABLE temp.coding_kept_marks;
    """
  end

  @spec login_status() :: String.t()
  def login_status do
    """
    CREATE TABLE coding_login_status (
      home TEXT NOT NULL, owner TEXT NOT NULL, vendor TEXT NOT NULL, account_id TEXT NOT NULL,
      revision INTEGER NOT NULL, expires_at INTEGER, alert_task TEXT, alert_turn TEXT,
      PRIMARY KEY(home,owner,vendor)
    );
    INSERT INTO coding_login_status(home,owner,vendor,account_id,revision)
      SELECT home,owner,vendor,account_id,1 FROM coding_sources;
    CREATE TRIGGER coding_login_forget AFTER DELETE ON coding_tasks
      BEGIN UPDATE coding_login_status SET alert_task=NULL,alert_turn=NULL WHERE alert_task=old.task_id; END;
    """
  end

  @doc "A bounded, executor-local row cursor. Access changes intentionally leave gaps."
  @spec row_changes() :: String.t()
  def row_changes do
    """
    CREATE TABLE coding_row_changes (
      seq INTEGER PRIMARY KEY, home TEXT NOT NULL, owner TEXT NOT NULL,
      task_id TEXT NOT NULL, revision INTEGER NOT NULL, removed INTEGER NOT NULL
    );
    CREATE TRIGGER coding_trim_changes AFTER INSERT ON coding_row_changes
      BEGIN DELETE FROM coding_row_changes WHERE seq<=new.seq-1024; END;
    CREATE TRIGGER coding_source_restored AFTER UPDATE OF coverage ON coding_sources
      WHEN old.coverage IN ('checking','missing') AND new.coverage NOT IN ('checking','missing')
      BEGIN UPDATE coding_index SET revision=revision+1; END;
    """ <> Enum.map_join(~w(insert update delete), &task_trigger/1)
  end

  defp task_trigger(action) do
    {row, removed} = if action == "delete", do: {"old", 1}, else: {"new", 0}

    """
    DROP TRIGGER coding_index_#{action};
    CREATE TRIGGER coding_index_#{action} AFTER #{action} ON coding_tasks
    BEGIN
      UPDATE coding_index SET revision=revision+1;
      INSERT INTO coding_row_changes
        SELECT revision,#{row}.home,#{row}.owner,#{row}.task_id,#{row}.revision+#{removed},#{removed}
        FROM coding_index;
    END;
    """
  end

  @spec catalog() :: String.t()
  def catalog, do: @catalog

  @doc "Only an admitted, locally granted link can bind this executor to a server."
  @spec link() :: String.t()
  def link do
    """
    CREATE TABLE coding_link (
      singleton INTEGER PRIMARY KEY CHECK(singleton=1), peer TEXT NOT NULL, epoch INTEGER NOT NULL,
      revision INTEGER NOT NULL, home TEXT
    );
    """
  end

  @spec execution() :: String.t()
  def execution do
    """
    ALTER TABLE coding_turns ADD COLUMN failure TEXT;
    ALTER TABLE coding_turns ADD COLUMN last_activity INTEGER;
    ALTER TABLE coding_turns ADD COLUMN effort TEXT;
    CREATE TABLE coding_questions (
      decision_id TEXT PRIMARY KEY, task_id TEXT NOT NULL,
      turn_id TEXT NOT NULL REFERENCES coding_turns ON DELETE CASCADE,
      worker TEXT NOT NULL, digest TEXT NOT NULL, state TEXT NOT NULL,
      actor TEXT, answer_id TEXT, opened_at INTEGER NOT NULL,
      UNIQUE(actor,answer_id)
    );
    CREATE INDEX coding_open_questions ON coding_questions(turn_id,state);
    """
  end

  @spec permissions() :: String.t()
  def permissions do
    """
    CREATE TABLE coding_permissions (
      home TEXT NOT NULL,owner TEXT NOT NULL,vendor TEXT NOT NULL,account_id TEXT NOT NULL,
      preference TEXT NOT NULL,revision INTEGER NOT NULL,
      PRIMARY KEY(home,owner,vendor,account_id)
    );
    ALTER TABLE coding_threads ADD COLUMN effective TEXT;
    ALTER TABLE coding_turns ADD COLUMN requested_policy TEXT;
    ALTER TABLE coding_turns ADD COLUMN effective_policy TEXT;
    """
  end

  @spec project_receipts() :: String.t()
  def project_receipts do
    """
    ALTER TABLE coding_requests ADD COLUMN project_id TEXT;
    UPDATE coding_requests SET project_id=(
      SELECT project_id FROM coding_tasks WHERE task_id=coding_requests.task_id
    ) WHERE task_id IS NOT NULL;
    """
  end

  @spec details() :: String.t()
  def details, do: "ALTER TABLE coding_turns ADD COLUMN usage TEXT;"

  @spec handoffs() :: String.t()
  def handoffs do
    """
    CREATE TABLE coding_specs (
      spec_id TEXT PRIMARY KEY,home TEXT NOT NULL,owner TEXT NOT NULL,project_id TEXT NOT NULL,
      folder_id TEXT NOT NULL,folder_revision INTEGER NOT NULL,relative TEXT NOT NULL,
      source_task TEXT REFERENCES coding_tasks ON DELETE CASCADE,source_revision INTEGER NOT NULL,
      digest TEXT NOT NULL,actor TEXT NOT NULL,approved_at INTEGER NOT NULL
    );
    CREATE INDEX coding_specs_source ON coding_specs(source_task);
    """
  end

  @spec reviews() :: String.t()
  def reviews do
    """
    CREATE TABLE coding_reviews (
      review_id TEXT PRIMARY KEY REFERENCES coding_threads ON DELETE CASCADE,
      source_turn TEXT NOT NULL REFERENCES coding_turns ON DELETE CASCADE,
      base TEXT NOT NULL, manifest TEXT NOT NULL, fingerprint TEXT NOT NULL,
      findings TEXT
    );
    """
  end

  @home """
  CREATE TABLE IF NOT EXISTS coding_projects (
    home TEXT NOT NULL, owner TEXT NOT NULL, project_id TEXT NOT NULL, label TEXT NOT NULL,
    revision INTEGER NOT NULL, destinations TEXT NOT NULL, PRIMARY KEY(home,owner,project_id)
  );
  CREATE TABLE IF NOT EXISTS coding_routes (
    home TEXT NOT NULL, owner TEXT NOT NULL, actor TEXT NOT NULL, request_id TEXT NOT NULL,
    executor_id TEXT NOT NULL, origin TEXT NOT NULL, digest TEXT NOT NULL, task_id TEXT,
    turn_id TEXT, run_id TEXT, destination TEXT, state TEXT NOT NULL, created_at INTEGER NOT NULL,
    PRIMARY KEY(home, actor, request_id)
  );
  CREATE INDEX IF NOT EXISTS coding_run_route ON coding_routes(run_id);
  CREATE TABLE IF NOT EXISTS coding_delivery_offsets (
    home TEXT NOT NULL, executor_id TEXT NOT NULL, last_seq INTEGER NOT NULL,
    PRIMARY KEY(home,executor_id)
  );
  CREATE TABLE IF NOT EXISTS coding_notices (
    cursor INTEGER PRIMARY KEY AUTOINCREMENT, notice_id TEXT NOT NULL UNIQUE,
    owner TEXT NOT NULL, home TEXT NOT NULL, executor_id TEXT NOT NULL,
    task_id TEXT NOT NULL, turn_id TEXT NOT NULL, subject TEXT NOT NULL, kind TEXT NOT NULL,
    revision INTEGER NOT NULL, read_revision INTEGER NOT NULL DEFAULT 0,
    withdrawn INTEGER NOT NULL DEFAULT 0, updated_at INTEGER NOT NULL,
    UNIQUE(owner,home,executor_id,task_id,turn_id,subject)
  );
  CREATE TABLE IF NOT EXISTS coding_notice_delivery (
    notice_id TEXT NOT NULL REFERENCES coding_notices ON DELETE CASCADE,
    revision INTEGER NOT NULL, device TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0,
    next_attempt INTEGER, error TEXT, accepted_at INTEGER, presented_at INTEGER,
    PRIMARY KEY(notice_id,revision,device)
  );
  CREATE TABLE IF NOT EXISTS coding_devices (
    home TEXT NOT NULL, owner TEXT NOT NULL, device TEXT NOT NULL, executor_id TEXT NOT NULL,
    generation TEXT NOT NULL, continued_at INTEGER NOT NULL,
    PRIMARY KEY(home,owner,device,executor_id)
  );
  """

  @spec briefs() :: String.t()
  def briefs do
    """
    CREATE TABLE coding_brief_grants (
      home TEXT NOT NULL,owner TEXT NOT NULL,project_id TEXT NOT NULL,
      generation INTEGER NOT NULL,enabled INTEGER NOT NULL,since INTEGER NOT NULL,
      PRIMARY KEY(home,owner,project_id)
    );
    CREATE TABLE coding_brief_jobs (
      task_id TEXT PRIMARY KEY REFERENCES coding_tasks ON DELETE CASCADE,
      home TEXT NOT NULL,owner TEXT NOT NULL,project_id TEXT NOT NULL,
      revision INTEGER NOT NULL,stamp TEXT NOT NULL,sources TEXT NOT NULL,correction TEXT,
      changed INTEGER NOT NULL,due INTEGER,attempts INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX coding_brief_work ON coding_brief_jobs(home,owner,project_id,due);
    CREATE TRIGGER coding_brief_erase AFTER DELETE ON coding_brief_jobs BEGIN
      DELETE FROM coding_briefs WHERE owner=old.owner AND project_id=old.project_id AND task_id=old.task_id;
    END;
    CREATE TRIGGER coding_brief_membership AFTER UPDATE OF project_id ON coding_tasks
    WHEN new.project_id IS NOT old.project_id BEGIN
      DELETE FROM coding_brief_jobs WHERE task_id=old.task_id;
    END;
    CREATE TRIGGER coding_brief_access AFTER UPDATE OF approved ON coding_project_roots
    WHEN new.approved=0 BEGIN
      DELETE FROM coding_brief_jobs WHERE home=old.home AND owner=old.owner AND task_id IN
        (SELECT task_id FROM coding_tasks WHERE home=old.home AND owner=old.owner AND folder_id=old.folder_id);
    END;
    CREATE TRIGGER coding_brief_account AFTER DELETE ON coding_sources BEGIN
      DELETE FROM coding_brief_jobs WHERE home=old.home AND owner=old.owner AND task_id IN
        (SELECT task_id FROM coding_threads WHERE vendor=old.vendor AND account_id=old.account_id);
    END;
    """
  end

  @spec native_outcomes() :: String.t()
  def native_outcomes do
    """
    ALTER TABLE coding_threads ADD COLUMN notify_turn TEXT;
    ALTER TABLE coding_threads ADD COLUMN checked_stamp TEXT;
    CREATE INDEX coding_watched_turns ON coding_threads(notify_turn) WHERE notify_turn IS NOT NULL;
    CREATE INDEX coding_uncertain ON coding_turns(thread_id,native_turn) WHERE status='unknown';
    CREATE TRIGGER coding_drop_watch AFTER UPDATE OF approved ON coding_project_roots
    WHEN new.approved=0 BEGIN
      UPDATE coding_threads SET notify_turn=NULL WHERE task_id IN
        (SELECT task_id FROM coding_tasks WHERE home=old.home AND owner=old.owner AND folder_id=old.folder_id);
    END;
    CREATE TRIGGER coding_drop_profile_watch AFTER DELETE ON coding_sources BEGIN
      UPDATE coding_threads SET notify_turn=NULL WHERE vendor=old.vendor AND account_id=old.account_id
        AND task_id IN (SELECT task_id FROM coding_tasks WHERE home=old.home AND owner=old.owner);
    END;
    """
  end

  @spec delivery_rebuild() :: map()
  def delivery_rebuild do
    prior = ~w(notice_id revision device attempts next_attempt error accepted_at presented_at)
    paired = prior ++ ~w(pairing generation live_at lease lease_until)

    %{
      table: "coding_notice_delivery",
      marker: "REFERENCES coding_notices(notice_id)",
      before: prior,
      after: paired,
      later: [paired ++ ["deferrals"]]
    }
  end

  @spec deferral_columns() :: map()
  def deferral_columns do
    prior = delivery_rebuild().after

    %{
      before: prior,
      after: prior ++ ["deferrals"],
      sql: "ALTER TABLE coding_notice_delivery ADD COLUMN deferrals INTEGER NOT NULL DEFAULT 0"
    }
  end

  @spec notifications() :: String.t()
  def notifications do
    """
    ALTER TABLE coding_devices ADD COLUMN pairing TEXT;
    -- The staging table referenced the integer primary key of coding_notices.
    -- Translate that reference inside the migration. A dangling key fails the
    -- transaction instead of silently dropping the owner's delivery history.
    ALTER TABLE coding_notice_delivery RENAME TO coding_prior_delivery;
    CREATE TABLE coding_notice_delivery (
      notice_id TEXT NOT NULL REFERENCES coding_notices(notice_id) ON DELETE CASCADE,
      revision INTEGER NOT NULL,device TEXT NOT NULL,attempts INTEGER NOT NULL DEFAULT 0,
      next_attempt INTEGER,error TEXT,accepted_at INTEGER,presented_at INTEGER,
      pairing TEXT,generation TEXT,live_at INTEGER,lease TEXT,lease_until INTEGER,
      PRIMARY KEY(notice_id,revision,device)
    );
    INSERT INTO coding_notice_delivery(notice_id,revision,device,attempts,next_attempt,error,accepted_at,presented_at)
    SELECT (SELECT notice_id FROM coding_notices WHERE cursor=d.notice_id),
      revision,device,attempts,next_attempt,error,accepted_at,presented_at FROM coding_prior_delivery d;
    DROP TABLE coding_prior_delivery;
    CREATE INDEX coding_due_notices ON coding_notice_delivery(next_attempt,lease_until)
      WHERE next_attempt IS NOT NULL;
    CREATE INDEX coding_notices_by_host ON coding_notices(home,owner,executor_id,cursor);
    CREATE TABLE coding_notice_heads (
      seq INTEGER PRIMARY KEY AUTOINCREMENT,notice_id TEXT NOT NULL UNIQUE
        REFERENCES coding_notices(notice_id) ON DELETE CASCADE
    );
    INSERT INTO coding_notice_heads(notice_id) SELECT notice_id FROM coding_notices ORDER BY cursor;
    CREATE TRIGGER coding_notice_new AFTER INSERT ON coding_notices BEGIN
      INSERT INTO coding_notice_heads(notice_id) VALUES(new.notice_id);
    END;
    CREATE TRIGGER coding_notice_changed AFTER UPDATE OF revision,read_revision,withdrawn ON coding_notices
      WHEN new.revision!=old.revision OR new.read_revision!=old.read_revision OR new.withdrawn!=old.withdrawn
    BEGIN
      DELETE FROM coding_notice_heads WHERE notice_id=new.notice_id;
      INSERT INTO coding_notice_heads(notice_id) VALUES(new.notice_id);
      UPDATE coding_notice_delivery SET next_attempt=NULL,lease=NULL,lease_until=NULL
        WHERE notice_id=old.notice_id AND revision=old.revision;
    END;
    CREATE TRIGGER coding_delivery_unpair AFTER DELETE ON coding_devices BEGIN
      DELETE FROM coding_notice_delivery WHERE device=old.device AND generation=old.generation
        AND notice_id IN (SELECT notice_id FROM coding_notices
          WHERE home=old.home AND owner=old.owner AND executor_id=old.executor_id);
    END;
    CREATE TRIGGER coding_delivery_replace AFTER UPDATE ON coding_devices
      WHEN new.pairing IS NOT old.pairing OR new.generation!=old.generation OR new.epoch!=old.epoch
    BEGIN
      DELETE FROM coding_notice_delivery WHERE device=old.device AND generation=old.generation
        AND notice_id IN (SELECT notice_id FROM coding_notices
          WHERE home=old.home AND owner=old.owner AND executor_id=old.executor_id);
    END;
    """
  end

  @spec inbox_columns() :: map()
  def inbox_columns do
    prior =
      ~w(cursor notice_id owner home executor_id task_id turn_id subject kind revision
         read_revision withdrawn updated_at)

    %{before: prior, after: prior ++ ~w(agent at), sql: inbox()}
  end

  @doc """
  What "Since you left" answers from: each notice's agent and time, the
  unseen notices under an index of their own, and for each computer `head`,
  the last change of its inbox, and `floor`, the last one whose notice is
  deleted. An app that applied less than the floor cannot be told what it
  missed.

  The notices from before hold no agent and no time and go, so the floor
  passes every place an app can hold. An alert `held` for an open session
  ends as its other deliveries do.
  """
  @spec inbox() :: String.t()
  def inbox do
    """
    ALTER TABLE coding_notices ADD COLUMN agent TEXT;
    ALTER TABLE coding_notices ADD COLUMN at INTEGER;
    CREATE TABLE coding_inbox (
      home TEXT NOT NULL, owner TEXT NOT NULL, executor_id TEXT NOT NULL,
      head INTEGER NOT NULL, floor INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY(home,owner,executor_id)
    );
    UPDATE sqlite_sequence SET seq=seq+1 WHERE name='coding_notice_heads' AND seq>0;
    INSERT INTO coding_inbox SELECT DISTINCT n.home,n.owner,n.executor_id,s.seq,s.seq
      FROM coding_notices n JOIN sqlite_sequence s ON s.name='coding_notice_heads';
    DELETE FROM coding_notice_delivery;
    DELETE FROM coding_notice_heads;
    DELETE FROM coding_notices;
    CREATE INDEX coding_unseen ON coding_notices(home,owner,executor_id,task_id,kind,at,cursor)
      WHERE withdrawn=0 AND read_revision<revision;
    CREATE INDEX coding_notices_by_age ON coding_notices(updated_at);
    DROP INDEX coding_notices_by_host;
    CREATE TRIGGER coding_inbox_head AFTER INSERT ON coding_notice_heads BEGIN
      INSERT INTO coding_inbox(home,owner,executor_id,head)
        SELECT home,owner,executor_id,new.seq FROM coding_notices WHERE notice_id=new.notice_id
        ON CONFLICT(home,owner,executor_id) DO UPDATE SET head=excluded.head;
    END;
    CREATE TRIGGER coding_inbox_floor BEFORE DELETE ON coding_notices BEGIN
      UPDATE coding_inbox SET floor=MAX(floor,
          (SELECT seq FROM coding_notice_heads WHERE notice_id=old.notice_id))
        WHERE home=old.home AND owner=old.owner AND executor_id=old.executor_id;
    END;
    DROP TRIGGER coding_notice_changed;
    CREATE TRIGGER coding_notice_changed AFTER UPDATE OF revision,read_revision,withdrawn ON coding_notices
      WHEN new.revision!=old.revision OR new.read_revision!=old.read_revision OR new.withdrawn!=old.withdrawn
    BEGIN
      DELETE FROM coding_notice_heads WHERE notice_id=new.notice_id;
      INSERT INTO coding_notice_heads(notice_id) VALUES(new.notice_id);
      UPDATE coding_notice_delivery SET next_attempt=NULL,lease=NULL,lease_until=NULL,
          error=NULLIF(error,'held')
        WHERE notice_id=old.notice_id AND revision=old.revision;
    END;
    """
  end

  @spec project_status_columns() :: map()
  def project_status_columns do
    prior = ~w(home owner project_id label revision destinations)
    %{before: prior, after: prior ++ ["recaps"], sql: project_status()}
  end

  @doc """
  What a project knows of its sessions: the recap each one gave, and whether
  the project keeps them (`recaps`). A session's recap goes with its project,
  with the switch, and with the project's last folder on that computer. The
  summaries a model wrote and what let it write them are gone.
  """
  @spec project_status() :: String.t()
  def project_status do
    """
    DROP TRIGGER coding_brief_remove;
    DROP TRIGGER coding_brief_destinations;
    DROP TRIGGER coding_invalidate_recall;
    DROP TABLE coding_brief_projects;
    DROP TABLE coding_brief_calls;
    ALTER TABLE coding_projects ADD COLUMN recaps INTEGER NOT NULL DEFAULT 1;
    CREATE TABLE coding_recaps (
      home TEXT NOT NULL, owner TEXT NOT NULL, executor_id TEXT NOT NULL, task_id TEXT NOT NULL,
      project_id TEXT NOT NULL, title TEXT NOT NULL, agent TEXT NOT NULL, branch TEXT,
      turn_at INTEGER NOT NULL, outcome TEXT, text TEXT, next_step TEXT,
      made_at INTEGER, covers INTEGER, PRIMARY KEY(home,owner,executor_id,task_id)
    );
    CREATE INDEX coding_recaps_by_project ON coding_recaps(home,owner,project_id,turn_at DESC);
    CREATE TRIGGER coding_recaps_removed AFTER DELETE ON coding_projects BEGIN
      DELETE FROM coding_recaps
        WHERE home=old.home AND owner=old.owner AND project_id=old.project_id;
    END;
    CREATE TRIGGER coding_recaps_kept AFTER UPDATE OF recaps,destinations ON coding_projects BEGIN
      DELETE FROM coding_recaps WHERE home=new.home AND owner=new.owner
        AND project_id=new.project_id AND (new.recaps=0 OR executor_id NOT IN
          (SELECT json_extract(value,'$.executor_id') FROM json_each(new.destinations)));
    END;
    """
  end

  @spec settled_columns() :: map()
  def settled_columns do
    prior = ~w(home owner executor_id task_id project_id title agent branch turn_at outcome text
               next_step made_at covers)

    %{before: prior, after: prior ++ ["settled"], sql: settled()}
  end

  @doc """
  What came out of a session, a line each, as its recaps brought them. A line
  is only ever added, so `line` says their order and names one for good. A
  recap's `settled` counts all it brought, also the ones no longer kept. They go
  with their session's recap.

  `coding_recap_drops` counts how often the home dropped the recaps a computer
  brought of a project: with the switch, with its last folder there, with the
  project, which comes back under the same ID. The computer is told the count,
  and starts afresh at another one (`Store.Recaps`).
  """
  @spec settled() :: String.t()
  def settled do
    """
    ALTER TABLE coding_recaps ADD COLUMN settled INTEGER NOT NULL DEFAULT 0;
    CREATE TABLE coding_settled (
      line INTEGER PRIMARY KEY AUTOINCREMENT, home TEXT NOT NULL, owner TEXT NOT NULL,
      executor_id TEXT NOT NULL, task_id TEXT NOT NULL, at INTEGER NOT NULL, text TEXT NOT NULL
    );
    CREATE INDEX coding_settled_by_session ON coding_settled(home,owner,executor_id,task_id,line);
    CREATE TRIGGER coding_settled_removed AFTER DELETE ON coding_recaps BEGIN
      DELETE FROM coding_settled WHERE home=old.home AND owner=old.owner
        AND executor_id=old.executor_id AND task_id=old.task_id;
    END;
    CREATE TABLE coding_recap_drops (
      home TEXT NOT NULL, owner TEXT NOT NULL, project_id TEXT NOT NULL, executor_id TEXT NOT NULL,
      drops INTEGER NOT NULL, PRIMARY KEY(home,owner,project_id,executor_id)
    );
    CREATE TRIGGER coding_recaps_dropped AFTER UPDATE OF recaps,destinations ON coding_projects BEGIN
      INSERT INTO coding_recap_drops(home,owner,project_id,executor_id,drops)
        SELECT DISTINCT old.home,old.owner,old.project_id,json_extract(value,'$.executor_id'),1
        FROM json_each(old.destinations) WHERE new.recaps=0 OR json_extract(value,'$.executor_id')
          NOT IN (SELECT json_extract(value,'$.executor_id') FROM json_each(new.destinations))
        ON CONFLICT DO UPDATE SET drops=drops+1;
    END;
    CREATE TRIGGER coding_recaps_dropped_whole AFTER DELETE ON coding_projects BEGIN
      INSERT INTO coding_recap_drops(home,owner,project_id,executor_id,drops)
        SELECT DISTINCT old.home,old.owner,old.project_id,json_extract(value,'$.executor_id'),1
        FROM json_each(old.destinations) WHERE true
        ON CONFLICT DO UPDATE SET drops=drops+1;
    END;
    """
  end

  @doc """
  The agent and the time each change of a session carries home. A change
  that still waits for its home gets both from its session, its turn, its
  question or its sign-in; one of a forgotten session, which is gone and whose
  own withdrawal waits behind it, takes any. Its ID follows its fields
  (`Store.Journal.identify/1`).
  """
  @spec change_facts() :: String.t()
  def change_facts do
    """
    ALTER TABLE coding_changes ADD COLUMN agent TEXT;
    ALTER TABLE coding_changes ADD COLUMN at INTEGER;
    UPDATE coding_changes SET agent=COALESCE(CASE WHEN kind='login' THEN substr(subject,7) END,
        (SELECT h.vendor FROM coding_tasks t JOIN coding_threads h ON h.thread_id=t.primary_thread
          WHERE t.task_id=coding_changes.task_id),'codex'),
      at=COALESCE(CASE kind
          WHEN 'result' THEN (SELECT ended_at FROM coding_turns WHERE turn_id=coding_changes.turn_id)
          WHEN 'request' THEN (SELECT opened_at FROM coding_questions
            WHERE decision_id=coding_changes.subject) END,created_at)
      WHERE kind IN ('result','request','login');
    """
  end

  @doc """
  What keeps two reads from growing with the list and with a session: the
  sessions last written to in a stretch of time (`Pages.lapse/3`), and a
  session's turns by the place each ended at (`Segments.turns/3`).
  """
  @spec read_indexes() :: String.t()
  def read_indexes do
    """
    CREATE INDEX coding_written ON coding_threads(observed_at);
    CREATE INDEX coding_turn_ends ON coding_turns(task_id,cursor_end) WHERE native_turn IS NOT NULL;
    """
  end

  @doc """
  The messages one session sends another (`Store.Messages`), each row for one
  message and its text only while it waits, and how many of them led to a turn
  or were sent by it since the owner's last word (`depth`). The sender is named as it was
  when it wrote, so a notice about a forgotten session still names it. A turn's
  `stopped` is the owner's Stop, which its outcome need not say: no message
  starts a session whose last turn has it.

  No row is tied to the sessions' own table: an engine that knows no messages
  can forget a session, and who waits for it is told by the next one that does
  (`Store.Messages.orphaned/1`). So a message also holds what the session it is
  for was called (`to_title`, `to_agent`).

  An answer or a notice whose own turn failed before the agent read it holds
  that turn's `seq` as `after_seq`: only a later turn takes it.

  A steer that Claude Code reads only once its agent's turn is over starts a
  further native turn in the same Fermix turn. `coding_turn_parts` holds the
  earlier ones by what history names them (`Segments.turns/3`), and
  `coding_turns.unread` the owner's steers the agent never read.
  """
  @spec messages() :: String.t()
  def messages do
    """
    CREATE TABLE coding_messages (
      message_id TEXT PRIMARY KEY, home TEXT NOT NULL, owner TEXT NOT NULL,
      from_task TEXT NOT NULL, from_turn TEXT, title TEXT NOT NULL, agent TEXT NOT NULL,
      project_id TEXT, to_task TEXT NOT NULL, to_title TEXT, to_agent TEXT,
      kind TEXT NOT NULL CHECK(kind IN ('message','answer','notice')),
      reply INTEGER NOT NULL DEFAULT 0, answers TEXT, depth INTEGER NOT NULL,
      binding TEXT NOT NULL, text TEXT,
      state TEXT NOT NULL CHECK(state IN ('waiting','reading','read','answered','returned')),
      refusal TEXT, read_turn TEXT, after_seq INTEGER, created_at INTEGER NOT NULL,
      read_at INTEGER, closed_at INTEGER
    );
    CREATE INDEX coding_messages_to ON coding_messages(to_task,state);
    CREATE INDEX coding_messages_from ON coding_messages(from_task,state);
    CREATE INDEX coding_messages_read ON coding_messages(read_turn) WHERE read_turn IS NOT NULL;
    ALTER TABLE coding_turns ADD COLUMN depth INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE coding_turns ADD COLUMN stopped INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE coding_turns ADD COLUMN unread TEXT;
    CREATE INDEX coding_turns_unread ON coding_turns(ended_at) WHERE unread IS NOT NULL;
    CREATE TABLE coding_turn_parts (
      task_id TEXT NOT NULL, ref TEXT NOT NULL,
      turn_id TEXT NOT NULL REFERENCES coding_turns ON DELETE CASCADE,
      observed_model TEXT, started_at INTEGER NOT NULL, ended_at INTEGER NOT NULL,
      PRIMARY KEY(task_id,ref)
    );
    CREATE INDEX coding_turn_parts_turn ON coding_turn_parts(turn_id);
    """
  end

  @spec stop_routes() :: String.t()
  def stop_routes do
    invalidate = """
    UPDATE coding_routes SET state='rejected',destination=NULL
      WHERE state='stop_pending' AND home=old.home AND owner=old.owner AND executor_id=old.executor_id
        AND json_extract(destination,'$.device')=old.device;
    """

    """
    CREATE INDEX IF NOT EXISTS coding_stops_by_executor ON coding_routes(home,owner,executor_id,created_at)
      WHERE state='stop_pending';
    CREATE TRIGGER IF NOT EXISTS coding_stop_unpair AFTER DELETE ON coding_devices BEGIN
      #{invalidate}
    END;
    CREATE TRIGGER IF NOT EXISTS coding_stop_replace AFTER UPDATE ON coding_devices
      WHEN new.pairing IS NOT old.pairing OR new.generation!=old.generation
        OR new.epoch IS NOT old.epoch OR new.binding_revision IS NOT old.binding_revision
    BEGIN
      #{invalidate}
    END;
    """
  end

  @spec recall_columns() :: map()
  def recall_columns do
    prior =
      ~w(home owner executor_id project_id binding_revision generation route_id dirty checked)

    # `project_status/0` drops the table.
    %{before: prior, after: prior ++ ["recall_generation"], later: [[]], sql: recall()}
  end

  @spec recall() :: String.t()
  def recall do
    """
    ALTER TABLE coding_brief_projects ADD COLUMN recall_generation INTEGER NOT NULL DEFAULT 0;
    CREATE TRIGGER coding_invalidate_recall AFTER UPDATE OF state ON coding_routes
    WHEN new.state IN ('accepted','unknown') AND new.origin IN
      ('coding_brief_correct','coding_brief_forget','coding_forget','coding_update','coding_ungrant')
    BEGIN
      UPDATE coding_brief_projects SET recall_generation=recall_generation+1
      WHERE home=new.home AND owner=new.owner AND executor_id=new.executor_id AND route_id IS NOT NULL;
    END;
    """
  end

  @spec sharing_columns() :: map()
  def sharing_columns do
    prior = ~w(home owner device executor_id generation continued_at)
    shared = prior ++ ~w(client epoch binding_revision)
    %{before: prior, after: shared, later: [shared ++ ["pairing"]], sql: sharing()}
  end

  @spec sharing() :: String.t()
  def sharing do
    """
    ALTER TABLE coding_devices ADD COLUMN client TEXT;
    ALTER TABLE coding_devices ADD COLUMN epoch INTEGER;
    ALTER TABLE coding_devices ADD COLUMN binding_revision INTEGER;
    CREATE TABLE coding_brief_projects (
      home TEXT NOT NULL,owner TEXT NOT NULL,executor_id TEXT NOT NULL,project_id TEXT NOT NULL,
      binding_revision INTEGER NOT NULL,generation INTEGER NOT NULL,route_id TEXT,
      dirty INTEGER NOT NULL DEFAULT 1,checked INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY(home,owner,executor_id,project_id)
    );
    CREATE TABLE coding_brief_calls (
      id TEXT PRIMARY KEY,started INTEGER NOT NULL,input INTEGER,output INTEGER
    );
    CREATE INDEX coding_brief_day ON coding_brief_calls(started);
    CREATE TRIGGER coding_brief_remove AFTER DELETE ON coding_projects BEGIN
      UPDATE coding_brief_projects SET route_id=NULL,generation=generation+1,dirty=1
      WHERE home=old.home AND owner=old.owner AND project_id=old.project_id AND route_id IS NOT NULL;
    END;
    CREATE TRIGGER coding_brief_destinations AFTER UPDATE OF destinations ON coding_projects
    WHEN old.destinations!=new.destinations BEGIN
      UPDATE coding_brief_projects SET route_id=NULL,generation=generation+1,dirty=1
      WHERE home=old.home AND owner=old.owner AND project_id=old.project_id AND route_id IS NOT NULL;
    END;
    """
  end

  @doc "A home ID exists independently of any healthy local execution machine."
  @spec routing() :: String.t()
  def routing do
    """
    CREATE TABLE coding_home (
      singleton INTEGER PRIMARY KEY CHECK(singleton=1), home TEXT NOT NULL
    );
    INSERT INTO coding_home VALUES(1,lower(hex(randomblob(16))));
    CREATE TABLE coding_defaults (
      home TEXT NOT NULL, owner TEXT NOT NULL, executor_id TEXT, revision INTEGER NOT NULL,
      PRIMARY KEY(home,owner)
    );
    """
  end

  @spec device() :: String.t()
  def device, do: @device

  @spec home() :: String.t()
  def home, do: @home
end
