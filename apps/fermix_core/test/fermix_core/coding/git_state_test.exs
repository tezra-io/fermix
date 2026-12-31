defmodule FermixCore.Coding.GitStateTest do
  # A session's branch and count of changed files, as the computer that runs
  # it last read them, kept in its store: every row reads the kept value, and
  # a value that changed is a row change, so a list open elsewhere catches up.
  # It is shown, never acted on, so the session keeps its revision, which
  # every action the app sends carries.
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

  test "a session's Git state is kept, read by its row and its open, and a change is a row change at its revision",
       ctx do
    %{store: store, s: s, task: task} = ctx
    assert task.git == nil
    assert {:ok, %{revision: list}} = catalog(store, {:list, s, %{}})

    git = %{branch: "fix/pear-weights", commit: "4e0deb1", changed: 2, worktree: nil}
    assert {:ok, :changed} = catalog(store, {:git, s, task.task_id, git})

    assert {:ok, %{rows: [changed], revision: moved}} =
             catalog(store, {:changes, s, ctx.cursor, 50})

    assert changed.revision == task.revision and moved > list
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
    assert plain.git == nil and plain.revision == task.revision
  end

  # A folder may belong to a project after a row of it was kept, or no longer.
  test "the project a folder belongs to is kept beside its state, and a change of it is a row change",
       ctx do
    %{store: store, s: s, task: task} = ctx
    git = %{branch: "main", commit: "4e0deb1", changed: 0, worktree: nil}
    assert {:ok, :changed} = catalog(store, {:git, s, task.task_id, git})
    assert {:ok, %{change_cursor: before}} = catalog(store, {:list, s, %{}})

    ours = Map.put(git, :repository, "github.com/harbor-lab/ledger-api")
    assert {:ok, :changed} = catalog(store, {:git, s, task.task_id, ours})
    assert {:ok, :same} = catalog(store, {:git, s, task.task_id, ours})
    assert {:ok, %{rows: [row]}} = catalog(store, {:changes, s, before, 50})
    assert {row.git, row.revision} == {ours, task.revision}

    # A row of a folder that has none is kept as it was before there was such a field.
    assert {:ok, :changed} = catalog(store, {:git, s, task.task_id, git})
    assert {:ok, %{git: ^git}} = catalog(store, {:open, s, task.task_id})
    assert kept(ctx.path) == ~s({"branch":"main","commit":"4e0deb1","changed":0,"worktree":null})
  end

  defp kept(path) do
    {:ok, db} = Sqlite3.open(path, mode: :readonly)

    try do
      {:ok, read} = Sqlite3.prepare(db, "SELECT git FROM coding_tasks")
      {:row, [text]} = Sqlite3.step(db, read)
      :ok = Sqlite3.release(db, read)
      text
    after
      :ok = Sqlite3.close(db)
    end
  end

  # The count follows the agent's work while Fermix runs a turn there, and
  # Stop, an answer and a steer still carry the revision the app read.
  test "a session with a Fermix turn running keeps each new state at its revision", ctx do
    %{s: s, task: task} = ctx
    :ok = stop_supervised(MachineStore)
    sql!(ctx.path, turn("turn-1", "start", "NULL"))
    store = start_supervised!({MachineStore, name: nil, path: ctx.path, open?: true})
    assert {:ok, %{change_cursor: cursor}} = catalog(store, {:list, s, %{}})

    git = %{branch: "main", commit: "4e0deb1", changed: 1, worktree: nil}
    assert {:ok, :changed} = catalog(store, {:git, s, task.task_id, git})
    assert {:ok, %{rows: [kept]}} = catalog(store, {:changes, s, cursor, 50})
    assert {kept.revision, kept.git} == {task.revision, git}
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

    for project <- [nil, 7, %{path: "a/b"}] do
      assert {:error, :invalid_catalog_operation} =
               catalog(store, {:git, s, task.task_id, Map.put(git, :repository, project)})
    end
  end
end
