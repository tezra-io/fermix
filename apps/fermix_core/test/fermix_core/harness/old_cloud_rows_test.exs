defmodule FermixCore.Harness.OldCloudRowsTest do
  # A home may hold the rows of tasks an earlier engine sent to Codex Cloud
  # (vendor `codex_cloud`, rail `cloud`). They are history: every reader answers
  # for them under the name they were stored with, and one an earlier engine
  # left unfinished ends at the next start as any run whose engine stopped does.
  #
  # async: false — each test names the harness app env and the delivery sink.
  use ExUnit.Case, async: false

  alias Exqlite.Sqlite3
  alias FermixCore.Harness.Delivery
  alias FermixCore.Harness.Ledger
  alias FermixCore.Harness.Manager
  alias FermixCore.Harness.RunSupervisor
  alias FermixCore.Memory.Repo
  alias FermixCore.Tools.GetCodingRun
  alias FermixCore.Tools.ListCodingRuns

  @task_id "task_e_5b20c1"
  @task_url "https://chatgpt.com/codex/tasks/task_e_5b20c1"
  @created "2026-05-04T09:12:33.000Z"
  @checked "2026-05-04T09:20:33.000Z"

  defmodule RecordingAdapter do
    def send_message(destination, text, _opts) do
      send(
        Application.fetch_env!(:fermix_core, :harness_test_sink),
        {:delivered, destination, text}
      )

      :ok
    end
  end

  defmodule RecordingDispatcher do
    def dispatch(notice) do
      send(Application.fetch_env!(:fermix_core, :harness_test_sink), {:continued, notice})
      :ok
    end
  end

  setup do
    prior = Application.get_env(:fermix_core, :harness)
    Application.put_env(:fermix_core, :harness, max_active: 2)
    Application.put_env(:fermix_core, :harness_test_sink, self())
    unique = System.unique_integer([:positive])
    root = FermixTestSupport.SafeRm.make_tmp_dir!("harness-old-cloud-rows")
    db_path = Path.join(root, "memory.db")
    repo = :"harness_old_cloud_repo_#{unique}"
    run_sup = :"harness_old_cloud_run_sup_#{unique}"

    on_exit(fn ->
      if prior,
        do: Application.put_env(:fermix_core, :harness, prior),
        else: Application.delete_env(:fermix_core, :harness)

      Application.delete_env(:fermix_core, :harness_test_sink)
      FermixTestSupport.SafeRm.rm_rf!(root)
    end)

    # A group number the seeds made up belongs to no live process.
    store = FermixTestSupport.CodingStore.start!(group_check: fn _pgid -> {:error, :esrch} end)

    start_supervised!(
      {Repo, name: repo, enabled: true, coding_store: store, database_path: db_path}
    )

    start_supervised!(%{id: run_sup, start: {RunSupervisor, :start_link, [[name: run_sup]]}})

    %{
      repo: repo,
      db_path: db_path,
      store: store,
      store_path: :sys.get_state(store).path,
      run_sup: run_sup,
      root: root
    }
  end

  # Both homes there are: one whose runs still stand in its own database alone,
  # and one whose runs this computer's coding store has taken over.
  for era <- [:before_the_coding_store, :in_the_coding_store] do
    describe "a home with old cloud rows, #{era}" do
      @describetag era: era

      test "lists and reads a finished one under the name it was stored with", ctx do
        id = seed(ctx, "completed")

        assert {:ok, %{success: true, output: listed}} = ListCodingRuns.execute(%{}, owner(ctx))
        assert %{"runs" => [summary], "dead_letter" => []} = Jason.decode!(listed)

        assert %{
                 "id" => ^id,
                 "vendor" => "codex_cloud",
                 "rail" => "cloud",
                 "status" => "completed",
                 "cwd" => "cloud:proj-web",
                 "task_url" => @task_url,
                 "delivery_status" => "delivered"
               } = summary

        assert {:ok, %{success: true, output: read}} =
                 GetCodingRun.execute(%{"run_id" => id}, owner(ctx))

        assert %{"vendor" => "codex_cloud", "task_id" => @task_id} = Jason.decode!(read)
      end

      test "a finished one still owed its message is told as any run is", ctx do
        id = seed(ctx, "completed")
        assert {:ok, row} = Ledger.get(id, server: ctx.repo)

        text = Delivery.compose(row, nil)
        assert text =~ "[run #{id}] completed — codex_cloud · cloud:proj-web"
        refute text =~ "codex cloud diff"
      end

      test "a start leaves a finished one as it was and sends nothing", ctx do
        id = seed(ctx, "completed")
        assert {:ok, before} = Ledger.get(id, server: ctx.repo)

        booted(ctx)

        assert {:ok, ^before} = Ledger.get(id, server: ctx.repo)
        refute_received {:delivered, _to, _text}
      end

      for status <- ["submitting", "polling"] do
        test "a start ends a #{status} one interrupted, once, and says so", ctx do
          id = seed(ctx, unquote(status))

          booted(ctx)

          assert {:ok, row} = Ledger.get(id, server: ctx.repo)
          assert %{status: "interrupted", vendor: "codex_cloud", rail: "cloud"} = row
          assert row.task_id == task_id(unquote(status))
          assert %DateTime{} = row.completed_at
          assert row.delivery_status == "delivered"
          assert {:ok, []} = Ledger.active_runs(server: ctx.repo)

          assert_received {:delivered, "123", text}
          assert text =~ "[run #{id}] interrupted — codex_cloud · cloud:proj-web"
          assert text =~ "Not resumable"

          booted(ctx)
          refute_received {:delivered, _to, _text}
          assert {:ok, ^row} = Ledger.get(id, server: ctx.repo)
        end
      end

      test "an ended one frees its place for the next run", ctx do
        Application.put_env(:fermix_core, :harness, max_active: 1)
        seed(ctx, "polling")

        booted(ctx)

        assert {:ok, %{status: "starting"}} = Ledger.admit(local_run(ctx), server: ctx.repo)
      end

      test "a start hands an unfinished one back to the conversation it came from", ctx do
        id = seed(ctx, "polling")

        booted(ctx, continuation_dispatcher: RecordingDispatcher)

        assert_received {:continued, notice}
        assert inspect(notice) =~ id
        assert inspect(notice) =~ "interrupted"
      end

      # The start's own pass can fail on a row; the owner can still end it.
      test "the owner can cancel an unfinished one the start did not end", ctx do
        id = seed(ctx, "polling")
        manager = manager(ctx, timer_enabled: false)

        assert :ok = Manager.cancel(id, :owner, manager)
        # The reply comes before the write.
        :sys.get_state(manager)
        assert {:ok, %{status: "cancelled"}} = Ledger.get(id, server: ctx.repo)
        assert {:ok, []} = Ledger.active_runs(server: ctx.repo)
      end
    end
  end

  defp booted(ctx, overrides \\ []) do
    ctx |> manager([timer_enabled: true] ++ overrides) |> :sys.get_state()
  end

  defp manager(ctx, overrides) do
    name = :"harness_old_cloud_manager_#{System.unique_integer([:positive])}"

    opts =
      [
        name: name,
        repo: ctx.repo,
        run_supervisor: ctx.run_sup,
        artifacts_opts: [runs_root: Path.join(ctx.root, "runs"), quota_gb: 1000, min_free_gb: 0],
        delivery_opts: [adapter: RecordingAdapter],
        sign_in: [store: ctx.store],
        home: ctx.root,
        user: "harness-op"
      ] ++ overrides

    start_supervised!(%{id: name, start: {Manager, :start_link, [opts]}})
    name
  end

  defp owner(ctx) do
    %{
      agent_name: "main",
      source_trust: :operator,
      subagent_depth: 0,
      reply_fn: fn _text -> :ok end,
      conversation_key: {"telegram", "123", :root},
      session_id: "main-1",
      memory_repo: ctx.repo
    }
  end

  # The row as an earlier engine wrote it. In the coding store it stands in both
  # files, admitted there and then moved on by that engine. No run is admitted
  # under that name any more, so one that is gets the name afterwards.
  defp seed(%{era: :before_the_coding_store} = ctx, status) do
    id = Ledger.generate_id()

    sql!(
      ctx.db_path,
      """
      INSERT INTO harness_runs (id, vendor, rail, status, cwd, worktree_root, lock_roots_json,
        artifacts_dir, resumable, origin_kind, origin_session_id, delivery_mode, platform,
        destination, created_at)
      VALUES ('#{id}', 'codex_cloud', 'cloud', 'submitting', 'cloud:proj-web', 'cloud:proj-web',
        '[]', '#{ctx.root}/runs/#{id}', 0, 'chat', 'telegram:123:root', 'channel', 'telegram',
        '123', '#{@created}');
      """ <> moved_on(id, status)
    )

    id
  end

  defp seed(%{era: :in_the_coding_store} = ctx, status) do
    assert {:ok, %{id: id}} = Ledger.admit(cloud_run(ctx), server: ctx.repo)

    sql!(
      ctx.db_path,
      "UPDATE harness_runs SET vendor = 'codex_cloud', rail = 'cloud' WHERE id = '#{id}';" <>
        moved_on(id, status)
    )

    sql!(
      ctx.store_path,
      "UPDATE coding_runs SET vendor = 'codex_cloud', status = '#{status}' WHERE run_id = '#{id}';"
    )

    if status == "completed",
      do: sql!(ctx.store_path, "DELETE FROM coding_reservations WHERE holder = '#{id}';")

    id
  end

  defp moved_on(id, "submitting"),
    do: "UPDATE harness_runs SET status = 'submitting' WHERE id = '#{id}';"

  defp moved_on(id, "polling") do
    """
    UPDATE harness_runs SET status = 'polling', task_id = '#{@task_id}', task_url = '#{@task_url}',
      next_poll_at = '#{@checked}', poll_deadline = '2099-01-01T00:00:00.000Z' WHERE id = '#{id}';
    """
  end

  defp moved_on(id, "completed") do
    """
    UPDATE harness_runs SET status = 'completed', task_id = '#{@task_id}',
      task_url = '#{@task_url}', completed_at = '#{@checked}', delivered_at = '#{@checked}',
      delivery_status = 'delivered' WHERE id = '#{id}';
    """
  end

  defp task_id("polling"), do: @task_id
  defp task_id("submitting"), do: nil

  defp cloud_run(ctx) do
    Map.merge(local_run(ctx), %{
      cwd: "cloud:proj-web",
      worktree_root: "cloud:proj-web",
      lock_roots: [],
      resumable: false
    })
  end

  defp local_run(ctx) do
    %{
      vendor: "codex",
      rail: "local",
      status: "starting",
      cwd: ctx.root,
      worktree_root: ctx.root,
      lock_roots: [ctx.root],
      artifacts_dir: Path.join(ctx.root, "runs/next"),
      resumable: true,
      origin_kind: "chat",
      origin_session_id: "telegram:123:root",
      delivery_mode: "channel",
      platform: "telegram",
      destination: "123"
    }
  end

  defp sql!(path, sql) do
    {:ok, db} = Sqlite3.open(path)

    try do
      :ok = Sqlite3.execute(db, "PRAGMA busy_timeout=5000;" <> sql)
    after
      :ok = Sqlite3.close(db)
    end
  end
end
