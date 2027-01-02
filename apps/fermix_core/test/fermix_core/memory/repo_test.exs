defmodule FermixCore.Memory.RepoTest do
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Memory.Repo
  alias FermixCore.Resource.Registry

  defmodule ExitingRepo do
    use GenServer

    def start_link(opts) do
      GenServer.start_link(__MODULE__, :ok, name: Keyword.fetch!(opts, :name))
    end

    @impl true
    def init(:ok), do: {:ok, nil}

    @impl true
    def handle_call(:enabled?, _from, state) do
      {:stop, :normal, state}
    end
  end

  setup do
    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-memory-repo-#{unique}.db")
    repo_name = :"memory_repo_#{unique}"

    start_supervised!({Repo, name: repo_name, enabled: true, database_path: db_path})

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], fn path ->
        FermixTestSupport.SafeRm.rm(path)
      end)
    end)

    %{repo: repo_name, db_path: db_path}
  end

  test "opens sqlite, enables wal mode, and runs the base migration", %{repo: repo} do
    assert {:ok, "wal"} = Repo.journal_mode(server: repo)

    assert {:ok,
            [
              1,
              2,
              3,
              4,
              5,
              6,
              7,
              8,
              9,
              10,
              11,
              12,
              13,
              14,
              15,
              16,
              17,
              18,
              19,
              20,
              21,
              22,
              23,
              24,
              25,
              26,
              27,
              28,
              29,
              30,
              31,
              32,
              33,
              34,
              35,
              36,
              37,
              38,
              39,
              41,
              42,
              43,
              45,
              46,
              47,
              48,
              49,
              50,
              51,
              52,
              53,
              54,
              55,
              56,
              57,
              58,
              59,
              60,
              61,
              62,
              63,
              64,
              65,
              66,
              67,
              68,
              69,
              70,
              71,
              72,
              73,
              74,
              75,
              76,
              77,
              78,
              79,
              80,
              81,
              82,
              83,
              84,
              85,
              86,
              87,
              88,
              89,
              90,
              91
            ]} =
             Repo.migration_versions(server: repo)
  end

  # Once its supervisor reports the Repo stopped, the database is closed and
  # its WAL checkpointed. A connection left to its destructor closes after the
  # stop is reported, and checkpoints into whatever file is at the path by
  # then (an older copy put back in its place). The test holding a reference
  # to the connection stands in for that late destructor.
  test "a stopped Repo has closed its database, whoever still holds the connection",
       %{repo: repo, db_path: db_path} do
    %{conn: conn} = :sys.get_state(repo)
    assert File.exists?(db_path <> "-wal")

    :ok = stop_supervised!(Repo)

    refute File.exists?(db_path <> "-wal")
    assert {:error, _closed} = Sqlite3.execute(conn, "SELECT 1")
  end

  test "enabled_server returns nil when a named repo exits during lookup" do
    repo_name = :"exiting_repo_#{System.unique_integer([:positive])}"

    start_supervised!({ExitingRepo, name: repo_name})

    assert is_nil(Repo.enabled_server(repo_name))
  end

  test "rerunning migrations is idempotent", %{repo: repo} do
    assert :ok = Repo.migrate(server: repo)

    assert {:ok,
            [
              1,
              2,
              3,
              4,
              5,
              6,
              7,
              8,
              9,
              10,
              11,
              12,
              13,
              14,
              15,
              16,
              17,
              18,
              19,
              20,
              21,
              22,
              23,
              24,
              25,
              26,
              27,
              28,
              29,
              30,
              31,
              32,
              33,
              34,
              35,
              36,
              37,
              38,
              39,
              41,
              42,
              43,
              45,
              46,
              47,
              48,
              49,
              50,
              51,
              52,
              53,
              54,
              55,
              56,
              57,
              58,
              59,
              60,
              61,
              62,
              63,
              64,
              65,
              66,
              67,
              68,
              69,
              70,
              71,
              72,
              73,
              74,
              75,
              76,
              77,
              78,
              79,
              80,
              81,
              82,
              83,
              84,
              85,
              86,
              87,
              88,
              89,
              90,
              91
            ]} =
             Repo.migration_versions(server: repo)

    assert :ok = Repo.migrate(server: repo)

    assert {:ok,
            [
              1,
              2,
              3,
              4,
              5,
              6,
              7,
              8,
              9,
              10,
              11,
              12,
              13,
              14,
              15,
              16,
              17,
              18,
              19,
              20,
              21,
              22,
              23,
              24,
              25,
              26,
              27,
              28,
              29,
              30,
              31,
              32,
              33,
              34,
              35,
              36,
              37,
              38,
              39,
              41,
              42,
              43,
              45,
              46,
              47,
              48,
              49,
              50,
              51,
              52,
              53,
              54,
              55,
              56,
              57,
              58,
              59,
              60,
              61,
              62,
              63,
              64,
              65,
              66,
              67,
              68,
              69,
              70,
              71,
              72,
              73,
              74,
              75,
              76,
              77,
              78,
              79,
              80,
              81,
              82,
              83,
              84,
              85,
              86,
              87,
              88,
              89,
              90,
              91
            ]} =
             Repo.migration_versions(server: repo)
  end

  test "mobile client-message migration upgrades an existing v20 database", %{
    db_path: db_path,
    repo: repo
  } do
    with_raw_conn(db_path, fn conn ->
      assert :ok =
               Sqlite3.execute(conn, """
               DROP INDEX IF EXISTS idx_mobile_timeline_client_message;
               DELETE FROM schema_migrations WHERE version = 21;
               """)
    end)

    assert :ok = Repo.migrate(server: repo)

    with_raw_conn(db_path, fn conn ->
      assert {:ok, indexes} = sqlite_index_names(conn, "mobile_timeline")
      assert "idx_mobile_timeline_client_message" in indexes
    end)

    assert {:ok, versions} = Repo.migration_versions(server: repo)
    assert 21 in versions
  end

  test "mobile attempt-fence migration upgrades an existing v21 database", %{
    db_path: db_path,
    repo: repo
  } do
    with_raw_conn(db_path, fn conn ->
      assert :ok =
               Sqlite3.execute(conn, """
               DROP INDEX IF EXISTS idx_mobile_request_outputs;
               DROP INDEX IF EXISTS idx_mobile_client_requests_recovery;
               ALTER TABLE mobile_timeline DROP COLUMN request_client_msg_id;
               ALTER TABLE mobile_timeline DROP COLUMN request_attempt;
               ALTER TABLE mobile_timeline DROP COLUMN output_key;
               ALTER TABLE mobile_client_requests DROP COLUMN authenticated_device_id;
               ALTER TABLE mobile_client_requests DROP COLUMN runner_epoch;
               ALTER TABLE mobile_client_requests DROP COLUMN attempt;
               DELETE FROM schema_migrations WHERE version = 22;
               """)
    end)

    assert :ok = Repo.migrate(server: repo)

    with_raw_conn(db_path, fn conn ->
      assert {:ok, request_columns} = sqlite_column_names(conn, "mobile_client_requests")
      assert "authenticated_device_id" in request_columns
      assert "runner_epoch" in request_columns
      assert "attempt" in request_columns

      assert {:ok, timeline_columns} = sqlite_column_names(conn, "mobile_timeline")
      assert "request_attempt" in timeline_columns
      assert "output_key" in timeline_columns
    end)

    assert {:ok, versions} = Repo.migration_versions(server: repo)
    assert 22 in versions
  end

  test "fermix_md migration rewrites resource_path so rollback targets FERMIX.md", %{
    repo: repo,
    db_path: db_path
  } do
    dir = Path.join(System.tmp_dir!(), "fermix-md-rename-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)

    legacy_path = Path.join(dir, "AGENTS.md")
    fermix_path = Path.join(dir, "FERMIX.md")

    # Simulate a pre-rename install: an `agents_md` resource registered at the
    # legacy AGENTS.md path with two revisions, then drop the v8 marker so the
    # migration re-runs against the legacy rows on the next open.
    seed_legacy_agents_md(repo, legacy_path)
    drop_migration_version(db_path, 8)

    assert :ok = Repo.migrate(server: repo)

    selector = %{agent_id: "main", resource_type: "fermix_md", scope_id: "global"}
    assert {:ok, migrated} = Repo.get_resource(selector, server: repo)
    assert migrated.resource_path == fermix_path

    # BootstrapRename already moved the file: current content lives at FERMIX.md
    # and the legacy AGENTS.md is gone.
    File.write!(fermix_path, "rev-two")

    assert {:ok, rolled_back} = Registry.rollback("main", "fermix_md", "global", 1, repo: repo)
    assert rolled_back.revision == 3

    assert File.read!(fermix_path) == "rev-one"
    refute File.exists?(legacy_path)
  end

  test "taxonomy migration folds retired categories and tombstones episodes", %{
    repo: repo,
    db_path: db_path
  } do
    scope = %{agent_id: "main", owner_id: "default", scope_type: "owner", scope_id: "default"}

    seed = fn category, key, value ->
      {:ok, _} =
        Repo.upsert_memory(Map.merge(scope, %{category: category, key: key, value: value}),
          server: repo
        )
    end

    # Pre-taxonomy rows planted after v10 already ran at startup; drop the marker
    # so the next migrate re-applies the rewrite against these legacy categories.
    seed.("project", "stack", "elixir umbrella")
    seed.("environment", "os", "macos")
    seed.("instruction", "tone", "be terse")
    seed.("correction", "naming", "prefer flat names")
    seed.("episode", "last_run", "shipped the parser")

    drop_migration_version(db_path, 10)
    assert :ok = Repo.migrate(server: repo)

    live_keys = fn category ->
      {:ok, rows} =
        Repo.get_memories(Map.merge(scope, %{category: category, archived?: false}), server: repo)

      rows |> Enum.map(& &1.key) |> Enum.sort()
    end

    # project + environment fold into context; instruction + correction into directive.
    assert ["os", "stack"] = live_keys.("context")
    assert ["naming", "tone"] = live_keys.("directive")

    # The retired categories no longer name any live row.
    assert [] = live_keys.("project")
    assert [] = live_keys.("environment")
    assert [] = live_keys.("instruction")
    assert [] = live_keys.("correction")

    # episode is tombstoned, not deleted, and stamped by the migration.
    assert {:ok, [episode]} =
             Repo.get_memories(Map.merge(scope, %{category: "episode", archived?: true}),
               server: repo
             )

    assert episode.key == "last_run"
    assert episode.archived_by == "taxonomy_migration"
    assert episode.archive_reason == "retired_category:episode"
    refute is_nil(episode.archived_at)
  end

  test "resource migration creates required tables and indexes", %{db_path: db_path, repo: repo} do
    assert :ok = Repo.migrate(server: repo)

    assert {:ok, conn} = Sqlite3.open(db_path, mode: :readwrite)

    try do
      assert {:ok, tables} =
               sqlite_values(
                 conn,
                 "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN (?, ?)",
                 ["resources", "resource_revisions"]
               )

      assert Enum.sort(tables) == ["resource_revisions", "resources"]

      assert {:ok, resource_indexes} = sqlite_index_names(conn, "resources")
      assert "idx_resources_type_scope" in resource_indexes

      assert {:ok, revision_indexes} = sqlite_index_names(conn, "resource_revisions")

      assert "idx_revisions_latest" in revision_indexes
      assert "idx_revisions_resource_version" in revision_indexes
    after
      Sqlite3.close(conn)
    end
  end

  test "jobs migration creates registry tables and memory provenance columns", %{
    db_path: db_path,
    repo: repo
  } do
    assert :ok = Repo.migrate(server: repo)

    assert {:ok, conn} = Sqlite3.open(db_path, mode: :readwrite)

    try do
      assert {:ok, tables} =
               sqlite_values(
                 conn,
                 "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN (?, ?, ?)",
                 ["scheduled_jobs", "job_runs", "memory_sources"]
               )

      assert Enum.sort(tables) == ["job_runs", "memory_sources", "scheduled_jobs"]

      assert {:ok, columns} = sqlite_column_names(conn, "memories")
      assert "source_id" in columns
      assert "source_name" in columns
      assert "session_id" in columns
      assert "run_id" in columns
      assert "archived_at" in columns
      assert "archived_by" in columns
      assert "archive_reason" in columns

      assert {:ok, review_state_columns} = sqlite_column_names(conn, "memory_review_state")
      assert "last_reviewed_message_id" in review_state_columns
      assert "last_review_failed_at" in review_state_columns

      assert {:ok, job_columns} = sqlite_column_names(conn, "scheduled_jobs")
      assert "expires_at" in job_columns
    after
      Sqlite3.close(conn)
    end
  end

  test "harness-runs migration creates the ledger table and indexes", %{
    db_path: db_path,
    repo: repo
  } do
    assert :ok = Repo.migrate(server: repo)

    assert {:ok, conn} = Sqlite3.open(db_path, mode: :readwrite)

    try do
      assert {:ok, tables} =
               sqlite_values(
                 conn,
                 "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
                 ["harness_runs"]
               )

      assert tables == ["harness_runs"]

      assert {:ok, columns} = sqlite_column_names(conn, "harness_runs")

      for column <- [
            "id",
            "vendor",
            "rail",
            "status",
            "lock_roots_json",
            "worktree_root",
            "origin_kind",
            "origin_session_id",
            "delivery_status",
            "next_delivery_at",
            "task_id",
            "poll_deadline",
            "created_at",
            "completed_at"
          ] do
        assert column in columns
      end

      assert {:ok, indexes} = sqlite_index_names(conn, "harness_runs")
      assert "idx_harness_runs_status" in indexes
      assert "idx_harness_runs_delivery_status" in indexes
    after
      Sqlite3.close(conn)
    end
  end

  # M29 §17.4: `client_origin_json` is APPENDED by its own ALTER, never inserted
  # into the CREATE TABLE body. `harness_runs` is read positionally (`SELECT *`),
  # so a mid-body column would give a freshly created database a different column
  # order than a migrated one — a silent positional-read corruption on exactly the
  # rows a continuation depends on. The vendor-config columns (GAP3-1) follow the
  # same rule, appended after it by their own migration.
  test "client-origin and vendor-config migrations append their columns in order", %{
    db_path: db_path,
    repo: repo
  } do
    assert :ok = Repo.migrate(server: repo)

    assert {:ok, conn} = Sqlite3.open(db_path, mode: :readwrite)

    try do
      assert {:ok, fresh} = sqlite_column_names(conn, "harness_runs")

      assert Enum.take(fresh, -5) == [
               "continuation_depth",
               "client_origin_json",
               "vendor_config_json",
               "vendor_config_changes_json",
               "vendor_config_cleared_at"
             ]

      # Migration 46 adds the chain's parent links beside the runs, not to them:
      # an engine from before it still reads every `harness_runs` row after a
      # rollback, since those rows are read positionally.
      assert {:ok, links} = sqlite_column_names(conn, "harness_run_continuations")
      assert links == ["run_id", "continued_from_run_id"]
    after
      Sqlite3.close(conn)
    end
  end

  # The property the ALTER exists for, asserted as a comparison rather than by
  # inspection: a database that reached this column by migrating an older one must
  # end up with byte-identical column ORDER to a database created today.
  test "a migrated harness_runs has the same column order as a fresh one", %{
    db_path: db_path,
    repo: repo
  } do
    assert :ok = Repo.migrate(server: repo)
    assert {:ok, fresh} = with_raw_conn(db_path, &sqlite_column_names(&1, "harness_runs"))

    # Rewind to the pre-v14 shape and re-migrate: the columns are re-added by the
    # same ALTERs an existing operator database takes. A pre-v14 database predates
    # the v35 vendor-config columns too, so the rewind removes those as well.
    assert :ok = with_raw_conn(db_path, &drop_vendor_config_columns/1)
    drop_migration_version(db_path, 35)
    assert :ok = with_raw_conn(db_path, &drop_client_origin_column/1)
    drop_migration_version(db_path, 14)
    assert {:ok, rewound} = with_raw_conn(db_path, &sqlite_column_names(&1, "harness_runs"))
    refute "client_origin_json" in rewound
    refute "vendor_config_json" in rewound

    assert :ok = Repo.migrate(server: repo)
    assert {:ok, migrated} = with_raw_conn(db_path, &sqlite_column_names(&1, "harness_runs"))
    assert migrated == fresh
  end

  test "trust-check migration rewrites post-v7 core rows to operator", %{
    repo: repo,
    db_path: db_path
  } do
    assert :ok = Repo.migrate(server: repo)

    # Reconstruct a pre-v11 row minted with the old 'core' default (post-v7):
    # rebuild the table to its unchecked, DEFAULT 'core' shape, insert a
    # defaulted-trust row, and drop the v11 marker so the next migrate re-runs
    # the rebuild against the legacy row (the rollback-binary shape).
    seed_legacy_core_job(db_path, "legacy_core_job")
    drop_migration_version(db_path, 11)

    assert :ok = Repo.migrate(server: repo)

    assert {:ok, job} = Repo.get_scheduled_job("legacy_core_job", server: repo)
    assert job.created_by_trust == "operator"
  end

  test "trust-check migration enforces the trust vocabulary at the schema", %{
    repo: repo,
    db_path: db_path
  } do
    assert :ok = Repo.migrate(server: repo)

    assert {:ok, conn} = Sqlite3.open(db_path, mode: :readwrite)

    try do
      # The retired 'core' value fails the CHECK constraint.
      assert {:error, _core} = insert_scheduled_job_trust(conn, "constraint_core", "core")

      # Omitting the column fails NOT NULL — the default was dropped.
      assert {:error, _missing} = insert_scheduled_job_trust(conn, "constraint_missing", :omit)

      # The live vocabulary still inserts.
      assert :ok = insert_scheduled_job_trust(conn, "constraint_guest", "guest")
    after
      Sqlite3.close(conn)
    end
  end

  test "supports resource registry and revision queries through the repo API", %{repo: repo} do
    resource = %{
      agent_id: "main",
      resource_type: "fermix_md",
      scope_id: "global",
      current_revision: 0,
      resource_path: "/tmp/FERMIX.md"
    }

    assert {:ok, registered} = Repo.upsert_resource(resource, server: repo)
    assert registered.current_revision == 0
    assert registered.resource_path == "/tmp/FERMIX.md"

    revision = %{
      agent_id: "main",
      resource_type: "fermix_md",
      scope_id: "global",
      revision: 1,
      parent_revision: nil,
      content_hash: String.duplicate("a", 64),
      content: "hello",
      byte_size: 5,
      mutation_source: "seed",
      provenance: %{"trigger" => "seed"}
    }

    assert {:ok, inserted} = Repo.insert_revision(revision, server: repo)
    assert inserted.revision == 1
    assert inserted.provenance == %{"trigger" => "seed"}

    assert {:ok, _resource} =
             Repo.upsert_resource(%{resource | current_revision: 1}, server: repo)

    assert {:ok, stored} = Repo.get_resource(resource, server: repo)
    assert stored.current_revision == 1

    assert {:ok, latest} = Repo.get_latest_revision(resource, server: repo)
    assert latest.id == inserted.id

    assert {:ok, fetched} = Repo.get_revision(Map.put(resource, :revision, 1), server: repo)
    assert fetched.content == "hello"

    assert {:ok, [history]} = Repo.list_revisions(resource, server: repo)
    assert history.revision == 1

    assert {:ok, 1} = Repo.revision_count(resource, server: repo)
  end

  test "scheduled jobs require an existing memory source", %{repo: repo} do
    refute match?(
             {:ok, _job},
             Repo.upsert_scheduled_job(scheduled_job_attrs(), server: repo)
           )

    assert {:error, :not_found} = Repo.get_scheduled_job("daily_digest", server: repo)
  end

  test "create_job_with_source rolls both rows back when job insert fails", %{repo: repo} do
    source = memory_source_attrs(%{id: "job:atomic_failure"})
    job = scheduled_job_attrs(%{memory_source_id: "job:missing_source"})

    refute match?(
             {:ok, _job},
             Repo.create_job_with_source(job, source, server: repo)
           )

    assert {:error, :not_found} = Repo.get_scheduled_job("daily_digest", server: repo)
    assert {:error, :not_found} = Repo.get_memory_source("job:atomic_failure", server: repo)
  end

  test "normalizing a scheduled job requires created_by_trust", %{repo: repo} do
    attrs = Map.delete(scheduled_job_attrs(), :created_by_trust)

    # The schema-layer normalize asserts the key (no silent default) — a
    # missing trust raises inside the repo rather than persisting a defaulted
    # row, so the caller sees a loud exit.
    assert catch_exit(Repo.upsert_scheduled_job(attrs, server: repo))
  end

  test "supports message CRUD through the repo API", %{repo: repo} do
    attrs = %{
      agent_id: "main",
      owner_id: "default",
      channel: "telegram",
      chat_id: "chat-1",
      thread_scope: "root",
      sender: "alice",
      role: "user",
      kind: "chat_message",
      content: "hello world",
      metadata: %{"source" => "test"}
    }

    assert {:ok, inserted} = Repo.insert_message(attrs, server: repo)
    assert inserted.id > 0
    assert inserted.metadata == %{"source" => "test"}

    selector = %{
      agent_id: "main",
      channel: "telegram",
      chat_id: "chat-1",
      thread_scope: "root"
    }

    assert {:ok, 1} = Repo.message_count(selector, server: repo)
    assert {:ok, [stored]} = Repo.get_messages(selector, server: repo)
    assert stored.id == inserted.id
    assert stored.sender == "alice"
    assert stored.content == "hello world"

    assert :ok = Repo.delete_messages(selector, server: repo)
    assert {:ok, 0} = Repo.message_count(selector, server: repo)
    assert {:ok, []} = Repo.get_messages(selector, server: repo)
  end

  # What a conversation's load reads: every row, where an integer limit still
  # reads the newest that many; both oldest first.
  test "reads a conversation's newest messages, or every one with no limit", %{repo: repo} do
    selector = %{agent_id: "main", channel: "telegram", chat_id: "chat-all", thread_scope: "root"}

    for {content, second} <- [{"Ferry at 07:40?", 1}, {"Yes, pier two.", 2}, {"Thanks.", 3}] do
      {:ok, _row} =
        Repo.insert_message(
          Map.merge(selector, %{
            owner_id: "default",
            sender: "alice",
            role: "user",
            kind: "chat_message",
            content: content,
            created_at: DateTime.add(~U[2026-03-14 09:00:00Z], second, :second)
          }),
          server: repo
        )
    end

    assert {:ok, newest} = Repo.get_messages(selector, limit: 2, server: repo)
    assert Enum.map(newest, & &1.content) == ["Yes, pier two.", "Thanks."]

    assert {:ok, every} = Repo.get_messages(selector, limit: :infinity, server: repo)
    assert Enum.map(every, & &1.content) == ["Ferry at 07:40?", "Yes, pier two.", "Thanks."]
  end

  test "requires conversation scope when fetching messages", %{repo: repo} do
    assert {:error, {:missing_required_message_selector_key, :agent_id}} =
             Repo.get_messages(%{}, server: repo)
  end

  test "supports memory upsert, lookup, listing, and delete", %{repo: repo} do
    attrs = %{
      agent_id: "main",
      owner_id: "default",
      scope_type: "conversation",
      scope_id: "telegram:chat-1:root",
      category: "preference",
      key: "language",
      value: "en"
    }

    assert {:ok, first} = Repo.upsert_memory(attrs, server: repo)
    assert first.value == "en"

    assert {:ok, updated} =
             Repo.upsert_memory(Map.merge(attrs, %{value: "fr", confidence: 0.9}), server: repo)

    assert updated.id == first.id
    assert updated.value == "fr"
    assert updated.confidence == 0.9

    selector = %{
      agent_id: "main",
      owner_id: "default",
      scope_type: "conversation",
      scope_id: "telegram:chat-1:root",
      key: "language"
    }

    assert {:ok, stored} = Repo.get_memory(selector, server: repo)
    assert stored.value == "fr"

    assert {:ok, [memory]} =
             Repo.get_memories(
               %{
                 agent_id: "main",
                 owner_id: "default",
                 scope_type: "conversation",
                 scope_id: "telegram:chat-1:root"
               },
               server: repo
             )

    assert memory.id == updated.id

    assert :ok = Repo.delete_memory(selector, server: repo)
    assert {:error, :not_found} = Repo.get_memory(selector, server: repo)
  end

  test "archives and restores memories by exact row id", %{repo: repo} do
    attrs = %{
      agent_id: "main",
      owner_id: "default",
      scope_type: "owner",
      scope_id: "default",
      category: "preference",
      key: "editor",
      value: "helix"
    }

    assert {:ok, memory} = Repo.upsert_memory(attrs, server: repo)

    assert {:ok, archived} =
             Repo.archive_memory(
               %{id: memory.id, agent_id: "main", owner_id: "default", archived?: false},
               "memory_reviewer",
               "superseded",
               ~U[2026-05-27 10:00:00Z],
               server: repo
             )

    assert archived.id == memory.id
    assert archived.archived_by == "memory_reviewer"
    assert archived.archive_reason == "superseded"

    assert {:ok, []} =
             Repo.get_memories(%{agent_id: "main", owner_id: "default", archived?: false},
               server: repo
             )

    assert {:ok, restored} = Repo.restore_memory(memory.id, server: repo)
    assert restored.archived_at == nil
    assert restored.archived_by == nil
  end

  test "tracks review state with success and failure pointer semantics", %{repo: repo} do
    selector = %{
      agent_id: "main",
      owner_id: "default",
      channel: "telegram",
      chat_id: "chat-1",
      thread_scope: "root"
    }

    assert {:ok, claimed} =
             Repo.claim_memory_review(selector, ~U[2026-05-27 10:00:00Z], 60_000, server: repo)

    assert DateTime.compare(claimed.last_review_started_at, ~U[2026-05-27 10:00:00Z]) == :eq

    assert {:error, :concurrent_run} =
             Repo.claim_memory_review(selector, ~U[2026-05-27 10:00:01Z], 60_000, server: repo)

    assert {:ok, failed} =
             Repo.fail_memory_review(selector, ~U[2026-05-27 10:01:00Z], server: repo)

    assert failed.last_reviewed_message_id == nil
    assert failed.failure_count == 1
    assert failed.last_review_status == "failed"

    assert {:ok, _claimed} =
             Repo.claim_memory_review(selector, ~U[2026-05-27 10:07:00Z], 60_000, server: repo)

    assert {:ok, completed} =
             Repo.complete_memory_review(selector, :ok, 42, ~U[2026-05-27 10:07:10Z],
               server: repo
             )

    assert completed.last_reviewed_message_id == 42
    assert completed.failure_count == 0
    assert completed.last_review_failed_at == nil
  end

  test "skill_usage upserts count views and runs per skill", %{repo: repo} do
    assert {:error, :not_found} = Repo.get_skill_usage("invoice_chase", server: repo)

    assert :ok =
             Repo.record_skill_usage("invoice_chase", :view, ~U[2026-07-01 10:00:00Z],
               server: repo
             )

    assert :ok =
             Repo.record_skill_usage("invoice_chase", :run, ~U[2026-07-02 11:00:00Z],
               server: repo
             )

    assert :ok =
             Repo.record_skill_usage("invoice_chase", :run, ~U[2026-07-03 12:00:00Z],
               server: repo
             )

    assert {:ok, usage} = Repo.get_skill_usage("invoice_chase", server: repo)
    assert usage.skill_name == "invoice_chase"
    assert usage.views == 1
    assert usage.runs == 2
    assert DateTime.compare(usage.last_used_at, ~U[2026-07-03 12:00:00Z]) == :eq
  end

  test "skill_usage lists one bounded row per skill, sorted by name", %{repo: repo} do
    assert {:ok, []} = Repo.list_skill_usage(server: repo)

    assert :ok = Repo.record_skill_usage("zeta", :run, ~U[2026-07-01 10:00:00Z], server: repo)
    assert :ok = Repo.record_skill_usage("alpha", :view, ~U[2026-07-01 10:01:00Z], server: repo)
    assert :ok = Repo.record_skill_usage("alpha", :view, ~U[2026-07-01 10:02:00Z], server: repo)

    assert {:ok, [alpha, zeta]} = Repo.list_skill_usage(server: repo)
    assert alpha.skill_name == "alpha"
    assert alpha.views == 2
    assert alpha.runs == 0
    assert zeta.skill_name == "zeta"
    assert zeta.runs == 1
  end

  test "skill_curation state initializes idle once and claims exclusively", %{repo: repo} do
    now = ~U[2026-07-01 10:00:00Z]

    assert {:ok, state} = Repo.ensure_skill_curation_state(now, server: repo)
    assert state.status == "idle"
    assert DateTime.compare(state.last_cycle_at, now) == :eq

    # Re-ensuring never resets the cadence clock.
    assert {:ok, state} =
             Repo.ensure_skill_curation_state(~U[2026-07-02 10:00:00Z], server: repo)

    assert DateTime.compare(state.last_cycle_at, now) == :eq

    assert {:ok, claimed} =
             Repo.claim_skill_curation_cycle(~U[2026-07-16 10:00:00Z], 3_600_000, server: repo)

    assert claimed.status == "running"

    assert {:error, :concurrent_run} =
             Repo.claim_skill_curation_cycle(~U[2026-07-16 10:30:00Z], 3_600_000, server: repo)
  end

  test "skill_curation stale running claim is reclaimed and recorded", %{repo: repo} do
    assert {:ok, _} = Repo.ensure_skill_curation_state(~U[2026-07-01 10:00:00Z], server: repo)

    assert {:ok, _} =
             Repo.claim_skill_curation_cycle(~U[2026-07-16 10:00:00Z], 3_600_000, server: repo)

    # More than the stale window later (daemon was killed mid-cycle) the claim
    # is taken over and the abandoned attempt shows up in last_status.
    assert {:ok, reclaimed} =
             Repo.claim_skill_curation_cycle(~U[2026-07-16 11:30:00Z], 3_600_000, server: repo)

    assert reclaimed.status == "running"
    assert reclaimed.last_status == "error:stale_claim"
    assert DateTime.compare(reclaimed.claimed_at, ~U[2026-07-16 11:30:00Z]) == :eq
  end

  test "skill_curation state updates are allowlisted", %{repo: repo} do
    assert {:ok, _} = Repo.ensure_skill_curation_state(~U[2026-07-01 10:00:00Z], server: repo)

    assert {:ok, updated} =
             Repo.update_skill_curation_state(
               %{status: "idle", last_status: "ok", retry_at: nil},
               ~U[2026-07-16 12:00:00Z],
               server: repo
             )

    assert updated.status == "idle"
    assert updated.last_status == "ok"
    assert updated.retry_at == nil

    assert_raise ArgumentError, ~r/unknown skill_curation_state column/, fn ->
      Repo.update_skill_curation_state(%{nonsense: 1}, ~U[2026-07-16 12:00:00Z], server: repo)
    end
  end

  test "skill_curation proposals round-trip with guarded transitions", %{repo: repo} do
    attrs = %{
      token: "TOK00001",
      cycle_session_id: "skill_curation:abc",
      kind: "new_skill",
      skill_name: "invoice_chase",
      task_signature: "chase unpaid invoices",
      summary: "Proposal text",
      outline_json: ~s(["step one"]),
      evidence_json: ~s([{"ref":"m1"}]),
      status: "pending",
      created_at: ~U[2026-07-01 10:00:00Z]
    }

    assert {:ok, row} = Repo.insert_skill_curation_proposal(attrs, server: repo)
    assert row.token == "TOK00001"
    assert row.status == "pending"
    assert row.deferred_cycles == 0

    assert {:ok, approved} =
             Repo.transition_skill_curation_proposal(
               "TOK00001",
               "pending",
               "approved",
               %{origin_channel: "telegram", origin_chat_id: "42"},
               ~U[2026-07-02 10:00:00Z],
               server: repo
             )

    assert approved.status == "approved"
    assert approved.origin_channel == "telegram"
    assert DateTime.compare(approved.actioned_at, ~U[2026-07-02 10:00:00Z]) == :eq

    # Single-use: the second identical action refuses with the actual status.
    assert {:error, {:invalid_status, "approved"}} =
             Repo.transition_skill_curation_proposal(
               "TOK00001",
               "pending",
               "approved",
               %{},
               ~U[2026-07-02 10:01:00Z],
               server: repo
             )

    assert {:error, :not_found} =
             Repo.transition_skill_curation_proposal(
               "NOPE",
               "pending",
               "approved",
               %{},
               ~U[2026-07-02 10:01:00Z],
               server: repo
             )
  end

  test "skill_curation sweep expires aged pending and over-deferred rows", %{repo: repo} do
    insert = fn token, status, created_at ->
      {:ok, _} =
        Repo.insert_skill_curation_proposal(
          %{
            token: token,
            cycle_session_id: "skill_curation:abc",
            kind: "new_skill",
            skill_name: "skill_#{token}",
            task_signature: "sig_#{token}",
            summary: "text",
            status: status,
            created_at: created_at
          },
          server: repo
        )
    end

    now = ~U[2026-07-20 10:00:00Z]
    insert.("OLDPEND1", "pending", ~U[2026-07-01 10:00:00Z])
    insert.("NEWPEND1", "pending", ~U[2026-07-19 10:00:00Z])
    insert.("DEFER001", "deferred", ~U[2026-07-01 10:00:00Z])

    assert {:ok, %{expired_pending: 1, expired_deferred: 0}} =
             Repo.sweep_skill_curation_proposals(now, 15, 2, server: repo)

    assert {:ok, old_pending} = Repo.get_skill_curation_proposal("OLDPEND1", server: repo)
    assert old_pending.status == "expired"

    assert {:ok, new_pending} = Repo.get_skill_curation_proposal("NEWPEND1", server: repo)
    assert new_pending.status == "pending"

    assert {:ok, deferred} = Repo.get_skill_curation_proposal("DEFER001", server: repo)
    assert deferred.status == "deferred"
    assert deferred.deferred_cycles == 1

    # Two more sweeps: the deferred row ages past its delivery opportunities.
    assert {:ok, _} = Repo.sweep_skill_curation_proposals(now, 15, 2, server: repo)

    assert {:ok, %{expired_deferred: 1}} =
             Repo.sweep_skill_curation_proposals(now, 15, 2, server: repo)

    assert {:ok, aged_out} = Repo.get_skill_curation_proposal("DEFER001", server: repo)
    assert aged_out.status == "expired"
  end

  test "skill_curation ledger enforces unique names and allowlisted updates", %{repo: repo} do
    attrs = %{
      skill_name: "invoice_chase",
      task_signature: "chase unpaid invoices",
      status: "creating",
      created_proposal_id: 1,
      created_at: ~U[2026-07-01 10:00:00Z]
    }

    assert {:ok, row} = Repo.insert_skill_curation_ledger(attrs, server: repo)
    assert row.status == "creating"

    assert {:error, _unique} = Repo.insert_skill_curation_ledger(attrs, server: repo)

    assert {:ok, active} =
             Repo.update_skill_curation_ledger("invoice_chase", %{status: "active"}, server: repo)

    assert active.status == "active"

    assert {:error, :not_found} =
             Repo.update_skill_curation_ledger("ghost", %{status: "active"}, server: repo)

    assert {:ok, [listed]} = Repo.list_skill_curation_ledger(%{status: "active"}, server: repo)
    assert listed.skill_name == "invoice_chase"

    assert :ok = Repo.delete_skill_curation_ledger("invoice_chase", server: repo)
    assert {:error, :not_found} = Repo.get_skill_curation_ledger("invoice_chase", server: repo)
  end

  test "fetches new user messages by owner and monotonic id", %{repo: repo} do
    base = %{
      agent_id: "main",
      channel: "telegram",
      chat_id: "chat-1",
      thread_scope: "root",
      sender: "alice",
      kind: "chat_message",
      content: "ignored"
    }

    assert {:ok, first} =
             Repo.insert_message(Map.merge(base, %{owner_id: "owner-a", role: "user"}),
               server: repo
             )

    assert {:ok, _assistant} =
             Repo.insert_message(
               Map.merge(base, %{owner_id: "owner-a", role: "assistant", content: "reply"}),
               server: repo
             )

    assert {:ok, second} =
             Repo.insert_message(
               Map.merge(base, %{owner_id: "owner-a", role: "user", content: "next"}),
               server: repo
             )

    assert {:ok, _other_owner} =
             Repo.insert_message(Map.merge(base, %{owner_id: "owner-b", role: "user"}),
               server: repo
             )

    selector = %{
      agent_id: "main",
      owner_id: "owner-a",
      channel: "telegram",
      chat_id: "chat-1",
      thread_scope: "root"
    }

    assert {:ok, [message]} = Repo.get_user_messages_after(selector, first.id, 10, server: repo)
    assert message.id == second.id
  end

  test "persists memory source provenance fields", %{repo: repo} do
    attrs = %{
      agent_id: "job:daily_digest",
      owner_id: "default",
      scope_type: "job",
      scope_id: "job:daily_digest",
      category: "summary",
      key: "latest",
      value: "Daily digest output",
      source_id: "job:daily_digest",
      source_type: "scheduled_job",
      source_name: "Daily Digest",
      source_description: "Runs every morning.",
      session_id: "cron_daily_digest_20260502_080000",
      run_id: "run_1"
    }

    assert {:ok, stored} = Repo.upsert_memory(attrs, server: repo)
    assert stored.source_id == "job:daily_digest"
    assert stored.source_name == "Daily Digest"
    assert stored.session_id == "cron_daily_digest_20260502_080000"
    assert stored.run_id == "run_1"

    assert {:ok, [match]} =
             Repo.search_memories(
               "digest",
               selector: %{source_id: "job:daily_digest"},
               server: repo
             )

    assert match.source_type == "scheduled_job"
    assert match.source_description == "Runs every morning."
  end

  test "supports explicit bulk memory deletes by selector", %{repo: repo} do
    base_attrs = %{
      agent_id: "main",
      owner_id: "default",
      scope_type: "conversation",
      scope_id: "telegram:chat-bulk:root",
      category: "preference",
      value: "stored"
    }

    assert {:ok, _memory} =
             Repo.upsert_memory(Map.put(base_attrs, :key, "language"), server: repo)

    assert {:ok, _memory} =
             Repo.upsert_memory(Map.put(base_attrs, :key, "timezone"), server: repo)

    selector = %{
      agent_id: "main",
      owner_id: "default",
      scope_type: "conversation",
      scope_id: "telegram:chat-bulk:root"
    }

    assert {:error, {:missing_required_memory_selector_key, :key}} =
             Repo.delete_memory(selector, server: repo)

    assert :ok = Repo.delete_memories(selector, server: repo)
    assert {:ok, []} = Repo.get_memories(selector, server: repo)
  end

  test "keeps memory fts results in sync across upserts and deletes", %{repo: repo} do
    attrs = %{
      agent_id: "main",
      owner_id: "default",
      scope_type: "conversation",
      scope_id: "telegram:chat-search:root",
      category: "preference",
      key: "timezone",
      value: "UTC timezone preference"
    }

    assert {:ok, inserted} = Repo.upsert_memory(attrs, server: repo)

    assert {:ok, [match]} =
             Repo.search_memories(
               "utc",
               selector: %{
                 agent_id: "main",
                 owner_id: "default",
                 scope_type: "conversation",
                 scope_id: "telegram:chat-search:root"
               },
               server: repo
             )

    assert match.id == inserted.id
    assert match.key == "timezone"
    assert is_float(match.rank)

    assert {:ok, _updated} =
             Repo.upsert_memory(Map.put(attrs, :value, "calendar preference"), server: repo)

    assert {:ok, []} =
             Repo.search_memories(
               "utc",
               selector: %{
                 agent_id: "main",
                 owner_id: "default",
                 scope_type: "conversation",
                 scope_id: "telegram:chat-search:root"
               },
               server: repo
             )

    assert {:ok, [updated]} =
             Repo.search_memories(
               "calendar",
               selector: %{
                 agent_id: "main",
                 owner_id: "default",
                 scope_type: "conversation",
                 scope_id: "telegram:chat-search:root"
               },
               server: repo
             )

    assert updated.id == inserted.id

    assert :ok =
             Repo.delete_memory(
               %{
                 agent_id: "main",
                 owner_id: "default",
                 scope_type: "conversation",
                 scope_id: "telegram:chat-search:root",
                 key: "timezone"
               },
               server: repo
             )

    assert {:ok, []} =
             Repo.search_memories(
               "calendar",
               selector: %{
                 agent_id: "main",
                 owner_id: "default",
                 scope_type: "conversation",
                 scope_id: "telegram:chat-search:root"
               },
               server: repo
             )
  end

  test "keeps message fts results in sync across inserts and deletes", %{repo: repo} do
    attrs = %{
      agent_id: "main",
      owner_id: "default",
      channel: "telegram",
      chat_id: "chat-search",
      thread_scope: "root",
      sender: "alice",
      role: "user",
      kind: "chat_message",
      content: "timezone preferences came up in chat"
    }

    assert {:ok, inserted} = Repo.insert_message(attrs, server: repo)

    assert {:ok, [match]} =
             Repo.search_messages(
               "timezone",
               selector: %{
                 agent_id: "main",
                 owner_id: "default",
                 channel: "telegram",
                 chat_id: "chat-search",
                 thread_scope: "root"
               },
               server: repo
             )

    assert match.id == inserted.id
    assert match.content =~ "timezone"
    assert is_float(match.rank)

    assert :ok =
             Repo.delete_messages(
               %{
                 agent_id: "main",
                 channel: "telegram",
                 chat_id: "chat-search",
                 thread_scope: "root"
               },
               server: repo
             )

    assert {:ok, []} =
             Repo.search_messages(
               "timezone",
               selector: %{
                 agent_id: "main",
                 owner_id: "default",
                 channel: "telegram",
                 chat_id: "chat-search",
                 thread_scope: "root"
               },
               server: repo
             )
  end

  test "a search term is words, never FTS syntax", %{repo: repo} do
    assert {:ok, message} =
             Repo.insert_message(
               %{
                 agent_id: "main",
                 owner_id: "default",
                 channel: "telegram",
                 chat_id: "chat-fts-words",
                 thread_scope: "root",
                 sender: "alice",
                 role: "user",
                 kind: "chat_message",
                 content: "the follow-up check-in is booked for Thursday"
               },
               server: repo
             )

    assert {:ok, memory} =
             Repo.upsert_memory(
               %{
                 agent_id: "main",
                 owner_id: "default",
                 scope_type: "conversation",
                 scope_id: "telegram:chat-fts-words:root",
                 category: "fact",
                 key: "dentist",
                 value: "dentist follow-up after the crown"
               },
               server: repo
             )

    messages = [selector: %{agent_id: "main", chat_id: "chat-fts-words"}, server: repo]

    memories = [
      selector: %{agent_id: "main", scope_id: "telegram:chat-fts-words:root"},
      server: repo
    ]

    for term <- ["follow-up", "check-in", "follow-up booked", ~s(booked")] do
      assert {:ok, [%{id: id}]} = Repo.search_messages(term, messages), term
      assert id == message.id
    end

    assert {:ok, [%{id: id}]} = Repo.search_memories("follow-up", memories)
    assert id == memory.id

    # An operator, a column filter or NEAR( is a literal word the row does not hold.
    for term <- ["booked OR pancakes", "content:booked", "NEAR(follow booked)"] do
      assert {:ok, []} = Repo.search_messages(term, messages), term
    end

    assert {:error, :empty_query} = Repo.search_messages("-- ***", messages)
    assert {:error, :empty_query} = Repo.search_memories("***", memories)
  end

  defp seed_legacy_agents_md(repo, legacy_path) do
    base = %{agent_id: "main", resource_type: "agents_md", scope_id: "global"}

    {:ok, _} =
      Repo.upsert_resource(Map.merge(base, %{current_revision: 0, resource_path: legacy_path}),
        server: repo
      )

    Enum.each([{1, "rev-one", nil}, {2, "rev-two", 1}], fn {revision, content, parent} ->
      {:ok, _} =
        Repo.insert_revision(
          Map.merge(base, %{
            revision: revision,
            parent_revision: parent,
            content_hash: sha256_hex(content),
            content: content,
            byte_size: byte_size(content),
            mutation_source: "seed",
            provenance: %{"trigger" => "seed"}
          }),
          server: repo
        )
    end)

    {:ok, _} =
      Repo.upsert_resource(Map.merge(base, %{current_revision: 2, resource_path: legacy_path}),
        server: repo
      )
  end

  defp with_raw_conn(db_path, fun) do
    {:ok, conn} = Sqlite3.open(db_path, mode: :readwrite)
    :ok = Sqlite3.execute(conn, "PRAGMA busy_timeout = 2000;")

    try do
      fun.(conn)
    after
      Sqlite3.close(conn)
    end
  end

  defp drop_client_origin_column(conn) do
    Sqlite3.execute(conn, "ALTER TABLE harness_runs DROP COLUMN client_origin_json;")
  end

  defp drop_vendor_config_columns(conn) do
    Sqlite3.execute(conn, """
    ALTER TABLE harness_runs DROP COLUMN vendor_config_json;
    ALTER TABLE harness_runs DROP COLUMN vendor_config_changes_json;
    ALTER TABLE harness_runs DROP COLUMN vendor_config_cleared_at;
    """)
  end

  defp drop_migration_version(db_path, version) do
    {:ok, conn} = Sqlite3.open(db_path, mode: :readwrite)
    :ok = Sqlite3.execute(conn, "PRAGMA busy_timeout = 2000;")
    :ok = Sqlite3.execute(conn, "DELETE FROM schema_migrations WHERE version = #{version};")
    :ok = Sqlite3.close(conn)
  end

  # Rebuild scheduled_jobs into its pre-v11 shape (no CHECK, created_by_trust
  # DEFAULT 'core') and insert a row that inherits that default — a raw
  # connection has foreign keys off, so dropping the checked table does not
  # cascade and the memory_source_id reference is not enforced.
  defp seed_legacy_core_job(db_path, id) do
    {:ok, conn} = Sqlite3.open(db_path, mode: :readwrite)
    :ok = Sqlite3.execute(conn, "PRAGMA busy_timeout = 2000;")

    :ok =
      Sqlite3.execute(conn, """
      DROP TABLE scheduled_jobs;
      #{legacy_scheduled_jobs_ddl()}
      INSERT INTO scheduled_jobs
        (id, name, schedule_kind, schedule_expr, timezone, task_prompt, memory_source_id)
      VALUES
        ('#{id}', 'Legacy', 'interval', 'every 15 minutes', 'UTC', 'Run.', 'job:#{id}');
      """)

    :ok = Sqlite3.close(conn)
  end

  defp insert_scheduled_job_trust(conn, id, :omit) do
    Sqlite3.execute(conn, """
    INSERT INTO scheduled_jobs
      (id, name, schedule_kind, schedule_expr, timezone, task_prompt, memory_source_id)
    VALUES ('#{id}', 'X', 'interval', 'every 15 minutes', 'UTC', 'Run.', 'job:#{id}');
    """)
  end

  defp insert_scheduled_job_trust(conn, id, trust) do
    Sqlite3.execute(conn, """
    INSERT INTO scheduled_jobs
      (id, name, schedule_kind, schedule_expr, timezone, task_prompt, memory_source_id,
       created_by_trust)
    VALUES ('#{id}', 'X', 'interval', 'every 15 minutes', 'UTC', 'Run.', 'job:#{id}', '#{trust}');
    """)
  end

  defp legacy_scheduled_jobs_ddl do
    """
    CREATE TABLE scheduled_jobs (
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
      max_iterations INTEGER NOT NULL DEFAULT 100,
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
      created_by_trust TEXT NOT NULL DEFAULT 'core'
    );
    """
  end

  defp sha256_hex(content) do
    :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)
  end

  defp sqlite_values(conn, sql, params) do
    with {:ok, stmt} <- Sqlite3.prepare(conn, sql),
         :ok <- Sqlite3.bind(stmt, params),
         {:ok, rows} <- Sqlite3.fetch_all(conn, stmt),
         :ok <- Sqlite3.release(conn, stmt) do
      {:ok, Enum.map(rows, fn [value | _rest] -> value end)}
    end
  end

  defp sqlite_index_names(conn, table) do
    with {:ok, stmt} <- Sqlite3.prepare(conn, "PRAGMA index_list(#{table})"),
         {:ok, rows} <- Sqlite3.fetch_all(conn, stmt),
         :ok <- Sqlite3.release(conn, stmt) do
      {:ok, Enum.map(rows, fn [_seq, name | _rest] -> name end)}
    end
  end

  defp sqlite_column_names(conn, table) do
    with {:ok, stmt} <- Sqlite3.prepare(conn, "PRAGMA table_info(#{table})"),
         {:ok, rows} <- Sqlite3.fetch_all(conn, stmt),
         :ok <- Sqlite3.release(conn, stmt) do
      {:ok, Enum.map(rows, fn [_cid, name | _rest] -> name end)}
    end
  end

  defp scheduled_job_attrs(overrides \\ %{}) do
    Map.merge(
      %{
        id: "daily_digest",
        name: "Daily Digest",
        schedule_kind: "interval",
        schedule_expr: "every 15 minutes",
        timezone: "UTC",
        next_run_at: ~U[2026-05-02 14:15:00Z],
        task_prompt: "Summarize changes.",
        memory_source_id: "job:daily_digest",
        created_by_trust: "operator"
      },
      overrides
    )
  end

  defp memory_source_attrs(overrides) do
    Map.merge(
      %{
        id: "job:daily_digest",
        source_type: "scheduled_job",
        name: "Daily Digest",
        description: "Summarizes changes.",
        memory_scope: "job:daily_digest",
        output_scope: "cron:daily_digest",
        metadata: %{"job_id" => "daily_digest"}
      },
      overrides
    )
  end
end
