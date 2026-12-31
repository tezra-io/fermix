defmodule FermixCore.Coding.OriginTest do
  @moduledoc """
  Which GitHub project a folder's repository belongs to, read from the address of its
  remote `origin` as Git's own settings of that folder have it. Every Git call a test makes
  names its own throwaway repository.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Changes
  alias FermixCore.Coding.Executor.Origin
  alias FermixCore.CommandRunner
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.SafeRm

  @project "github.com/harbor-lab/ledger-api"
  @token "ghp_" <> String.duplicate("Ab3", 12)

  setup do
    root = SafeRm.make_tmp_dir!("coding-origin")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    {:ok, base} = PathPolicy.resolve_links(root)
    repo = Path.join(base, "ledger")
    File.mkdir_p!(repo)
    git(repo, ~w(init -q -b main))
    %{base: base, repo: repo}
  end

  test "is its host and path, however the address is written", ctx do
    for address <- [
          "https://github.com/harbor-lab/ledger-api",
          "https://github.com/harbor-lab/ledger-api.git",
          "https://github.com/harbor-lab/ledger-api/",
          "https://github.com/harbor-lab/ledger-api.git/",
          "https://github.com:443/harbor-lab/ledger-api.git",
          "http://github.com/harbor-lab/ledger-api.git",
          "HTTPS://GitHub.com/harbor-lab/ledger-api.git",
          "https://someone@github.com/harbor-lab/ledger-api.git",
          "https://someone:#{@token}@github.com/harbor-lab/ledger-api.git",
          "https://#{@token}@github.com/harbor-lab/ledger-api",
          "https://x-access-token:#{@token}@github.com/harbor-lab/ledger-api.git",
          "https://someone@example.test:p@ss@github.com/harbor-lab/ledger-api.git",
          "ssh://git@github.com/harbor-lab/ledger-api.git",
          "ssh://git@github.com:22/harbor-lab/ledger-api.git",
          "git://github.com/harbor-lab/ledger-api.git",
          "git@github.com:harbor-lab/ledger-api.git",
          "git@github.com:harbor-lab/ledger-api",
          "git@github.com:/harbor-lab/ledger-api.git",
          "org-4711@github.com:harbor-lab/ledger-api.git",
          "github.com:harbor-lab/ledger-api.git"
        ],
        do: assert(origin(ctx.repo, address) == {:ok, @project}, address)

    assert origin(ctx.repo, "git@github.com:Harbor-Lab/ledger.api_v2.git") ==
             {:ok, "github.com/Harbor-Lab/ledger.api_v2"}
  end

  # Nothing is made of an address that is not one of a project on GitHub: not a part of it, and
  # not a project of the same name somewhere else.
  test "is nothing for any other address", ctx do
    for address <- [
          "https://git.example.test/harbor-lab/ledger-api.git",
          "git@git.example.test:harbor-lab/ledger-api.git",
          "https://github.com.example.test/harbor-lab/ledger-api.git",
          "https://notgithub.com/harbor-lab/ledger-api.git",
          "https://github.com@example.test/harbor-lab/ledger-api.git",
          "https://example.test/github.com/harbor-lab/ledger-api.git",
          "https://example.test/@github.com/harbor-lab/ledger-api.git",
          "git@work-github:harbor-lab/ledger-api.git",
          "https://github.com/harbor-lab",
          "https://github.com/harbor-lab/ledger-api/tree/main",
          "https://github.com//ledger-api.git",
          "https://github.com/harbor-lab/.git",
          "https://github.com/harbor-lab/..",
          "https://github.com/#{@token}/ledger-api.git",
          "https://github.com/harbor-lab/ledger-api?token=#{@token}",
          "https://github.com/harbor-lab/ledger-api##{@token}",
          "https://github.com/harbor-lab/ledger api.git",
          "https://github.com/harbor-lab/ledger-api.git\nhttps://github.com/other/one",
          "https://github.com/harbor-lab/" <> String.duplicate("a", 101),
          "ext::sh -c true",
          "file:///srv/github.com/harbor-lab/ledger-api.git",
          "/srv/github.com/harbor-lab/ledger-api.git",
          "../ledger-api.git",
          <<"https://github.com/harbor-lab/", 0xFF, 0xFE>>
        ],
        do: assert(origin(ctx.repo, address) == {:ok, nil}, inspect(address))
  end

  test "is asked of the remote `origin` alone", ctx do
    assert Origin.project(ctx.repo, []) == {:ok, nil}
    git(ctx.repo, ["config", "remote.upstream.url", "git@github.com:harbor-lab/ledger-api.git"])
    assert Origin.project(ctx.repo, []) == {:ok, nil}
    assert origin(ctx.repo, "https://git.example.test/harbor-lab/ledger-api.git") == {:ok, nil}
  end

  # Git fetches from the first and pushes to them all.
  test "is the first of several addresses", ctx do
    git(ctx.repo, ["config", "remote.origin.url", "git@github.com:harbor-lab/ledger-api.git"])
    mirror = "https://git.example.test/mirror/ledger-api.git"
    git(ctx.repo, ["config", "--add", "remote.origin.url", mirror])
    assert Origin.project(ctx.repo, []) == {:ok, @project}
  end

  test "is the same in a linked worktree", ctx do
    File.write!(Path.join(ctx.repo, "a.md"), "One.\n")
    git(ctx.repo, ~w(add -A))
    git(ctx.repo, ~w(-c user.name=t -c user.email=t@example.test commit -q -m init))
    linked = Path.join(ctx.base, "ledger-fix")
    git(ctx.repo, ["worktree", "add", "-q", "-b", "fix", linked])
    assert origin(ctx.repo, "git@github.com:harbor-lab/ledger-api.git") == {:ok, @project}
    assert Origin.project(linked, []) == {:ok, @project}
  end

  test "is a fault where Git cannot read the folder's settings", ctx do
    File.write!(Path.join(ctx.repo, ".git/config"), "[remote \"origin\"\n\turl = #{@token}\n")
    assert Origin.project(ctx.repo, []) == {:error, :invalid_git_directory}

    assert Origin.project(ctx.repo, find_executable: fn _ -> nil end) ==
             {:error, :git_unavailable}
  end

  describe "a folder's Git state" do
    test "has it beside the branch, and says nothing of it where there is none", ctx do
      assert {:ok, plain} = state(ctx.repo)
      assert plain == %{branch: "main", commit: nil, changed: nil, worktree: nil}
      assert {:ok, @project} = origin(ctx.repo, "git@github.com:harbor-lab/ledger-api.git")
      assert state(ctx.repo) == {:ok, Map.put(plain, :repository, @project)}
    end

    # It is read with the branch, by one more run of Git. Nothing else of the folder is asked
    # for a session whose harness does not work there.
    test "costs one run of Git, and no other for a harness that works elsewhere", ctx do
      test = self()
      git = System.find_executable("git")
      counted = [find_executable: fn "git" -> send(test, :ran) && git end]
      assert {:ok, @project} = origin(ctx.repo, "git@github.com:harbor-lab/ledger-api.git")
      assert Origin.project(ctx.repo, counted) == {:ok, @project}
      assert runs() == 1

      session = %{root: ctx.repo, cwd: ctx.repo, agent: "paper"}
      assert {:ok, %{branch: nil, repository: @project}} = Changes.state(session, counted)
      assert runs() == 1
    end

    test "is nothing for a folder outside Git, and for a bare repository", ctx do
      outside = Path.join(ctx.base, "notes")
      File.mkdir_p!(outside)
      assert state(outside) == {:ok, nil}

      bare = Path.join(ctx.base, "ledger.git")
      File.mkdir_p!(bare)
      git(bare, ~w(init -q --bare))
      git(bare, ["config", "remote.origin.url", "git@github.com:harbor-lab/ledger-api.git"])
      assert state(bare) == {:ok, nil}
    end
  end

  defp state(root),
    do: Changes.state(%{root: root, cwd: root}, home: Path.join(root, "private"), protected: [])

  defp runs do
    receive do
      :ran -> 1 + runs()
    after
      0 -> 0
    end
  end

  defp origin(repo, address) do
    git(repo, ["config", "remote.origin.url", address])
    Origin.project(repo, [])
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
