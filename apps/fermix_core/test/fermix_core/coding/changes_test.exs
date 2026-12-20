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
      authorized?: fn -> true end
    }

    task = %{
      task_id: "t1",
      revision: 3,
      root: repo,
      cwd: repo,
      folder_id: "f1",
      project_id: "p1",
      account_id: "a",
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

    assert {:ok, %{files: first, total: total, next_cursor: cursor}} =
             Changes.page(ctx.s, ctx.task, %{})

    assert length(first) == 50 and is_binary(cursor)
    assert total == %{files: 60, added: 60, removed: 0}
    assert hd(first).name == "crates/crate1.md" and List.last(first).name == "crates/crate50.md"

    assert {:ok, %{files: rest, next_cursor: nil}} =
             Changes.page(ctx.s, ctx.task, %{"cursor" => cursor})

    assert Enum.map(rest, & &1.name) == Enum.map(51..60, &"crates/crate#{&1}.md")
    write(ctx.repo, %{"crates/crate61.md" => "Crate 61.\n"})
    assert Changes.page(ctx.s, ctx.task, %{"cursor" => cursor}) == {:error, :stale_page}
  end

  # Every handle a page gives fits a Code line beside the others.
  test "a page of the longest names fits one Code line", ctx do
    write(ctx.repo, %{"README.md" => "Orchard.\n"})
    commit(ctx.repo)
    deep = Enum.map_join(1..3, "/", &String.duplicate("#{&1}", 200))
    write(ctx.repo, Map.new(1..40, &{"#{deep}/#{String.pad_leading("#{&1}", 200, "p")}", "x\n"}))

    assert {:ok, %{files: files, next_cursor: cursor} = page} = Changes.page(ctx.s, ctx.task, %{})
    assert is_binary(cursor) and length(files) < 40
    frame = %{type: "coding_result", request_id: "r1", result: page}
    assert {:ok, line} = Protocol.encode_event(frame)
    assert byte_size(line) < 32_768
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

    linked = Path.join(ctx.base, "wt-pears")
    git(ctx.repo, ["worktree", "add", "-q", "-b", "pears", linked])
    task = %{ctx.task | root: linked, cwd: linked}
    assert Changes.state(task, opts) == {:ok, state("pears", short, 0, "wt-pears")}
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

    :atomics.put(ctx.moved, 1, 0)
    assert Changes.refresh(ctx.s, ctx.task) == :same
    assert_received {:kept, ^kept}
    refute_received {:coding_index, _}

    # Nothing is read in a folder the owner has not approved.
    assert Changes.refresh(ctx.s, %{ctx.task | folder_id: "f2"}) == :same
    refute_received {:kept, _}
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
    assert {:ok, %{changed: 7}} = Changes.state(ctx.task, ctx.s.opts)
    assert Changes.refresh(ctx.s, ctx.task) == :changed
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
