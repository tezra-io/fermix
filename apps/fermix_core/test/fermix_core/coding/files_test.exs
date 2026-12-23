defmodule FermixCore.Coding.FilesTest do
  # A listed file says whether it differs from the commit, as its diff
  # preview compares it: the working bytes against the committed blob.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Protocol
  alias FermixCore.CommandRunner
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.CatalogStub
  alias FermixTestSupport.SafeRm

  setup do
    root = SafeRm.make_tmp_dir!("coding-files")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    File.mkdir_p!(Path.join(root, "repo"))
    # Files open only a checkout's physical path (macOS's tmp is a link).
    {:ok, dir} = PathPolicy.resolve_links(Path.join(root, "repo"))

    s = %{
      store:
        CatalogStub.start!(fn
          :seal_key -> {:ok, "seal"}
          {:folder, _, "f1"} -> {:ok, %{approved: true, revision: 1, cwd: dir}}
        end),
      opts: [protected: [], home: Path.join(root, "private")],
      home: "home",
      owner: "owner",
      actor: "owner",
      executor_id: "lab",
      binding_revision: 1
    }

    task = %{
      task_id: "t1",
      revision: 3,
      root: dir,
      cwd: dir,
      folder_id: "f1",
      project_id: "p1",
      generation: "g"
    }

    %{dir: dir, s: s, task: task}
  end

  test "a listed file says whether it differs from the commit, as its diff does", ctx do
    dir = ctx.dir
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "kept.txt"), "The retry waits.\n")
    File.write!(Path.join(dir, "edited.txt"), "Three attempts.\n")
    File.write!(Path.join(dir, "lib/inner.txt"), "Inner.\n")
    git(dir, ~w(init -q))
    git(dir, ~w(add kept.txt edited.txt lib/inner.txt))
    git(dir, ~w(-c user.name=Fixture -c user.email=fixture@example.test commit -q -m init))
    File.write!(Path.join(dir, "edited.txt"), "Five attempts.\n")
    File.write!(Path.join(dir, "added.txt"), "New.\n")
    File.write!(Path.join(dir, "lib/inner.txt"), "Inner, changed.\n")

    assert {:ok, %{files: files}} = Files.page(ctx.s, ctx.task, %{})
    shown = Map.new(files, &{&1.name, Map.get(&1, :changed)})

    assert shown == %{
             "added.txt" => true,
             "edited.txt" => true,
             "kept.txt" => false,
             "lib" => nil
           }

    lib = Enum.find(files, &(&1.name == "lib"))

    assert {:ok, %{files: [inner]}} =
             Files.page(ctx.s, ctx.task, %{"directory_id" => lib.file_id})

    assert inner.name == "inner.txt" and inner.changed
  end

  test "a folder outside Git lists its files with no word on change", ctx do
    File.write!(Path.join(ctx.dir, "notes.txt"), "Plain.\n")
    assert {:ok, %{files: [file]}} = Files.page(ctx.s, ctx.task, %{})
    refute Map.has_key?(file, :changed)
  end

  # Finder's order: case and accents aside, a run of digits by its value,
  # and names equal that way by their exact bytes, so the order is total.
  test "names order as Finder orders them, and every tie by the exact name" do
    assert Files.order(~w(cherry Banana apple)) == ~w(apple Banana cherry)
    assert Files.order(~w(file10 file2 file1)) == ~w(file1 file2 file10)
    assert Files.order(~w(file010 file9 file2 file02)) == ~w(file02 file2 file9 file010)
    assert Files.order(~w(file2b file02a)) == ~w(file02a file2b)

    assert Files.order(["zebra", "Éclair", "fig", "eclair", "ebony"]) ==
             ["ebony", "eclair", "Éclair", "fig", "zebra"]

    assert Files.order(["e\u0301clair", "\u00E9clair", "eclair"]) ==
             ["eclair", "e\u0301clair", "\u00E9clair"]

    assert Files.order(~w(readme ReadMe README)) == ~w(README ReadMe readme)
    assert Files.order(["a b", "ab", "a", "a1", "1a"]) == ["1a", "a", "a b", "a1", "ab"]

    names = ~w(Notes10 notes9 NOTES9 notes09 Notes plan.md Plan2.md 7 70 08)

    for shuffled <- [names, Enum.reverse(names), Enum.sort(names)] do
      assert Files.order(shuffled) ==
               ~w(7 08 70 Notes NOTES9 notes09 notes9 Notes10 plan.md Plan2.md)
    end
  end

  # Pages follow the one order, folders among files by name, and a cursor
  # picks up where its page ended.
  test "a listing pages in Finder's order, a folder in its place by name", ctx do
    for name <- ~w(b10.txt B2.txt a1.txt A10.txt c.txt) do
      File.write!(Path.join(ctx.dir, name), "Row.\n")
    end

    File.mkdir_p!(Path.join(ctx.dir, "Docs"))

    seen =
      Enum.reduce_while(1..6, {[], nil}, fn _, {seen, cursor} ->
        req = if cursor, do: %{"limit" => 2, "cursor" => cursor}, else: %{"limit" => 2}
        assert {:ok, %{files: files, next_cursor: next}} = Files.page(ctx.s, ctx.task, req)
        names = seen ++ Enum.map(files, & &1.name)
        if next, do: {:cont, {names, next}}, else: {:halt, names}
      end)

    assert seen == ~w(a1.txt A10.txt B2.txt b10.txt c.txt Docs)
  end

  # The handle of a file deep in the folder is the longest a page gives, and
  # names a quoted character lengthens are the longest names.
  test "a page holds the fifty entries asked for, each compared with the commit", ctx do
    deep = Enum.map_join(1..3, "/", &String.duplicate("#{&1}", 240))
    folder = Path.join(ctx.dir, deep)
    File.mkdir_p!(folder)
    for n <- 1..51, do: File.write!(Path.join(folder, long_name(n)), "Row.\n")
    git(ctx.dir, ~w(init -q))
    git(ctx.dir, ~w(add .))
    git(ctx.dir, ~w(-c user.name=Fixture -c user.email=fixture@example.test commit -q -m init))
    File.write!(Path.join(folder, long_name(1)), "Row, edited.\n")

    page =
      Enum.reduce(1..3, %{}, fn _, req ->
        assert {:ok, %{files: [inner]}} = Files.page(ctx.s, ctx.task, req)
        %{"directory_id" => inner.file_id}
      end)

    assert {:ok, %{files: files, next_cursor: next} = shown} = Files.page(ctx.s, ctx.task, page)
    assert length(files) == 50 and is_binary(next)
    assert for(%{changed: true, name: name} <- files, do: name) == [long_name(1)]

    assert {:ok, line} =
             Protocol.encode_event(%{type: "coding_result", request_id: "r1", result: shown})

    assert byte_size(line) < Protocol.line_bytes()

    assert {:ok, %{files: [_], next_cursor: nil}} =
             Files.page(ctx.s, ctx.task, Map.put(page, "cursor", next))
  end

  defp long_name(n), do: String.pad_leading("#{n}", 100, "\"")

  # An approved file read again is changed only when its bytes moved or it
  # is gone; a file the computer cannot read keeps its own fault, and one
  # inside a folder it may not read is that folder's.
  test "an approved file the computer cannot read keeps its fault; an edited or gone one changed",
       ctx do
    path = Path.join(ctx.dir, "spec.md")
    File.write!(path, "The retry waits.\n")
    digest = Files.sha256("The retry waits.\n")
    assert Files.verified(ctx.s, ctx.task, "spec.md", digest) == {:ok, "The retry waits.\n"}

    File.chmod!(path, 0o000)
    on_exit(fn -> File.chmod(path, 0o644) end)
    assert Files.verified(ctx.s, ctx.task, "spec.md", digest) == {:error, :eacces}

    File.chmod!(path, 0o644)
    File.write!(path, "The retry waits twice.\n")
    assert Files.verified(ctx.s, ctx.task, "spec.md", digest) == {:error, :file_changed}

    SafeRm.rm!(path)
    assert Files.verified(ctx.s, ctx.task, "spec.md", digest) == {:error, :file_changed}

    docs = Path.join(ctx.dir, "docs")
    File.mkdir_p!(docs)
    File.write!(Path.join(docs, "plan.md"), "The retry waits.\n")
    unsearchable(docs)
    assert Files.verified(ctx.s, ctx.task, "docs/plan.md", digest) == {:error, :folder_unreadable}
  end

  # A file a preview opened is checked again by its stamp alone.
  test "an opened file is current, changed once edited or gone, or the fault that hid it", ctx do
    docs = Path.join(ctx.dir, "docs")
    File.mkdir_p!(docs)
    path = Path.join(docs, "plan.md")
    File.write!(path, "The retry waits.\n")
    assert {:ok, %{files: [folder]}} = Files.page(ctx.s, ctx.task, %{})
    page = %{"directory_id" => folder.file_id}
    assert {:ok, %{files: [listed]}} = Files.page(ctx.s, ctx.task, page)
    assert {:ok, file} = Files.get(ctx.s, ctx.task, listed.file_id)
    assert Files.current(ctx.s, ctx.task, file) == :current

    unsearchable(docs)
    assert Files.current(ctx.s, ctx.task, file) == {:error, :folder_unreadable}

    File.chmod!(docs, 0o755)
    File.write!(path, "The retry waits twice.\n")
    assert Files.current(ctx.s, ctx.task, file) == :changed

    SafeRm.rm!(path)
    assert Files.current(ctx.s, ctx.task, file) == :changed
  end

  # A folder the computer may not read, such as behind a permission error,
  # is `folder_unreadable` wherever Code reads it, never a generic failure.
  test "a folder the computer may not read lists and opens as folder_unreadable", ctx do
    docs = Path.join(ctx.dir, "docs")
    File.mkdir_p!(docs)
    File.write!(Path.join(docs, "plan.md"), "The retry waits.\n")
    assert {:ok, %{files: [folder]}} = Files.page(ctx.s, ctx.task, %{})
    page = %{"directory_id" => folder.file_id}
    assert {:ok, %{files: [plan]}} = Files.page(ctx.s, ctx.task, page)

    unsearchable(docs)
    assert Files.page(ctx.s, ctx.task, page) == {:error, :folder_unreadable}
    assert Files.get(ctx.s, ctx.task, plan.file_id) == {:error, :folder_unreadable}

    unsearchable(ctx.dir)
    assert Files.page(ctx.s, ctx.task, %{}) == {:error, :folder_unreadable}
  end

  # A folder handle that names no folder Code may list (a file's, a page's,
  # a forged one or one gone) is `invalid_directory`; a fault that kept the
  # computer from looking keeps its own code.
  test "a folder handle names no folder, or the fault that kept the computer from looking",
       ctx do
    docs = Path.join(ctx.dir, "docs")
    File.mkdir_p!(Path.join(docs, "inner"))
    for n <- 1..10, do: File.write!(Path.join(ctx.dir, "note#{n}.txt"), "Note #{n}.\n")

    assert {:ok, %{files: [folder, note | _], next_cursor: cursor}} =
             Files.page(ctx.s, ctx.task, %{"limit" => 10})

    assert {folder.name, note.name} == {"docs", "note1.txt"}
    page = %{"directory_id" => folder.file_id}
    assert {:ok, %{files: [inner]}} = Files.page(ctx.s, ctx.task, page)
    listing = &Files.page(ctx.s, ctx.task, %{"directory_id" => &1})

    for id <- [note.file_id, cursor, "forged"],
        do: assert(listing.(id) == {:error, :invalid_directory})

    unsearchable(docs)
    assert listing.(inner.file_id) == {:error, :folder_unreadable}

    File.chmod!(docs, 0o755)
    SafeRm.rm_rf!(Path.join(docs, "inner"))
    assert listing.(inner.file_id) == {:error, :invalid_directory}
  end

  test "opening a file names a store fault as the store's, and a page cursor as no file", ctx do
    for n <- 1..11, do: File.write!(Path.join(ctx.dir, "note#{n}.txt"), "Note #{n}.\n")

    assert {:ok, %{files: [first | _], next_cursor: cursor}} =
             Files.page(ctx.s, ctx.task, %{"limit" => 10})

    assert {:ok, %{relative: "note1.txt"}} = Files.get(ctx.s, ctx.task, first.file_id)
    assert Files.get(ctx.s, ctx.task, cursor) == {:error, :invalid_reference}

    fault = {:store_unavailable, :disk_io}
    s = %{ctx.s | store: CatalogStub.start!(fn :seal_key -> {:error, fault} end)}
    assert Files.get(s, ctx.task, first.file_id) == {:error, fault}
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
