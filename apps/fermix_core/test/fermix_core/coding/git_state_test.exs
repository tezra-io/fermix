defmodule FermixCore.Coding.GitStateTest do
  # A session's branch and count of changed files, as the computer that runs
  # it last read them, kept in its store: every row reads the kept value, and
  # a value that changed is a row change, so a list open elsewhere catches up.
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.SafeRm

  setup do
    home = SafeRm.make_tmp_dir!("code-git-state")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    folder = Path.join(home, "orchard")
    File.mkdir_p!(Path.join(folder, ".git"))

    store =
      start_supervised!({MachineStore, name: nil, path: MachineStore.path(home), open?: true})

    {:ok, executor} = MachineStore.operation(:executor_id, server: store)

    s = %{
      home: "home1",
      owner: "owner",
      account_id: "account",
      vendor: "codex",
      generation: "binding1",
      executor_id: executor
    }

    row = %{
      native_id: "native-1",
      title: "Weigh the pears",
      cwd: folder,
      root: folder,
      agent: "codex",
      source: "cli",
      model: "orchard-large",
      holder: "idle",
      updated_at: 10,
      project_id: "orchard",
      folder_id: "folder",
      archived: false
    }

    assert {:ok, :active} = catalog(store, {:activate, s})
    assert {:ok, 1} = catalog(store, {:page, s, [row], nil, :complete})
    assert {:ok, :approved} = catalog(store, {:grant, s, "folder", 1})
    assert {:ok, %{rows: [listed], change_cursor: cursor}} = catalog(store, {:list, s, %{}})
    %{store: store, s: s, task: listed, cursor: cursor, path: MachineStore.path(home)}
  end

  defp catalog(store, op), do: MachineStore.operation({:catalog, op}, server: store)

  test "a session's Git state is kept, read by its row and its open, and only a change moves the row",
       ctx do
    %{store: store, s: s, task: task} = ctx
    assert task.git == nil

    git = %{branch: "fix/pear-weights", commit: "4e0deb1", changed: 2, worktree: nil}
    assert {:ok, :changed} = catalog(store, {:git, s, task.task_id, git})

    assert {:ok, %{rows: [changed]}} = catalog(store, {:changes, s, ctx.cursor, 50})
    assert changed.revision == task.revision + 1
    assert changed.git == git
    assert changed.updated_at == task.updated_at
    assert {:ok, %{rows: [listed], change_cursor: quiet}} = catalog(store, {:list, s, %{}})
    assert listed.git == git
    assert {:ok, %{git: ^git}} = catalog(store, {:open, s, task.task_id})

    # The same state again changes nothing; a folder outside Git reads none.
    assert {:ok, :same} = catalog(store, {:git, s, task.task_id, git})
    assert {:ok, %{rows: []}} = catalog(store, {:changes, s, quiet, 50})
    detached = %{git | branch: nil, worktree: "pear-weights"}
    assert {:ok, :changed} = catalog(store, {:git, s, task.task_id, detached})
    assert {:ok, :changed} = catalog(store, {:git, s, task.task_id, nil})
    assert {:ok, %{rows: [plain]}} = catalog(store, {:changes, s, quiet, 50})
    assert plain.git == nil and plain.revision == task.revision + 3
  end

  # Stop, an answer and a steer hold to the revision the app last read, so
  # a state read while Fermix runs a turn there waits for the turn's end,
  # whose own refresh keeps it. Another app's turn holds nothing.
  test "a session with a Fermix turn running keeps its revision and its kept state", ctx do
    %{s: s, task: task} = ctx
    :ok = stop_supervised(MachineStore)
    sql!(ctx.path, turn("turn-1", "start", "NULL"))
    store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})

    git = %{branch: "main", commit: "4e0deb1", changed: 1, worktree: nil}
    assert {:ok, :held} = catalog(store, {:git, s, task.task_id, git})
    assert {:ok, %{rows: [held]}} = catalog(store, {:list, s, %{}})
    assert {held.revision, held.git} == {task.revision, nil}

    :ok = stop_supervised(MachineStore)
    sql!(ctx.path, "UPDATE coding_turns SET ended_at=12 WHERE turn_id='turn-1'")
    sql!(ctx.path, turn("turn-2", "external", "NULL"))
    store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
    assert {:ok, :changed} = catalog(store, {:git, s, task.task_id, git})
    assert {:ok, %{rows: [kept]}} = catalog(store, {:list, s, %{}})
    assert {kept.revision, kept.git} == {task.revision + 1, git}
  end

  defp turn(id, intent, ended) do
    """
    INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,started_at,ended_at)
    SELECT '#{id}',task_id,(SELECT COUNT(*)+1 FROM coding_turns),thread_id,'code','#{intent}',
      'running',11,#{ended}
    FROM coding_threads WHERE native_id='native-1'
    """
  end

  defp sql!(path, sql) do
    {:ok, db} = Sqlite3.open(path)

    try do
      :ok = Sqlite3.execute(db, sql)
    after
      :ok = Sqlite3.close(db)
    end
  end

  test "a state for a session the owner does not have, or in another shape, is refused", ctx do
    %{store: store, s: s, task: task} = ctx
    git = %{branch: "main", commit: "4e0deb1", changed: 0, worktree: nil}
    assert {:error, :not_found} = catalog(store, {:git, %{s | owner: "guest"}, task.task_id, git})
    assert {:error, :not_found} = catalog(store, {:git, s, "task-missing", git})

    assert {:error, :invalid_catalog_operation} =
             catalog(store, {:git, s, task.task_id, Map.put(git, :path, "/Users/a")})
  end
end
