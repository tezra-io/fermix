defmodule FermixCore.Coding.FolderProjectTest do
  @moduledoc """
  What a session's row says of its folder: the GitHub project the folder belongs to, for a
  session of any harness, and how the folder stands, for one whose harness works there. Of
  the two that nothing else in the tree names, Pencil does and Paper does not
  (`FermixTestSupport.PaperHarness`).
  """
  # What must not be in the log is looked for there, and the log is every test's.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Executor.Changes
  alias FermixCore.Coding.Executor.Reference
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Home.Service
  alias FermixCore.CommandRunner
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Trace
  alias FermixCore.Trace.TelemetryHandler
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.PencilHarness
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.WireSchema

  @schema Application.app_dir(:fermix_core, "priv/companion/coding.schema.json")
          |> File.read!()
          |> Jason.decode!()

  @goldens Application.app_dir(:fermix_core, "priv/companion/fixtures")

  @address "git@github.com:harbor-lab/ledger-api.git"
  @project "github.com/harbor-lab/ledger-api"
  @token "ghp_" <> String.duplicate("Qx7", 12)

  # A turn starts its own process and reads its folder: a busy machine takes seconds for each.
  @turn_ms 20_000

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    c = CodeProjects.start!()
    runtime = CodingDriver.options(worker: ctx.worker)
    known = [Harness.Codex, Harness.Claude, PaperHarness, PencilHarness]
    # Room for each session at once, whatever the computer has.
    more = [harnesses: known, total_memory_bytes: 64 * 1024 ** 3, prepare: &spoken/3]
    opts = c.s.opts |> Keyword.merge(runtime) |> Keyword.merge(more)
    s = %{c.s | opts: opts}
    {:ok, _} = Registry.register(opts[:registry], {:index, s.home, s.owner}, :phone)

    for vendor <- ["claude", "paper", "pencil"] do
      source = Map.merge(c.source, %{vendor: vendor, account_id: "a"})
      assert {:ok, :active} = catalog(c.store, {:activate, source})
    end

    git(c.dir, ~w(init -q -b main))
    File.write!(Path.join(c.dir, "ledger.md"), "One entry.\n")
    git(c.dir, ~w(add ledger.md))
    git(c.dir, ~w(-c user.name=t -c user.email=t@example.test commit -q -m init))
    File.write!(Path.join(c.dir, "ledger.md"), "Two entries.\n")
    %{s: s, store: c.store, dir: c.dir, folder: c.folder}
  end

  test "a row has its folder's GitHub project, whichever harness the session is of", ctx do
    git(ctx.dir, ["config", "remote.origin.url", @address])
    ids = for agent <- ~w(codex claude pencil paper), into: %{}, do: {agent, ran!(ctx, agent)}

    for {agent, id} <- ids do
      assert %{"agent" => ^agent, "git" => %{"repository" => @project}} = row!(ctx, id), agent
    end

    for agent <- ~w(codex claude pencil) do
      assert %{"branch" => "main", "commit" => <<_::binary-size(7), _::binary>>, "changed" => 1} =
               row!(ctx, ids[agent])["git"]
    end
  end

  test "a row of a folder that has none says nothing of it", ctx do
    id = ran!(ctx, "claude")
    assert %{"branch" => "main"} = git = row!(ctx, id)["git"]
    refute Map.has_key?(git, "repository")
  end

  describe "a session whose harness does not work in its folder" do
    # It would show another's work there as this session's.
    test "says nothing of how the folder stands, and has its GitHub project", ctx do
      git(ctx.dir, ["config", "remote.origin.url", @address])
      id = ended!(ctx, "paper")

      only = %{
        "branch" => nil,
        "commit" => nil,
        "changed" => nil,
        "worktree" => nil,
        "repository" => @project
      }

      # The read that the turn's end asks for, before any other.
      assert first_read!(ctx, id) == only
      # The read that an open asks for finds the same.
      assert {:ok, %{"git" => ^only}} = call(ctx, "open", %{"task_id" => id})
      settled!(ctx, id)
      assert row!(ctx, id)["git"] == only
    end

    test "says nothing at all where the folder has none", ctx do
      id = ran!(ctx, "paper")
      settled!(ctx, id)
      assert row!(ctx, id)["git"] == nil
    end

    test "is given none of the folder's files", ctx do
      id = ran!(ctx, "paper")
      assert call(ctx, "files", %{"task_id" => id}) == {:error, :unsupported_operation}
      assert call(ctx, "changed_files", %{"task_id" => id}) == {:error, :unsupported_operation}

      # Not by a handle either, as a file of the folder has one.
      assert {:ok, task} = Executor.task(ctx.s, id)
      assert {:ok, sealed} = Reference.context(ctx.s, task)
      stat = File.lstat!(Path.join(ctx.dir, "ledger.md"), time: :posix)
      stamp = [stat.major_device, stat.inode, stat.size, stat.mtime, stat.ctime]
      file = Reference.issue(sealed, %{relative: "ledger.md", stamp: stamp})
      gone = Reference.issue(sealed, %{deleted: "gone.md", blob: String.duplicate("a", 40)})

      for {handle, view} <- [{file, "file"}, {file, "diff"}, {gone, "diff"}] do
        asked = %{"task_id" => id, "file_id" => handle, "view" => view}
        assert call(ctx, "preview", asked) == {:error, :unsupported_operation}, view
      end

      # A harness that works there has them all.
      other = ran!(ctx, "pencil")
      assert {:ok, %{"files" => [%{"name" => "ledger.md"} = listed]}} = files(ctx, other)
      asked = %{"task_id" => other, "file_id" => listed["file_id"], "view" => "file"}
      assert {:ok, %{"mime" => "text/plain"}} = call(ctx, "preview", asked)

      assert {:ok, %{"total" => %{"files" => 1}}} =
               call(ctx, "changed_files", %{"task_id" => other})
    end

    # A fault of a read that nobody waits for is told in the log.
    test "is no fault the log tells of", ctx do
      id = ran!(ctx, "paper")
      assert {:ok, task} = Executor.task(ctx.s, id)

      log =
        capture_log(fn ->
          assert Changes.refresh(ctx.s, task) == :ok
          settled!(ctx, id)
        end)

      refute log =~ "folder"
    end

    # As its recap asks for it.
    test "has no branch of its own", ctx do
      branch = &Changes.branch(%{agent: &1, root: ctx.dir}, [])
      assert branch.("pencil") == {:ok, "main"}
      assert branch.("paper") == {:error, :unsupported_operation}
    end
  end

  # The apps learn of the field from the goldens, so what they show is what a computer sends.
  test "the goldens show the project of a folder as its rows send it", ctx do
    git(ctx.dir, ["config", "remote.origin.url", @address])
    rows = Enum.flat_map(golden("coding_replies.jsonl"), &rows/1)

    # Every session of one folder is of the same project.
    accounts = for %{"folder_name" => "Accounts", "git" => git} <- rows, do: git["repository"]
    assert length(accounts) == 7 and Enum.uniq(accounts) == [@project]
    [garden] = for %{"folder_name" => "Garden", "git" => git} <- rows, uniq: true, do: git
    refute Map.has_key?(garden, "repository")

    assert [%{"agent" => "pencil"} = in_it, %{"agent" => "paper"} = elsewhere] =
             Enum.flat_map(golden("coding_repository.jsonl"), &rows/1)

    assert row!(ctx, ran!(ctx, "paper"))["git"] == elsewhere["git"]
    live = row!(ctx, ran!(ctx, "pencil"))["git"]
    assert %{live | "commit" => nil} == %{in_it["git"] | "commit" => nil}
  end

  test "the contract takes a host and a path as a folder's project, and nothing else" do
    git = %{"branch" => "main", "commit" => "4e0deb1", "changed" => 0, "worktree" => nil}
    errors = &WireSchema.errors(&1, WireSchema.ref("coding_git"), @schema)
    assert errors.(git) == []
    assert errors.(Map.put(git, "repository", @project)) == []

    for wrong <- [nil, "", "ledger-api", @address, "https://#{@project}", "#{@token}@#{@project}"],
        do: refute(errors.(Map.put(git, "repository", wrong)) == [], inspect(wrong))
  end

  # A remote's address can hold a password or a token of the owner's, and only its host and
  # path are kept.
  test "nothing of an address but its host and path is in a row, a frame, the store, the log or a trace",
       ctx do
    traces = traced!()
    address = "https://someone:#{@token}@github.com/harbor-lab/ledger-api.git"
    git(ctx.dir, ["config", "remote.origin.url", address])

    log =
      capture_log(fn ->
        id = ran!(ctx, "codex")
        assert row!(ctx, id)["git"]["repository"] == @project
        # One that Fermix cannot read, and one that is no address of GitHub's.
        for address <- ["https://github.com/#{@token}", "https://#{@token}@git.example.test/a/b"] do
          git(ctx.dir, ["config", "remote.origin.url", address])
          assert {:ok, _} = call(ctx, "changed_files", %{"task_id" => id})
          refute Map.has_key?(row!(ctx, id)["git"], "repository")
        end

        # Settings that Git itself cannot read.
        File.write!(Path.join(ctx.dir, ".git/config"), "[remote \"origin\"\nurl = #{@token}")
        assert {:error, :invalid_git_directory} = call(ctx, "changed_files", %{"task_id" => id})
      end)

    assert log =~ "Git state"
    refute log =~ @token
    refute log =~ "someone"
    # Every frame the app was sent meanwhile, and every change it was told of.
    sent = inspect({Process.get(:replies), Process.info(self(), :messages)}, limit: :infinity)
    assert sent =~ @project
    refute sent =~ @token
    refute stored(ctx) =~ @token
    assert traces.() =~ "session"
    refute traces.() =~ @token
  end

  # --- the computer -----------------------------------------------------------

  # A program that speaks the worker's own events, so that no driver stands between.
  defp spoken(task, _request, _opts) do
    script = """
    IFS= read -r line
    printf '%s\\n' '{"type":"bound","native_id":"p-#{System.unique_integer([:positive])}"}'
    IFS= read -r line
    printf '%s\\n' '{"type":"result","outcome":"completed"}'
    """

    program = %{program: "/bin/sh", argv: ["-c", script], env: %{}, cwd: task.cwd}
    {:ok, Map.put(program, :launch, CodingDriver.stays_up())}
  end

  # A session of `agent`, once its first turn has ended and the folder was read for it.
  defp ran!(ctx, agent) do
    id = ended!(ctx, agent)
    settled!(ctx, id)
    id
  end

  # The same, whether or not the read that the turn's end asks for is done.
  defp ended!(ctx, agent) do
    fields = %{"intent" => "start", "agent" => agent, "folder_id" => ctx.folder}
    fields = Map.merge(fields, %{"expected_rev" => 0, "text" => "Add the entries"})
    assert {:ok, %{"task_id" => id}} = call(ctx, "turn", fields)
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    id
  end

  # What a session's row first says of its folder: it is looked at again at each change the
  # owner's apps are told of, `n` times at most.
  defp first_read!(ctx, id, n \\ 20) do
    case row!(ctx, id)["git"] do
      nil when n > 0 ->
        assert_receive {:coding_index, _}, @turn_ms
        first_read!(ctx, id, n - 1)

      git ->
        git
    end
  end

  # A read of the folder that began after this, which its reader does one at a time.
  defp settled!(ctx, id) do
    assert {:ok, task} = Executor.task(ctx.s, id)
    _ = Changes.page(ctx.s, task, %{})
    _ = Executor.ChangeReader.list(ctx.s, task)
    :ok
  end

  # The store's files as they are on the disk, what is yet to be folded into it included.
  defp stored(ctx) do
    %{path: path} = :sys.get_state(ctx.store)

    for file <- Path.wildcard(path <> "*"), into: "" do
      File.read!(file)
    end
  end

  # What a trace writer of the test's own has written, as a function.
  defp traced! do
    dir = SafeRm.make_tmp_dir!("folder-project-traces")
    on_exit(fn -> SafeRm.rm_rf!(dir) end)
    n = System.unique_integer([:positive])
    writer = :"folder_project_trace_#{n}"
    start_supervised!({Trace, base_dir: dir, name: writer})
    TelemetryHandler.attach(trace_server: writer, handler_prefix: "folder-project-#{n}")
    on_exit(fn -> TelemetryHandler.detach("folder-project-#{n}") end)

    fn ->
      _written = :sys.get_state(writer)
      dir |> Path.join("**/*.jsonl") |> Path.wildcard() |> Enum.map_join(&File.read!/1)
    end
  end

  defp golden(name),
    do: @goldens |> Path.join(name) |> File.stream!() |> Enum.map(&Jason.decode!/1)

  # The rows of a golden frame, an open session's own among them.
  defp rows(%{"rows" => rows}), do: rows
  defp rows(%{"result" => %{"rows" => rows}}), do: rows
  defp rows(%{"result" => %{"git" => _} = row}), do: [row]
  defp rows(_frame), do: []

  # --- the app ------------------------------------------------------------------

  defp call(ctx, type, fields) do
    answer = Service.call(ctx.s, request(ctx.s, type, fields))
    Process.put(:replies, [answer | Process.get(:replies, [])])
    answer
  end

  defp files(ctx, id), do: call(ctx, "files", %{"task_id" => id})

  defp row!(ctx, id) do
    assert {:ok, %{"rows" => rows} = page} = Service.call(ctx.s, request(ctx.s, "list"))
    Process.put(:replies, [page | Process.get(:replies, [])])
    assert WireSchema.errors(page, WireSchema.ref("coding_list_result"), @schema) == []
    assert %{} = Enum.find(rows, &(&1["task_id"] == id))
  end

  defp catalog(store, op), do: MachineStore.operation({:catalog, op}, server: store)

  defp git(dir, args) do
    opts = [
      cwd: dir,
      env_mode: :replace,
      env: [{"HOME", dir}, {"GIT_CONFIG_NOSYSTEM", "1"}, {"PATH", "/usr/bin:/bin"}],
      timeout_ms: 10_000
    ]

    assert {:ok, %{exit: 0}} =
             CommandRunner.run(System.find_executable("git"), ["-C", dir | args], opts)
  end
end
