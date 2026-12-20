defmodule FermixCore.Coding.CheckoutTest do
  # A repository with no commit, or a folder outside Git, has no commit to
  # compare with. A repository Git cannot read is that fault: never "no
  # commit", and never evidence that is merely unavailable.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Checkout
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.CommandRunner
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.SafeRm

  setup do
    root = SafeRm.make_tmp_dir!("coding-checkout")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    # Git reports a checkout's physical path (macOS's tmp is a link).
    {:ok, root} = PathPolicy.resolve_links(root)
    %{root: root}
  end

  test "a checkout has no commit only when Git says so; a repository it cannot read keeps that fault",
       ctx do
    plain = folder(ctx, "plain")
    assert Checkout.head(plain) == {:error, :no_commit}

    repo = folder(ctx, "repo")
    git(repo, ~w(init -q))
    assert Checkout.head(repo) == {:error, :no_commit}

    commit(repo, "notes.txt", "The retry waits.\n")
    assert {:ok, base} = Checkout.head(repo)
    assert base =~ ~r/\A[a-f0-9]{40}(?:[a-f0-9]{24})?\z/

    unreadable(repo)
    assert Checkout.head(repo) == {:error, :invalid_git_directory}
    assert Checkout.head(Path.join(ctx.root, "gone")) == {:error, :invalid_git_directory}
  end

  # A Git call ends at its limit or at the deadline its caller gives, which
  # is the computer not answering in time, never Git missing from it.
  test "Git past its time limit is a timeout, and a deadline already past runs nothing", ctx do
    repo = folder(ctx, "repo")
    marks = folder(ctx, "marks")
    slow = Path.join(ctx.root, "slow-git")
    File.write!(slow, "#!/bin/sh\ntouch \"#{marks}/ran\"\nexec sleep 60\n")
    File.chmod!(slow, 0o755)
    opts = [find_executable: fn "git" -> slow end]
    now = System.monotonic_time(:millisecond)

    assert Checkout.head(repo, [{:deadline, now} | opts]) == {:error, :executor_timeout}
    assert File.ls(marks) == {:ok, []}
    soon = [{:deadline, System.monotonic_time(:millisecond) + 300} | opts]
    assert Checkout.head(repo, soon) == {:error, :executor_timeout}
  end

  test "a file's evidence names a Git fault as Git's; only a file it cannot review is unavailable",
       ctx do
    repo = folder(ctx, "repo")
    git(repo, ~w(init -q))
    commit(repo, "notes.txt", "The retry waits.\n")
    commit(repo, "sample.bin", <<0, 159, 146, 150>>)
    {:ok, base} = Checkout.head(repo)
    t = %{root: repo, cwd: repo}
    notes = working(repo, "notes.txt", "The retry waits twice.\n")

    assert {:ok, %{unstaged: true, staged: false}} = Checkout.evidence(t, notes, base)

    assert Checkout.evidence(t, working(repo, "sample.bin", <<0, 1>>), base) ==
             {:error, :evidence_unavailable}

    unreadable(repo)
    assert Checkout.evidence(t, notes, base) == {:error, :invalid_git_directory}
  end

  test "a committed version names a Git fault as Git's; only a name Git cannot take is not compared",
       ctx do
    repo = folder(ctx, "repo")
    git(repo, ~w(init -q))
    commit(repo, "notes.txt", "The retry waits.\n")
    {:ok, base} = Checkout.head(repo)
    t = %{root: repo, cwd: repo}

    assert Checkout.version(t, "notes.txt", base) == {:ok, "The retry waits.\n"}
    assert Checkout.version(t, "absent.txt", base) == {:ok, ""}
    assert Checkout.version(t, "notes.txt", "main") == {:error, :diff_unavailable}

    unreadable(repo)
    assert Checkout.version(t, "notes.txt", base) == {:error, :invalid_git_directory}
  end

  # A computer without Git says so, never that it could not compare. The
  # finder answers for this case alone; the VM's `PATH` stays as it is.
  test "a computer without Git answers git_unavailable", ctx do
    none = [find_executable: fn _tool -> nil end]
    t = %{root: ctx.root, cwd: ctx.root}
    assert Checkout.head(ctx.root, none) == {:error, :git_unavailable}

    assert Checkout.version(t, "notes.txt", String.duplicate("a", 40), none) ==
             {:error, :git_unavailable}
  end

  defp folder(ctx, name) do
    dir = Path.join(ctx.root, name)
    File.mkdir_p!(dir)
    dir
  end

  defp commit(dir, name, bytes) do
    File.write!(Path.join(dir, name), bytes)
    git(dir, ["add", "--", name])
    git(dir, ~w(-c user.name=Fixture -c user.email=fixture@example.test commit -q -m) ++ [name])
  end

  defp working(dir, name, bytes) do
    File.write!(Path.join(dir, name), bytes)
    %{relative: name, bytes: bytes, sha256: Files.sha256(bytes), size: byte_size(bytes)}
  end

  # Git can no longer read the repository's metadata; the folder stays.
  defp unreadable(dir) do
    dot = Path.join(dir, ".git")
    File.chmod!(dot, 0o000)
    on_exit(fn -> File.chmod(dot, 0o755) end)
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
