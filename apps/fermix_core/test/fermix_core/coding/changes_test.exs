defmodule FermixCore.Coding.ChangesTest do
  # A session folder's changed files against HEAD (`coding_changed_files`):
  # the committed blobs from `ls-tree`, the index and untracked files from
  # `ls-files`, and each working file's blob ID from its raw bytes, so the
  # checkout's own filters, diff drivers, hooks and fsmonitor never run.
  # Every Git call a test makes names its own throwaway repository.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Changes
  alias FermixCore.Coding.Executor.Checkout
  alias FermixCore.Coding.Executor.Preview
  alias FermixCore.Coding.Protocol
  alias FermixCore.CommandRunner
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.CatalogStub
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.WatchedProcess

  # A read runs several Git commands before it hashes a file, so a wait for
  # one is as long as a page's own: for the read running and the next.
  @read_ms 25_000

  setup do
    root = SafeRm.make_tmp_dir!("coding-changes")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    # Files open only a checkout's physical path (macOS's tmp is a link).
    {:ok, base} = PathPolicy.resolve_links(root)
    repo = Path.join(base, "orchard")
    File.mkdir_p!(repo)
    n = System.unique_integer([:positive])
    active = :"code_changes_active_#{n}"
    clients = :"code_changes_clients_#{n}"
    start_supervised!({Registry, keys: :unique, name: active})
    start_supervised!({Registry, keys: :duplicate, name: clients})
    sessions = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    # The store keeps each Git state it is given, and answers that it
    # changed the row while `moved` is 1.
    test = self()
    moved = :atomics.new(1, [])
    :atomics.put(moved, 1, 1)

    answer = fn
      :seal_key ->
        {:ok, "seal"}

      {:folder, _, "f1"} ->
        {:ok, %{approved: true, revision: 1, cwd: repo}}

      {:folder, _, "f2"} ->
        {:ok, %{approved: false, revision: 1, cwd: repo}}

      {:git, %{owner: "owner"}, "t1", git} ->
        send(test, {:kept, git})
        {:ok, if(:atomics.get(moved, 1) == 1, do: :changed, else: :same)}
    end

    s = %{
      store: CatalogStub.start!(answer),
      opts: [
        protected: [],
        home: Path.join(base, "private"),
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
      client: :phone,
      authorized?: fn -> true end
    }

    task = %{
      task_id: "t1",
      revision: 3,
      root: repo,
      cwd: repo,
      folder_id: "f1",
      project_id: "p1",
      generation: "g"
    }

    {:ok, _} = Registry.register(clients, {:index, "home", "owner"}, "phone")
    %{base: base, repo: repo, s: s, task: task, moved: moved}
  end

  test "each change against HEAD under the session's folder, named from it, in Finder's order",
       ctx do
    orchard(ctx.repo)
    lib = Path.join(ctx.repo, "lib")
    task = %{ctx.task | cwd: lib}

    assert {:ok, %{files: files, total: total, next_cursor: nil}} =
             Changes.page(ctx.s, task, %{})

    assert Enum.map(files, &Map.delete(&1, :file_id)) == [
             %{name: "crates.ex", change: "added", from: nil, added: 2, removed: 0},
             %{name: "harvest.ex", change: "modified", from: nil, added: 1, removed: 0},
             %{name: "ladders.md", change: "deleted", from: nil, added: 0, removed: 1},
             %{name: "logo.bin", change: "modified", from: nil, added: nil, removed: nil},
             %{name: "notes/rules.md", change: "renamed", from: "rules.md", added: 0, removed: 0},
             %{name: "notes/weights.md", change: "untracked", from: nil, added: 1, removed: 0}
           ]

    assert total == %{files: 6, added: 4, removed: 1}
    assert Enum.all?(files, &(byte_size(&1.file_id) <= 2048))
  end

  # Checkout.changed compares the raw working bytes with the committed blob
  # and runs no filter: a file Git's CRLF conversion would call clean differs.
  test "a file is changed exactly when Checkout.changed says so", ctx do
    write(ctx.repo, %{
      "docs/plan.md" => "Plant pears.\nWater them.\n",
      "docs/kept.md" => "Unchanged.\n",
      "docs/eol.md" => "One.\nTwo.\n",
      "docs/touched.md" => "Same bytes.\n"
    })

    commit(ctx.repo)
    git(ctx.repo, ~w(config core.autocrlf true))
    write(ctx.repo, %{"docs/plan.md" => "Plant pears.\n", "docs/eol.md" => "One.\r\nTwo.\r\n"})
    write(ctx.repo, %{"docs/touched.md" => "Same bytes.\n"})

    assert {:ok, %{files: listed}} = Changes.page(ctx.s, ctx.task, %{})
    assert Enum.map(listed, & &1.name) == ["docs/eol.md", "docs/plan.md"]
    names = ~w(docs/eol.md docs/kept.md docs/plan.md docs/touched.md)
    assert {:ok, changed} = Checkout.changed(ctx.task, names)
    assert MapSet.to_list(changed) == Enum.map(listed, & &1.name)
  end

  test "a page holds at most fifty files; its cursor goes on, and a changed list is stale",
       ctx do
    write(ctx.repo, %{"README.md" => "Orchard.\n"})
    commit(ctx.repo)
    write(ctx.repo, Map.new(1..60, &{"crates/crate#{&1}.md", "Crate #{&1}.\n"}))
    later = System.os_time(:second) + 10
    settled = with_opts(ctx, now_s: fn -> later end)

    assert {:ok, %{files: first, total: total, next_cursor: cursor}} =
             Changes.page(settled, ctx.task, %{})

    assert length(first) == 50 and is_binary(cursor)
    assert total == %{files: 60, added: 60, removed: 0}
    assert hd(first).name == "crates/crate1.md" and List.last(first).name == "crates/crate50.md"

    # The first page counted the whole list; the next counts nothing again.
    uncounted = with_opts(ctx, now_s: fn -> later end, change_caps: %{counted_bytes: 0})

    assert {:ok, %{files: rest, total: ^total, next_cursor: nil}} =
             Changes.page(uncounted, ctx.task, %{"cursor" => cursor})

    assert Enum.map(rest, & &1.name) == Enum.map(51..60, &"crates/crate#{&1}.md")
    assert Enum.all?(rest, &(&1.added == 1 and &1.removed == 0))
    write(ctx.repo, %{"crates/crate61.md" => "Crate 61.\n"})
    assert Changes.page(ctx.s, ctx.task, %{"cursor" => cursor}) == {:error, :stale_page}
  end

  # Every handle a page gives fits a Code line beside the others.
  test "a page of the longest names holds its fifty files in one Code line", ctx do
    write(ctx.repo, %{"README.md" => "Orchard.\n"})
    commit(ctx.repo)
    deep = Enum.map_join(1..3, "/", &String.duplicate("#{&1}", 200))
    write(ctx.repo, Map.new(1..51, &{"#{deep}/#{String.pad_leading("#{&1}", 200, "p")}", "x\n"}))

    assert {:ok, %{files: files, next_cursor: cursor} = page} = Changes.page(ctx.s, ctx.task, %{})
    assert is_binary(cursor) and length(files) == 50
    frame = %{type: "coding_result", request_id: "r1", result: page}
    assert {:ok, line} = Protocol.encode_event(frame)
    assert byte_size(line) < Protocol.line_bytes()
  end

  test "counts stop at their limit and leave the total unknown", ctx do
    write(ctx.repo, %{"README.md" => "Orchard.\n"})
    commit(ctx.repo)
    write(ctx.repo, %{"a.md" => "One.\n", "b.md" => "One.\nTwo.\n", "c.md" => "Three.\n"})
    s = capped(ctx, %{counted_bytes: 6})

    assert {:ok, %{files: files, total: total}} = Changes.page(s, ctx.task, %{})
    assert Enum.map(files, &{&1.name, &1.added}) == [{"a.md", 1}, {"b.md", 2}, {"c.md", nil}]
    assert total == %{files: 3, added: nil, removed: nil}

    # A list longer than a page and than `counted` counts only its page.
    write(ctx.repo, Map.new(1..55, &{"crates/crate#{&1}.md", "Crate #{&1}.\n"}))
    s = capped(ctx, %{counted: 10})
    assert {:ok, %{files: files, total: total}} = Changes.page(s, ctx.task, %{})
    assert length(files) == 50 and Enum.all?(files, &is_integer(&1.added))
    assert total == %{files: 58, added: nil, removed: nil}
  end

  test "a list past its limits is too large, and a folder with no commit has none", ctx do
    assert Changes.page(ctx.s, ctx.task, %{}) == {:error, :no_commit}
    git(ctx.repo, ~w(init -q -b main))
    write(ctx.repo, %{"a.md" => "One.\n"})
    assert Changes.page(ctx.s, ctx.task, %{}) == {:error, :no_commit}

    commit(ctx.repo)
    write(ctx.repo, %{"b.md" => "Two.\n", "c.md" => "Three.\n"})
    assert {:ok, %{total: %{files: 2}}} = Changes.page(ctx.s, ctx.task, %{})
    few = capped(ctx, %{files: 2})
    assert Changes.page(few, ctx.task, %{}) == {:error, :directory_too_large}

    # Only a committed file's bytes can end a list, and only those no list
    # above has read and kept.
    write(ctx.repo, %{"a.md" => "One more.\n"})
    little = capped(ctx, %{bytes: 4})
    assert Changes.page(little, ctx.task, %{}) == {:error, :directory_too_large}
  end

  # A diff view opens from every kind of change a page lists.
  test "each listed file's diff: a deleted file's removes every line, a rename's is empty", ctx do
    orchard(ctx.repo)
    assert {:ok, %{files: files}} = Changes.page(ctx.s, ctx.task, %{})
    id = &Enum.find(files, fn f -> f.name == &1 end).file_id

    assert diff(ctx, id.("lib/ladders.md")) ==
             "--- a/lib/ladders.md\n+++ b/lib/ladders.md\n@@ -1 +0,0 @@\n-Two ladders.\n"

    assert diff(ctx, id.("lib/notes/rules.md")) == ""
    assert diff(ctx, id.("lib/crates.ex")) =~ "+defmodule Crates do\n+end\n"
    assert diff(ctx, id.("lib/notes/weights.md")) =~ "+Pears: 4 kg.\n"
    assert diff(ctx, id.("lib/harvest.ex")) =~ "+  # Retry three times.\n"

    # A deleted file has no contents to show, and its diff ends once a file
    # is back in its place.
    asked = %{"file_id" => id.("lib/ladders.md"), "view" => "file"}
    assert Preview.open(ctx.s, ctx.task, asked) == {:error, :invalid_reference}
    asked = %{"file_id" => id.("lib/ladders.md"), "view" => "diff"}
    assert {:ok, %{blob_id: blob, sha256: sha}} = Preview.open(ctx.s, ctx.task, asked)
    write(ctx.repo, %{"lib/ladders.md" => "Three ladders.\n"})
    fetch = %{"blob_id" => blob, "sha256" => sha, "offset" => 0}
    assert Preview.fetch(ctx.s, ctx.task, fetch) == {:error, :file_changed}
  end

  test "a folder's Git state: branch, short commit, changed files and linked worktree", ctx do
    opts = ctx.s.opts
    assert Changes.state(ctx.task, opts) == {:ok, nil}
    git(ctx.repo, ~w(init -q -b main))
    write(ctx.repo, %{"a.md" => "One.\n"})
    assert Changes.state(ctx.task, opts) == {:ok, state("main", nil, nil, nil)}

    commit(ctx.repo)
    write(ctx.repo, %{"a.md" => "Two.\n", "b.md" => "Three.\n"})
    short = ctx.repo |> git_out(~w(rev-parse --short HEAD)) |> String.trim()
    assert Changes.state(ctx.task, opts) == {:ok, state("main", short, 2, nil)}
    git(ctx.repo, ~w(checkout -q -b fix/pear-weights))
    assert Changes.state(ctx.task, opts) == {:ok, state("fix/pear-weights", short, 2, nil)}
    git(ctx.repo, ~w(checkout -q --detach))
    assert Changes.state(ctx.task, opts) == {:ok, state(nil, short, 2, nil)}

    few = Keyword.put(opts, :change_caps, %{files: 1})
    assert Changes.state(ctx.task, few) == {:ok, state(nil, short, nil, nil)}

    # A linked worktree is named as its folder is, even where Git names its
    # own record of it otherwise.
    for {branch, dir} <- [{"pears", "a"}, {"plums", "b"}] do
      linked = Path.join([ctx.base, dir, "wt-orchard"])
      git(ctx.repo, ["worktree", "add", "-q", "-b", branch, linked])
      task = %{ctx.task | root: linked, cwd: linked}
      assert Changes.state(task, opts) == {:ok, state(branch, short, 0, "wt-orchard")}
    end
  end

  test "a page and a refresh keep the state they read, and only a change moves the row", ctx do
    write(ctx.repo, %{"a.md" => "One.\n"})
    commit(ctx.repo)
    write(ctx.repo, %{"b.md" => "Two.\n"})
    short = ctx.repo |> git_out(~w(rev-parse --short HEAD)) |> String.trim()
    assert {:ok, _page} = Changes.page(ctx.s, ctx.task, %{})
    assert_received {:kept, kept}
    assert kept == state("main", short, 1, nil)
    assert_received {:coding_index, "lab"}

    # A refresh is answered at once and its read keeps the state; a page
    # waits for a read that starts after it, so the refresh's has ended.
    :atomics.put(ctx.moved, 1, 0)
    assert Changes.refresh(ctx.s, ctx.task) == :ok
    assert {:ok, _page} = Changes.page(ctx.s, ctx.task, %{})
    assert_received {:kept, ^kept}
    assert_received {:kept, ^kept}
    refute_received {:coding_index, _}

    # Nothing is read in a folder the owner has not approved.
    f2 = %{ctx.task | folder_id: "f2"}
    assert Changes.refresh(ctx.s, f2) == :ok
    assert Changes.page(ctx.s, f2, %{}) == {:error, :access_required}
    refute_received {:kept, _}
  end

  # Each read keeps the Git state once (`{:kept, _}`); the hashing hook
  # holds a read until the test lets it go.
  test "a refresh is answered at once, and refreshes during a read make one more", ctx do
    # Each read's clock stays within the file's racy window, so every read
    # hashes it again.
    written = System.os_time(:second)
    write(ctx.repo, %{"a.md" => "One.\n"})
    commit(ctx.repo)
    write(ctx.repo, %{"a.md" => "Two.\n"})
    test = self()
    hold = fn _path -> send(test, {:hashing, self()}) && receive(do: (:go -> :ok)) end
    s = with_opts(ctx, hashing: hold, now_s: fn -> written end)

    assert Changes.refresh(s, ctx.task) == :ok
    assert_receive {:hashing, first}, @read_ms
    assert Changes.refresh(s, ctx.task) == :ok
    assert Changes.refresh(s, ctx.task) == :ok
    refute_received {:hashing, _}
    send(first, :go)
    assert_receive {:hashing, second}, @read_ms
    assert second != first
    send(second, :go)

    # A page waits for a read that starts after it, which is one more.
    page = Task.async(fn -> Changes.page(s, ctx.task, %{}) end)
    assert_receive {:hashing, third}, @read_ms
    send(third, :go)
    assert {:ok, %{files: [%{name: "a.md"}]}} = Task.await(page, @read_ms)
    for _read <- 1..3, do: assert_receive({:kept, %{changed: 1}})
    refute_received {:kept, _}
    refute_received {:hashing, _}
  end

  test "a read past its time answers executor_timeout, and one still running is ended", ctx do
    write(ctx.repo, %{"a.md" => "One.\n"})
    commit(ctx.repo)
    write(ctx.repo, %{"a.md" => "Two.\n"})
    none = with_opts(ctx, change_bound_ms: 0)
    assert Changes.page(none, ctx.task, %{}) == {:error, :executor_timeout}

    # The reader ends a read still running at its deadline's grace; the
    # test delivers that moment by hand.
    test = self()
    hold = fn _path -> send(test, {:hashing, self()}) && receive(do: (:go -> :ok)) end
    s = with_opts(ctx, hashing: hold)
    page = Task.async(fn -> Changes.page(s, ctx.task, %{}) end)
    assert_receive {:hashing, read}, @read_ms
    # The reader ends it, not the test, so the watch must stand first.
    watch = WatchedProcess.monitor!(read)

    [{reader, _}] =
      Registry.lookup(ctx.s.opts[:active], {:change_reader, "home", "lab", "owner", "t1"})

    send(reader, {:overdue, read})
    assert Task.await(page, @read_ms) == {:error, :executor_timeout}
    assert_receive {:DOWN, ^watch, :process, ^read, :killed}
  end

  # A page's wait is one window, measured by the clock the test moves: a
  # reader that ends mid-wait is started again within what is left of it.
  test "a page waits for its reader once, also when the reader ends mid-wait", ctx do
    write(ctx.repo, %{"a.md" => "One.\n"})
    commit(ctx.repo)
    write(ctx.repo, %{"a.md" => "Two.\n"})
    test = self()
    hold = fn _path -> send(test, {:hashing, self()}) && receive(do: (:go -> :ok)) end
    now = :atomics.new(1, signed: true)
    s = with_opts(ctx, hashing: hold, change_now_ms: fn -> :atomics.get(now, 1) end)

    page = Task.async(fn -> Changes.page(s, ctx.task, %{}) end)
    assert_receive {:hashing, _first}, @read_ms

    [{reader, _}] =
      Registry.lookup(ctx.s.opts[:active], {:change_reader, "home", "lab", "owner", "t1"})

    watch = Process.monitor(reader)
    :atomics.put(now, 1, 25_000 - 1)
    Process.exit(reader, :kill)
    assert_receive {:DOWN, ^watch, :process, ^reader, :killed}
    assert Task.await(page, @read_ms) == {:error, :executor_timeout}
  end

  # A message the reader does not know is logged, and the reader goes on.
  @tag :capture_log
  test "a stray message leaves the reader serving pages", ctx do
    write(ctx.repo, %{"a.md" => "One.\n"})
    commit(ctx.repo)
    write(ctx.repo, %{"a.md" => "Two.\n"})
    assert {:ok, %{files: [_]}} = Changes.page(ctx.s, ctx.task, %{})

    [{reader, _}] =
      Registry.lookup(ctx.s.opts[:active], {:change_reader, "home", "lab", "owner", "t1"})

    send(reader, {:pears, 4})
    assert {:ok, %{files: [_]}} = Changes.page(ctx.s, ctx.task, %{})

    assert [{^reader, _}] =
             Registry.lookup(ctx.s.opts[:active], {:change_reader, "home", "lab", "owner", "t1"})
  end

  # A file's blob ID is kept by its stamp once its times are older than
  # the read's racy window, so the next read hashes only what changed.
  test "a read hashes a settled file once, and again once its stamp moves", ctx do
    # Each read's clock is the test's: `written` is no later than any file's
    # times, `later` past the racy window for all of them.
    written = System.os_time(:second)
    write(ctx.repo, %{"a.md" => "One.\n", "b.md" => "Bee.\n"})
    commit(ctx.repo)
    write(ctx.repo, %{"a.md" => "Two.\n"})
    test = self()
    seen = fn path -> send(test, {:hashing, Path.basename(path)}) && :ok end
    later = System.os_time(:second) + 10

    # Written within the racy window: hashed by every read.
    s = with_opts(ctx, hashing: seen, now_s: fn -> written end)
    assert {:ok, %{files: [%{name: "a.md"}]}} = Changes.page(s, ctx.task, %{})
    assert {:ok, %{files: [%{name: "a.md"}]}} = Changes.page(s, ctx.task, %{})
    assert hashed() == ~w(a.md a.md b.md b.md)

    settled = with_opts(ctx, hashing: seen, now_s: fn -> later end)
    assert {:ok, %{files: [%{name: "a.md"}]}} = Changes.page(settled, ctx.task, %{})
    assert hashed() == ~w(a.md b.md)
    assert {:ok, %{files: [%{name: "a.md"}]}} = Changes.page(settled, ctx.task, %{})
    assert hashed() == []

    write(ctx.repo, %{"b.md" => "Bees.\n"})
    names = &Enum.map(&1, fn f -> f.name end)
    assert {:ok, %{files: files}} = Changes.page(settled, ctx.task, %{})
    assert names.(files) == ~w(a.md b.md)
    assert hashed() == ~w(b.md)
  end

  # A file that moves while it is hashed differs from its commit, and one
  # gone by then is deleted.
  test "a file written or removed while it is read is modified or deleted", ctx do
    write(ctx.repo, %{"a.md" => "One.\n", "b.md" => "Bee.\n", "c.md" => "Sea.\n"})
    commit(ctx.repo)
    a = Path.join(ctx.repo, "a.md")
    b = Path.join(ctx.repo, "b.md")

    move = fn
      ^a -> File.write!(a, "Won, then lost.\n")
      ^b -> SafeRm.rm!(b)
      _other -> :ok
    end

    s = with_opts(ctx, hashing: move)
    assert {:ok, %{files: files}} = Changes.page(s, ctx.task, %{})

    assert Enum.map(files, &{&1.name, &1.change, &1.added}) == [
             {"a.md", "modified", nil},
             {"b.md", "deleted", 0}
           ]
  end

  # `Files` never follows a link, so a committed folder that is now a link
  # to elsewhere has none of its files.
  test "a folder that became a link reads as deleted, whatever it points at", ctx do
    write(ctx.repo, %{"cfg/a.md" => "One.\n", "README.md" => "Orchard.\n"})
    commit(ctx.repo)
    outside = Path.join(ctx.base, "elsewhere")
    File.rename!(Path.join(ctx.repo, "cfg"), outside)
    File.ln_s!(outside, Path.join(ctx.repo, "cfg"))

    assert {:ok, %{files: [%{name: "cfg/a.md", change: "deleted"}]}} =
             Changes.page(ctx.s, ctx.task, %{})

    assert Changes.still_deleted(ctx.s, ctx.task, "cfg/a.md") == :current
  end

  # Only a new file the read may still hash can be a rename; one past that
  # budget is listed as it is.
  test "a new file past the bytes a read may hash is listed, and is no rename", ctx do
    write(ctx.repo, %{"a.md" => "One.\n", "b.md" => "Bee.\n"})
    commit(ctx.repo)
    File.rename!(Path.join(ctx.repo, "a.md"), Path.join(ctx.repo, "moved.md"))
    write(ctx.repo, %{"big.md" => String.duplicate("Pears.\n", 4)})
    s = capped(ctx, %{bytes: 12})

    assert {:ok, %{files: files}} = Changes.page(s, ctx.task, %{})

    assert Enum.map(files, &{&1.name, &1.change, &1.from}) == [
             {"big.md", "untracked", nil},
             {"moved.md", "renamed", "a.md"}
           ]
  end

  # A committed file the computer may not read could be changed or not, so
  # the list is that fault; the row keeps the rest of the folder's state. A
  # new one is new whatever it holds: it is listed, uncounted, and no rename.
  test "a file the computer may not read: committed, the list's fault; new, listed", ctx do
    write(ctx.repo, %{"a.md" => "One.\n", "b.md" => "Bee.\n"})
    commit(ctx.repo)
    SafeRm.rm!(Path.join(ctx.repo, "b.md"))
    locked = Path.join(ctx.repo, "locked.md")
    write(ctx.repo, %{"locked.md" => "Bee.\n"})
    File.chmod!(locked, 0o000)
    on_exit(fn -> File.chmod(locked, 0o644) end)

    assert {:ok, %{files: files}} = Changes.page(ctx.s, ctx.task, %{})

    assert Enum.map(files, &{&1.name, &1.change, &1.added}) == [
             {"b.md", "deleted", 0},
             {"locked.md", "untracked", nil}
           ]

    assert_received {:kept, %{changed: 2}}
    File.chmod!(locked, 0o644)
    git(ctx.repo, ~w(add -A))
    git(ctx.repo, ~w(-c user.name=Fixture -c user.email=fixture@example.test commit -q -m two))
    short = ctx.repo |> git_out(~w(rev-parse --short HEAD)) |> String.trim()
    File.chmod!(locked, 0o000)

    assert Changes.page(ctx.s, ctx.task, %{}) == {:error, :folder_unreadable}
    assert_received {:kept, kept}
    assert kept == state("main", short, nil, nil)
  end

  # On a folder that ignores case the old name still opens the file, which
  # is the same one (device and inode) as the new name's.
  test "a staged rename that changes only the name's case is a rename", ctx do
    write(ctx.repo, %{"README.md" => "Orchard.\n", "notes.md" => "Notes.\n"})
    commit(ctx.repo)
    git(ctx.repo, ~w(mv README.md Readme.md))

    assert {:ok, %{files: [%{name: "Readme.md", change: "renamed", from: "README.md"}]}} =
             Changes.page(ctx.s, ctx.task, %{})
  end

  # A name HEAD has as a link or a submodule is not compared, and neither is
  # it new once a file stands there.
  test "a committed link that is now a file is neither compared nor new", ctx do
    write(ctx.repo, %{"notes.md" => "Notes.\n"})
    File.ln_s!("notes.md", Path.join(ctx.repo, "latest.md"))
    commit(ctx.repo)
    SafeRm.rm!(Path.join(ctx.repo, "latest.md"))
    write(ctx.repo, %{"latest.md" => "Now a file.\n"})

    assert {:ok, %{files: [], total: %{files: 0}}} = Changes.page(ctx.s, ctx.task, %{})
  end

  test "a renamed binary file has no line counts", ctx do
    write(ctx.repo, %{"logo.bin" => <<0, 1, 2, 3>>, "notes.md" => "Notes.\n"})
    commit(ctx.repo)
    File.mkdir_p!(Path.join(ctx.repo, "art"))
    File.rename!(Path.join(ctx.repo, "logo.bin"), Path.join(ctx.repo, "art/logo.bin"))

    assert {:ok, %{files: [file], total: total}} = Changes.page(ctx.s, ctx.task, %{})

    assert Map.delete(file, :file_id) ==
             %{
               name: "art/logo.bin",
               change: "renamed",
               from: "logo.bin",
               added: nil,
               removed: nil
             }

    assert total == %{files: 1, added: 0, removed: 0}
  end

  # A deleted file's diff shows the committed bytes the list named, even
  # once HEAD moved on.
  test "a deleted file's diff removes the bytes the list named after a commit", ctx do
    write(ctx.repo, %{"ladders.md" => "Two ladders.\n", "notes.md" => "Notes.\n"})
    commit(ctx.repo)
    SafeRm.rm!(Path.join(ctx.repo, "ladders.md"))

    assert {:ok, %{files: [%{name: "ladders.md", file_id: id}]}} =
             Changes.page(ctx.s, ctx.task, %{})

    commit(ctx.repo)

    assert diff(ctx, id) ==
             "--- a/ladders.md\n+++ b/ladders.md\n@@ -1 +0,0 @@\n-Two ladders.\n"
  end

  # The control proves the checkout's own Git would run them.
  test "the checkout's filters, diff drivers, hooks and fsmonitor never run", ctx do
    orchard(ctx.repo)
    marks = Path.join(ctx.base, "marks")
    tools = Path.join(ctx.base, "tools")
    File.mkdir_p!(marks)
    File.mkdir_p!(tools)
    mark = Path.join(tools, "mark.sh")
    File.write!(mark, "#!/bin/sh\ntouch \"#{marks}/$1\"\ncat\n")
    File.chmod!(mark, 0o755)
    hook = Path.join(ctx.repo, ".git/hooks/post-index-change")
    File.write!(hook, "#!/bin/sh\ntouch \"#{marks}/hook\"\n")
    File.chmod!(hook, 0o755)
    write(ctx.repo, %{".gitattributes" => "* filter=mark diff=mark\n"})

    for {key, value} <- [
          {"filter.mark.clean", "#{mark} clean"},
          {"filter.mark.smudge", "#{mark} smudge"},
          {"diff.mark.command", "#{mark} diff"},
          {"diff.mark.textconv", "#{mark} textconv"},
          {"core.fsmonitor", mark}
        ],
        do: git(ctx.repo, ["config", key, value])

    git(ctx.repo, ~w(diff))
    git(ctx.repo, ~w(status --short))
    assert {:ok, [_ | _] = control} = File.ls(marks)
    for name <- control, do: SafeRm.rm!(Path.join(marks, name))

    assert {:ok, %{files: [_ | _] = files}} = Changes.page(ctx.s, ctx.task, %{})
    for %{file_id: id, added: n} <- files, n != nil, do: diff(ctx, id)
    assert_received {:kept, %{changed: 7}}
    assert {:ok, %{changed: 7}} = Changes.state(ctx.task, ctx.s.opts)
    assert File.ls(marks) == {:ok, []}
  end

  # A partial clone fetches a missing object from its promisor remote, here
  # one whose URL runs a command; Git before 2.45 ignores GIT_NO_LAZY_FETCH,
  # so only the transports Code allows (none) keep it from running. The
  # control proves the checkout's own Git would run it.
  test "a partial clone's promisor remote never runs, for a missing blob or tree", ctx do
    write(ctx.repo, %{"lib/deep/plan.md" => "Plant pears.\n", "lib/rules.md" => "Pick.\n"})
    commit(ctx.repo)
    marks = Path.join(ctx.base, "marks")
    File.mkdir_p!(marks)

    for {key, value} <- [
          {"core.repositoryformatversion", "1"},
          {"extensions.partialclone", "origin"},
          {"remote.origin.url", "ext::sh -c touch% #{marks}/fetched"},
          {"remote.origin.promisor", "true"},
          {"protocol.ext.allow", "always"}
        ],
        do: git(ctx.repo, ["config", key, value])

    write(ctx.repo, %{"lib/rules.md" => "Pick ripe fruit.\n"})
    blob = ctx.repo |> git_out(~w(rev-parse HEAD:lib/rules.md)) |> String.trim()
    tree = ctx.repo |> git_out(~w(rev-parse HEAD:lib/deep)) |> String.trim()
    drop!(ctx.repo, blob)
    attempt(ctx.repo, ["cat-file", "blob", blob])
    assert File.ls(marks) == {:ok, ["fetched"]}
    SafeRm.rm!(Path.join(marks, "fetched"))

    assert {:error, _} = Changes.page(ctx.s, ctx.task, %{})
    assert {:ok, _} = Changes.state(ctx.task, ctx.s.opts)
    drop!(ctx.repo, tree)
    assert {:error, _} = Changes.page(ctx.s, ctx.task, %{})
    assert File.ls(marks) == {:ok, []}
    attempt(ctx.repo, ~w(ls-tree -r HEAD))
    assert File.ls(marks) == {:ok, ["fetched"]}
  end

  defp drop!(repo, oid),
    do:
      SafeRm.rm!(
        Path.join([repo, ".git/objects", binary_part(oid, 0, 2), binary_part(oid, 2, 38)])
      )

  # The checkout's own Git, whatever it answers.
  defp attempt(dir, args) do
    opts = [
      cwd: dir,
      env_mode: :replace,
      env: [{"HOME", dir}, {"GIT_CONFIG_NOSYSTEM", "1"}, {"PATH", "/usr/bin:/bin"}],
      stderr: :discard,
      timeout_ms: 10_000
    ]

    assert {:ok, %{}} = CommandRunner.run(System.find_executable("git"), ["-C", dir | args], opts)
  end

  # The checkout the first test describes: at `lib/` a staged new file, a
  # modified text file and binary file, a deleted file, an exact rename and
  # an untracked file; besides them an ignored file, an excluded folder, a
  # dot file and a change outside `lib/`.
  defp orchard(repo) do
    write(repo, %{
      "lib/harvest.ex" => "defmodule Harvest do\nend\n",
      "lib/rules.md" => "Pick ripe fruit first.\nLeave the green ones.\n",
      "lib/ladders.md" => "Two ladders.\n",
      "lib/logo.bin" => <<0, 1, 2, 3>>,
      "docs/old.txt" => "Outside the session's folder.\n",
      ".gitignore" => "*.log\n"
    })

    commit(repo)

    write(repo, %{
      "lib/harvest.ex" => "defmodule Harvest do\n  # Retry three times.\nend\n",
      "lib/logo.bin" => <<0, 1, 2, 4>>,
      "lib/crates.ex" => "defmodule Crates do\nend\n",
      "lib/notes/weights.md" => "Pears: 4 kg.\n",
      "lib/picking.log" => "Ignored.\n",
      "lib/node_modules/left.js" => "Excluded.\n",
      "lib/.env" => "PEARS=4\n",
      "docs/old.txt" => "Changed outside.\n"
    })

    File.rename!(Path.join(repo, "lib/rules.md"), Path.join(repo, "lib/notes/rules.md"))
    SafeRm.rm!(Path.join(repo, "lib/ladders.md"))
    git(repo, ~w(add -- lib/crates.ex))
  end

  defp capped(ctx, caps), do: %{ctx.s | opts: Keyword.put(ctx.s.opts, :change_caps, caps)}

  defp with_opts(ctx, more), do: %{ctx.s | opts: Keyword.merge(ctx.s.opts, more)}

  # The files hashed since the last look, by name.
  defp hashed(names \\ []) do
    receive do
      {:hashing, name} -> hashed([name | names])
    after
      0 -> Enum.sort(names)
    end
  end

  defp write(repo, files) do
    for {name, bytes} <- files do
      path = Path.join(repo, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, bytes)
    end
  end

  defp commit(repo) do
    unless File.dir?(Path.join(repo, ".git")), do: git(repo, ~w(init -q -b main))
    git(repo, ~w(add -A))
    who = ~w(-c user.name=Fixture -c user.email=fixture@example.test)
    git(repo, who ++ ~w(commit -q -m init))
  end

  # The diff a handle opens, as its one chunk serves it.
  defp diff(ctx, id) do
    asked = %{"file_id" => id, "view" => "diff"}
    assert {:ok, %{blob_id: blob, sha256: sha}} = Preview.open(ctx.s, ctx.task, asked)
    fetch = %{"blob_id" => blob, "sha256" => sha, "offset" => 0}
    assert {:ok, %{data: data, done: true}} = Preview.fetch(ctx.s, ctx.task, fetch)
    Base.decode64!(data)
  end

  defp state(branch, commit, changed, worktree),
    do: %{branch: branch, commit: commit, changed: changed, worktree: worktree}

  defp git_out(dir, args) do
    opts = [
      cwd: dir,
      env_mode: :replace,
      env: [{"HOME", dir}, {"GIT_CONFIG_NOSYSTEM", "1"}, {"PATH", "/usr/bin:/bin"}],
      stderr: :discard,
      timeout_ms: 10_000
    ]

    assert {:ok, %{exit: 0, stdout: out}} =
             CommandRunner.run(System.find_executable("git"), ["-C", dir | args], opts)

    out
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
