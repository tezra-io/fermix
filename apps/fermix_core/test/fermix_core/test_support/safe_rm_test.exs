defmodule FermixTestSupport.SafeRmTest do
  @moduledoc """
  `FermixTestSupport.SafeRm` stands between a test's cleanup and a host-wiping
  delete (AGENTS.md, *Hermetic tests*): it deletes only under a marked test
  folder or a Fermix-named folder in the system temp folder, never a protected
  or shallow path. Nearly every test runs it, so it does its file work in the
  test's own process, not through the VM's one file server that every other
  test's file calls queue behind.

  Each refusal case names a path that does not exist, so a broken guard has
  nothing real to delete. The removal is `FermixCore.RawFile`'s, held here
  because every test deletes through this guard. async: false: the file-server cases watch that
  VM-wide server.
  """
  use ExUnit.Case, async: false

  alias FermixTestSupport.FileServerCalls
  alias FermixTestSupport.SafeRm

  setup do
    dir = SafeRm.make_tmp_dir!("safe-rm")
    on_exit(fn -> SafeRm.rm_rf(dir) end)
    %{dir: dir}
  end

  describe "what it deletes" do
    test "a tree in a marked folder, a symlink in it removed and not followed", %{dir: dir} do
      outside = SafeRm.make_tmp_dir!("safe-rm-outside")
      on_exit(fn -> SafeRm.rm_rf(outside) end)
      kept = Path.join(outside, "kept.txt")
      File.write!(kept, "kept")

      tree = Path.join(dir, "tree")
      File.mkdir_p!(Path.join(tree, "a/b"))
      File.write!(Path.join(tree, "a/b/c.txt"), "c")
      File.ln_s!(outside, Path.join(tree, "a/outside"))

      assert SafeRm.rm_rf(tree) == :ok
      refute File.exists?(tree)
      assert File.read!(kept) == "kept"
    end

    # Read from the current folder, the link would name a file of the
    # checkout's own, which is protected where the checkout is in a home.
    test "a relative link that points beside itself", %{dir: dir} do
      notes = Path.join(dir, "notes.md")
      link = Path.join(dir, "latest.md")
      File.write!(notes, "Notes.")
      File.ln_s!("notes.md", link)
      assert SafeRm.rm(link) == :ok
      assert {:error, :enoent} = File.lstat(link)
      assert File.read!(notes) == "Notes."
    end

    test "a file, and a file already gone", %{dir: dir} do
      file = Path.join(dir, "one.txt")
      File.write!(file, "one")

      assert SafeRm.rm(file) == :ok
      refute File.exists?(file)
      assert SafeRm.rm(file) == :ok
      assert SafeRm.rm_rf(file) == :ok
    end

    test "a path under a file, which is not there", %{dir: dir} do
      file = Path.join(dir, "one.txt")
      File.write!(file, "one")

      assert SafeRm.rm_rf(Path.join(file, "under")) == :ok
      assert File.read!(file) == "one"
    end

    test "a tree as deep as any a test builds", %{dir: dir} do
      tree = Path.join(dir, "deep")
      leaf = Path.join([tree | List.duplicate("d", 80)])
      File.mkdir_p!(leaf)
      File.write!(Path.join(leaf, "end.txt"), "end")

      assert SafeRm.rm_rf(tree) == :ok
      refute File.exists?(tree)
    end

    test "an empty folder it cannot list, and the folders beside it", %{dir: dir} do
      tree = Path.join(dir, "tree")
      unreadable = Path.join(tree, "unreadable")
      File.mkdir_p!(unreadable)
      File.mkdir_p!(Path.join(tree, "beside"))
      File.chmod!(unreadable, 0o000)
      on_exit(fn -> File.chmod(unreadable, 0o700) end)

      assert SafeRm.rm_rf(tree) == :ok
      refute File.exists?(tree)
    end

    test "an entry it cannot remove stays and is the error, and the rest goes", %{dir: dir} do
      tree = Path.join(dir, "tree")
      locked = Path.join(tree, "locked")
      kept = Path.join(locked, "kept.txt")
      File.mkdir_p!(locked)
      File.write!(kept, "kept")
      File.write!(Path.join(tree, "a-beside.txt"), "beside")
      File.write!(Path.join(tree, "z-beside.txt"), "beside")
      File.chmod!(locked, 0o500)
      on_exit(fn -> File.chmod(locked, 0o700) end)

      assert SafeRm.rm_rf(tree) == {:error, {:eacces, kept}}
      assert_raise ArgumentError, ~r/eacces/, fn -> SafeRm.rm_rf!(tree) end
      assert File.ls!(tree) == ["locked"]
      assert File.read!(kept) == "kept"
    end

    test "a Fermix-named folder in the system temp folder, unmarked" do
      unmarked =
        Path.join([System.tmp_dir!(), "fermix-test", "fermix-unmarked-#{unique()}"])

      File.mkdir_p!(Path.join(unmarked, "inner"))

      assert SafeRm.rm_rf(unmarked) == :ok
      refute File.exists?(unmarked)
    end

    test "a marked folder made where nothing was, its parents with it", %{dir: dir} do
      deep = Path.join(dir, "made/by/mark")

      assert SafeRm.mark!(deep) == :ok
      assert File.dir?(deep)
      assert File.exists?(Path.join(deep, ".fermix-test-root"))
    end
  end

  describe "what it refuses, deleting nothing" do
    test "a path under a protected folder" do
      for root <- [System.user_home!(), "/usr"] do
        path = Path.join(root, "fermix-absent-#{unique()}")
        assert SafeRm.rm_rf(path) == {:error, {:protected_path, path}}
      end
    end

    test "a path too near the root" do
      path = "/fermix-absent-#{unique()}"
      assert SafeRm.rm_rf(path) == {:error, {:path_too_shallow, path}}
    end

    test "a path neither in a marked folder nor in the system temp folder" do
      path = "/dev/fermix-absent-#{unique()}"
      assert SafeRm.rm_rf(path) == {:error, {:missing_test_marker, path}}
      assert SafeRm.rm(path) == {:error, {:missing_test_marker, path}}
    end

    test "a path whose folder does not exist, and no path at all" do
      parent = "/fermix-absent-#{unique()}"

      assert SafeRm.rm_rf(Path.join(parent, "inner")) ==
               {:error, {:unresolved_parent, :enoent, parent}}

      assert SafeRm.rm_rf("") == {:error, :invalid_path}
    end

    test "the raising forms raise" do
      path = "/dev/fermix-absent-#{unique()}"

      assert_raise ArgumentError, ~r/unsafe test cleanup rejected/, fn -> SafeRm.rm_rf!(path) end
      assert_raise ArgumentError, ~r/unsafe test cleanup rejected/, fn -> SafeRm.rm!(path) end
    end
  end

  describe "its file work stays in the test's process" do
    test "a marked folder is made with one look at the system temp folder" do
      {dir, requests} = FileServerCalls.requests(fn -> SafeRm.make_tmp_dir!("safe-rm-made") end)
      on_exit(fn -> SafeRm.rm_rf(dir) end)

      assert [{:read_file_info, tmp}] = requests
      assert Path.expand(tmp) == Path.expand(System.tmp_dir!())
    end

    test "a cleanup sends the file server nothing", %{dir: dir} do
      tree = Path.join(dir, "tree")
      File.mkdir_p!(Path.join(tree, "a"))
      File.write!(Path.join(tree, "a/b.txt"), "b")
      file = Path.join(dir, "one.txt")
      File.write!(file, "one")

      assert FileServerCalls.requests(fn -> SafeRm.rm_rf(tree) end) == {:ok, []}
      assert FileServerCalls.requests(fn -> SafeRm.rm(file) end) == {:ok, []}
      refute File.exists?(tree)
      refute File.exists?(file)
    end
  end

  defp unique, do: System.unique_integer([:positive])
end
