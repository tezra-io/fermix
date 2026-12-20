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
  beside the failure word, NULL where it gave none.
  """
  @spec vendor_message() :: String.t()
  def vendor_message, do: "ALTER TABLE coding_turns ADD COLUMN vendor_message TEXT;"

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
  When Fermix last named a session in its CLI (`Executor.Rename`), in
  seconds; while a rename runs, when its deadline ends. The CLI's own write
  of the name before then is Fermix's, as a turn's own tail is. NULL for a
  session never renamed there.
  """
  @spec rename_marks() :: String.t()
  def rename_marks, do: "ALTER TABLE coding_tasks ADD COLUMN renamed_at INTEGER;"

  @doc """
  The Git state of a session's folder as the computer that runs it last read
  it (`Coding.Store.GitState`): JSON of its branch, short commit, count of
  changed files and linked worktree, NULL before the first read and for a
  folder outside Git.
  """
  @spec git_state() :: String.t()
  def git_state, do: "ALTER TABLE coding_tasks ADD COLUMN git TEXT;"

  @doc """
  Whether the other app that holds a session (`holder` external) sits at its
  prompt, working in none of it: 1 for a Claude session Claude Code's live
  list reports idle, 0 for any other hold.
  """
  @spec quiet_hold() :: String.t()
  def quiet_hold,
    do: "ALTER TABLE coding_threads ADD COLUMN quiet INTEGER NOT NULL DEFAULT 0;"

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

    %{before: prior, after: prior ++ ["recall_generation"], sql: recall()}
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
