defmodule FermixCore.Coding.FileServerTest do
  @moduledoc """
  Each message to a session, and each look at one, finds its folder, that folder's repository
  and startup files, the session's own file and Git again. None of that asks the VM's one file
  server, which runs every `File` call to its end in turn: a turn asked it nearly two hundred
  times, and behind a busy one a test of seven turns ran past its minute. async: false: it
  watches that VM-wide server (`FermixTestSupport.FileServerCalls`).
  """
  use ExUnit.Case, async: false

  alias FermixCore.Coding.Executor.Checkout
  alias FermixCore.Coding.Executor.ClaudeTranscript
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.FileServerCalls
  alias FermixTestSupport.SafeRm

  @scope %{home: "home", owner: "main", executor_id: "this"}

  setup do
    made = SafeRm.make_tmp_dir!("code-file-server")
    on_exit(fn -> SafeRm.rm_rf!(made) end)
    {:ok, root} = PathPolicy.resolve_links(made)
    for name <- ~w(private work/deep/down), do: File.mkdir_p!(Path.join(root, name))
    private = Path.join(root, "private")
    %{root: root, opts: [home: private, os_home: private, protected: []]}
  end

  test "a folder is found, and that no repository holds it", %{root: root, opts: opts} do
    dir = Path.join(root, "work/deep/down")
    assert {{:ok, folder}, []} = asked(fn -> Folders.folder(dir, @scope, opts) end)
    assert %{root: ^dir, cwd: ^dir, project_id: nil} = folder
  end

  test "a linked worktree is found, and its main checkout", %{root: root, opts: opts} do
    main = Path.join(root, "work")
    tree = Path.join(root, "tree")
    meta = Path.join(main, ".git/worktrees/tree")
    for dir <- [tree, meta], do: File.mkdir_p!(dir)
    File.write!(Path.join(tree, ".git"), "gitdir: #{meta}\n")
    File.write!(Path.join(meta, "commondir"), "../..\n")
    File.write!(Path.join(meta, "gitdir"), Path.join(tree, ".git") <> "\n")

    assert {{:ok, %{root: ^tree, project_id: "" <> _}}, []} =
             asked(fn -> Folders.folder(tree, @scope, opts) end)

    assert {^main, []} = asked(fn -> Folders.main_checkout(tree) end)
  end

  test "the startup files of a folder are read", %{root: root} do
    work = Path.join(root, "work")
    File.mkdir_p!(Path.join(work, ".agents/skills/fix"))
    File.mkdir_p!(Path.join(work, ".claude"))
    File.write!(Path.join(work, ".agents/skills/fix/SKILL.md"), "# fix")
    File.write!(Path.join(work, ".claude/settings.json"), "{}")

    assert {{:ok, %{^work => files}}, []} = asked(fn -> VendorConfig.project(work, work) end)
    assert Enum.sort(Map.keys(files)) == [".agents/skills/fix/SKILL.md", ".claude/settings.json"]
  end

  test "Git is found, and a checkout without it is known", %{root: root} do
    assert {{:error, _not_a_repository}, []} = asked(fn -> Checkout.head(root, []) end)
  end

  # Its rows are read from an open file. To open one Fermix looks at it once more, by its time.
  test "a session's file is found by its ID among the folders of Claude Code", ctx do
    %{root: root} = ctx
    for n <- 1..20, do: File.mkdir_p!(Path.join(root, "private/projects/folder-#{n}"))

    task = %{
      native_id: "6b1d4c52-0f7e-4a39-9c1b-2f5d8e7a9c10",
      cwd: Path.join(root, "work"),
      agent: "claude"
    }

    opts = [claude_config_dir: Path.join(root, "private"), home: Path.join(root, "private")]

    assert {true, []} = asked(fn -> ClaudeTranscript.absent?(task, opts) end)
    assert {{:error, _}, []} = asked(fn -> ClaudeTranscript.resolve(task, opts) end)
  end

  defp asked(fun), do: FileServerCalls.requests(fun)
end
