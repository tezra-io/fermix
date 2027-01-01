defmodule FermixCore.Memory.RepoCodingRunRenameMigrationTest do
  # Migration 90 (M135 Stage 1): one tool, `coding_run`, starts any coding
  # harness, where each of two had its own. What the home stores by a tool's
  # name for the owner names the one from then on: what a job may use, which
  # every watcher's task and follow-up is too, the Always allow bound to what a
  # follow-up may use, and the tool a job's open heal is about. The test seeds a
  # store as it stood before 90, and opens it twice.
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Harness.Authorization
  alias FermixCore.Jobs.Registry, as: JobsRegistry
  alias FermixCore.Memory.Repo
  alias FermixCore.Memory.Repo.CuesFollowUpAllowSql
  alias FermixTestSupport.SafeRm

  @version 90
  @stamp "2026-11-03T00:00:00.000000Z"

  # Each job's list before, and after.
  @lists %{
    "job_codex" => {~s(["codex_run"]), ~s(["coding_run"])},
    "job_claude" => {~s(["web_search","claude_code_run"]), ~s(["web_search","coding_run"])},
    "job_both" =>
      {~s(["claude_code_run","shell","codex_run","web_fetch"]),
       ~s(["coding_run","shell","web_fetch"])},
    "job_neither" => {~s(["shell", "list_coding_runs"]), ~s(["shell", "list_coding_runs"])},
    "job_alike" => {~s(["codex_run_report"]), ~s(["codex_run_report"])},
    "job_any" => {nil, nil},
    "job_broken" => {~s(["codex_run"), ~s(["codex_run")}
  }

  setup do
    dir = SafeRm.make_tmp_dir!("coding-run-rename")
    on_exit(fn -> SafeRm.rm_rf!(dir) end)
    ctx = %{repo: :"coding_run_rename_#{System.unique_integer([:positive])}"}
    ctx = Map.put(ctx, :db_path, Path.join(dir, "memory.db"))

    open(ctx, :first)
    stop_supervised!(:first)
    raw(ctx.db_path, "DELETE FROM schema_migrations WHERE version = #{@version};")
    raw(ctx.db_path, "INSERT INTO memory_sources (id, source_type, name, memory_scope)
      VALUES ('src_1', 'job', 'jobs', 'job:job_codex');")
    ctx
  end

  test "a job that named either tool names the one, once and in its place, and no other changes",
       ctx do
    for {id, {tools, _after}} <- @lists, do: raw(ctx.db_path, job_sql(id, tools))

    open(ctx, :second)
    assert lists(ctx) == Map.new(@lists, fn {id, {_before, tools}} -> {id, tools} end)

    # Run again, as a store that lost its version row would: nothing moves.
    stop_supervised!(:second)
    raw(ctx.db_path, "DELETE FROM schema_migrations WHERE version = #{@version};")
    open(ctx, :third)
    assert lists(ctx) == Map.new(@lists, fn {id, {_before, tools}} -> {id, tools} end)
  end

  test "such a job may start a coding run as before, and one that named neither still may not",
       ctx do
    for id <- ["job_codex", "job_claude", "job_neither"],
        do: raw(ctx.db_path, job_sql(id, elem(@lists[id], 0)))

    open(ctx, :second)

    assert {:ok, %{allowed_tools: ["coding_run"]}} =
             JobsRegistry.get_job("job_codex", repo: ctx.repo)

    assert :ok = Authorization.authorize("coding_run", run_of("job_codex", ctx))
    assert :ok = Authorization.authorize("coding_run", run_of("job_claude", ctx))

    assert {:error, :cron_not_allowlisted} =
             Authorization.authorize("coding_run", run_of("job_neither", ctx))
  end

  # The owner allowed what the follow-up runs, and the rename is no change of theirs.
  test "an Always allow still holds after the rename, and a stale one comes back no more", ctx do
    seed_follow_ups(ctx.db_path)
    before = approvals(ctx.db_path)
    assert before["cwt_codex"] == digest(ctx.db_path, "cwt_codex")

    open(ctx, :second)
    approved = approvals(ctx.db_path)
    assert approved["cwt_codex"] == digest(ctx.db_path, "cwt_codex")
    refute approved["cwt_codex"] == before["cwt_codex"]

    for {id, allowed?} <- [{"cwt_codex", true}, {"cwt_stale", false}, {"cwt_shell", true}] do
      assert {id, Repo.cues_call(CuesFollowUpAllowSql, {:allowed, id}, server: ctx.repo)} ==
               {id, {:ok, allowed?}}
    end

    assert Map.take(approved, ["cwt_stale", "cwt_shell"]) ==
             Map.take(before, ["cwt_stale", "cwt_shell"])
  end

  # A heal about a tool closes once that tool works in a run, which it does under its
  # name of now. A closed one is a record of what was.
  test "an open heal about either tool is about the one, and a closed one stays", ctx do
    raw(ctx.db_path, job_sql("job_codex", ~s(["codex_run"])))
    tool = &~s({"name":"#{&1}","failed_calls":["invented words"]})

    raw(ctx.db_path, heal_sql("heal_open", "open", tool.("codex_run")))
    raw(ctx.db_path, heal_sql("heal_closed", "closed", tool.("claude_code_run")))

    open(ctx, :second)
    heals = raw_rows(ctx.db_path, "SELECT id, tool_json FROM job_heals ORDER BY id")

    assert heals == [
             ["heal_closed", tool.("claude_code_run")],
             ["heal_open", tool.("coding_run")]
           ]
  end

  # --- the store as it stood before 90 --------------------------------------------------

  defp job_sql(id, tools) do
    tools = if tools, do: "'#{tools}'", else: "NULL"

    """
    INSERT INTO scheduled_jobs (id, name, schedule_kind, schedule_expr, timezone, task_prompt,
      allowed_tools_json, memory_source_id, created_by_trust)
      VALUES ('#{id}', '#{id}', 'cron', '0 7 * * *', 'UTC', 'Fix what is red.', #{tools},
        'src_1', 'operator');
    """
  end

  # One follow-up allowed for what it runs, one allowed for what it ran before a change,
  # and one that names neither tool.
  defp seed_follow_ups(db_path) do
    for {id, tools} <- [codex: ~s(["codex_run"]), stale: ~s(["codex_run"]), shell: ~s(["shell"])] do
      raw(db_path, job_sql("job_#{id}", tools))

      raw(db_path, """
      INSERT INTO cue_watchers (id, name, filter, follow_up_job_id, created_at, updated_at)
        VALUES ('cwt_#{id}', '#{id}', 'none', 'job_#{id}', '#{@stamp}', '#{@stamp}');
      """)
    end

    approve(db_path, "cwt_codex", digest(db_path, "cwt_codex"))
    approve(db_path, "cwt_shell", digest(db_path, "cwt_shell"))
    approve(db_path, "cwt_stale", "a digest of what it ran before")
  end

  defp heal_sql(id, state, tool) do
    outcome = if state == "closed", do: "'healed'", else: "NULL"

    """
    INSERT INTO job_heals (id, subject_kind, subject_id, job_id, failure_kind, failure_text,
      tool_json, state, outcome, run_count, opened_at, updated_at, delivery_status)
      VALUES ('#{id}', 'job', 'job_codex', 'job_codex', 'tool', 'The tool failed.', '#{tool}',
        '#{state}', #{outcome}, 1, '#{@stamp}', '#{@stamp}', 'pending');
    """
  end

  defp approve(db_path, watcher_id, digest) do
    raw(db_path, """
    UPDATE cue_watchers SET follow_up_approved_at = '#{@stamp}',
      follow_up_approval_digest = '#{digest}' WHERE id = '#{watcher_id}';
    """)
  end

  # --- what stands after ----------------------------------------------------------------

  defp run_of(job_id, ctx) do
    %{
      source_trust: :operator,
      subagent_depth: 0,
      conversation_key: {:scheduled_job, job_id, "run_1"},
      job_id: job_id,
      memory_repo: ctx.repo
    }
  end

  defp lists(ctx) do
    ctx.db_path
    |> raw_rows("SELECT id, allowed_tools_json FROM scheduled_jobs")
    |> Map.new(fn [id, tools] -> {id, tools} end)
  end

  defp approvals(db_path) do
    db_path
    |> raw_rows("SELECT id, follow_up_approval_digest FROM cue_watchers")
    |> Map.new(fn [id, digest] -> {id, digest} end)
  end

  defp digest(db_path, watcher_id) do
    with_conn(db_path, fn conn ->
      {:ok, digest} = CuesFollowUpAllowSql.current_digest(conn, watcher_id)
      digest
    end)
  end

  # --- plumbing -------------------------------------------------------------------------

  defp open(ctx, id) do
    start_supervised!({Repo, name: ctx.repo, enabled: true, database_path: ctx.db_path}, id: id)
  end

  defp raw(db_path, sql), do: :ok = with_conn(db_path, &Sqlite3.execute(&1, sql))

  defp raw_rows(db_path, sql) do
    with_conn(db_path, fn conn ->
      {:ok, stmt} = Sqlite3.prepare(conn, sql)
      {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
      :ok = Sqlite3.release(conn, stmt)
      rows
    end)
  end

  defp with_conn(db_path, fun) do
    {:ok, conn} = Sqlite3.open(db_path)

    try do
      fun.(conn)
    after
      Sqlite3.close(conn)
    end
  end
end
