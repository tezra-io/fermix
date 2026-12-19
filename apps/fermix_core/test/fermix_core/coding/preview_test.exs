defmodule FermixCore.Coding.PreviewTest do
  # Each chunk of a preview is served only while the file is still the one
  # it opened. A file that moved, went or was edited ends the stream as
  # `file_changed`; a fault that kept the computer from checking (the
  # store, the file system, Git) ends it as that fault, never as a change.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.Preview
  alias FermixCore.CommandRunner
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.CatalogStub
  alias FermixTestSupport.SafeRm

  @fault {:store_unavailable, :disk_io}
  # Larger than one chunk and than the size every chunk re-reads whole,
  # so a middle chunk checks the file's stamp only.
  @large 200_000

  setup do
    root = SafeRm.make_tmp_dir!("coding-preview")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    File.mkdir_p!(Path.join(root, "repo/docs"))
    # Files open only a checkout's physical path (macOS's tmp is a link).
    {:ok, dir} = PathPolicy.resolve_links(Path.join(root, "repo"))
    n = System.unique_integer([:positive])
    active = :"code_preview_active_#{n}"
    clients = :"code_preview_clients_#{n}"
    start_supervised!({Registry, keys: :unique, name: active})
    start_supervised!({Registry, keys: :duplicate, name: clients})
    sessions = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    # The store fails every folder read after the one `limit` names.
    reads = :counters.new(1, [])
    limit = :atomics.new(1, [])
    :atomics.put(limit, 1, 1_000_000)

    answer = fn
      :seal_key ->
        {:ok, "seal"}

      {:folder, _, "f1"} ->
        :counters.add(reads, 1, 1)

        if :counters.get(reads, 1) > :atomics.get(limit, 1),
          do: {:error, @fault},
          else: {:ok, %{approved: true, revision: 1, cwd: dir}}
    end

    s = %{
      store: CatalogStub.start!(answer),
      opts: [
        protected: [],
        home: Path.join(root, "private"),
        active: active,
        registry: clients,
        sessions: sessions
      ],
      home: "home",
      owner: "owner",
      actor: "owner",
      executor_id: "lab",
      binding_revision: 1,
      device: "phone",
      authorized?: fn -> true end
    }

    task = %{
      task_id: "t1",
      revision: 3,
      root: dir,
      cwd: dir,
      folder_id: "f1",
      project_id: "p1",
      account_id: "a",
      generation: "g"
    }

    fail_after_next = fn -> :atomics.put(limit, 1, :counters.get(reads, 1) + 1) end
    %{dir: dir, s: s, task: task, fail_after_next: fail_after_next}
  end

  test "a chunk names a folder the computer may not read as that; an edited file is changed",
       ctx do
    docs = Path.join(ctx.dir, "docs")
    File.write!(Path.join(docs, "plan.md"), String.duplicate("Retry.\n", div(@large, 7)))
    File.write!(Path.join(docs, "note.md"), "The retry waits.\n")
    note = file_id(ctx, "note.md")

    # A middle chunk of a large file checks the file's stamp only.
    first = opened(ctx, file_id(ctx, "plan.md"), "file")
    assert {:ok, %{next_offset: middle}} = Preview.fetch(ctx.s, ctx.task, first)
    unsearchable(docs)

    assert Preview.fetch(ctx.s, ctx.task, %{first | "offset" => middle}) ==
             {:error, :folder_unreadable}

    # The first chunk, and every chunk of a small file, reads it again.
    File.chmod!(docs, 0o755)
    fetch = opened(ctx, note, "file")
    File.chmod!(docs, 0o000)
    assert Preview.fetch(ctx.s, ctx.task, fetch) == {:error, :folder_unreadable}

    File.chmod!(docs, 0o755)
    fetch = opened(ctx, note, "file")
    File.write!(Path.join(docs, "note.md"), "The retry waits twice.\n")
    assert Preview.fetch(ctx.s, ctx.task, fetch) == {:error, :file_changed}
  end

  test "a chunk names a store fault as the store's", ctx do
    File.write!(Path.join(ctx.dir, "docs/note.md"), "The retry waits.\n")
    fetch = opened(ctx, file_id(ctx, "note.md"), "file")

    # `fetch/3` checks the grant, then the chunk reads the file again.
    ctx.fail_after_next.()
    assert Preview.fetch(ctx.s, ctx.task, fetch) == {:error, @fault}
  end

  test "a diff's chunk names a Git fault as Git's", ctx do
    path = Path.join(ctx.dir, "docs/code.txt")
    File.write!(path, "first\nbefore\n")
    git(ctx.dir, ~w(init -q))
    git(ctx.dir, ~w(add -- docs/code.txt))
    git(ctx.dir, ~w(-c user.name=Fixture -c user.email=fixture@example.test commit -q -m init))
    File.write!(path, "first\nafter\n")

    fetch = opened(ctx, file_id(ctx, "code.txt"), "diff")
    dot = Path.join(ctx.dir, ".git")
    File.chmod!(dot, 0o000)
    on_exit(fn -> File.chmod(dot, 0o755) end)
    assert Preview.fetch(ctx.s, ctx.task, fetch) == {:error, :invalid_git_directory}
  end

  # Opens the file and answers the request for its first chunk.
  defp opened(ctx, id, view) do
    req = %{"file_id" => id, "view" => view}
    assert {:ok, %{blob_id: blob, sha256: sha}} = Preview.open(ctx.s, ctx.task, req)
    %{"blob_id" => blob, "sha256" => sha, "offset" => 0}
  end

  # The handle of `name` in `docs/`.
  defp file_id(ctx, name) do
    assert {:ok, %{files: entries}} = Files.page(ctx.s, ctx.task, %{})
    docs = Enum.find(entries, &(&1.name == "docs"))
    page = %{"directory_id" => docs.file_id}
    assert {:ok, %{files: files}} = Files.page(ctx.s, ctx.task, page)
    Enum.find(files, &(&1.name == name)).file_id
  end

  # The computer can no longer look inside `dir`.
  defp unsearchable(dir) do
    File.chmod!(dir, 0o000)
    on_exit(fn -> File.chmod(dir, 0o755) end)
  end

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
