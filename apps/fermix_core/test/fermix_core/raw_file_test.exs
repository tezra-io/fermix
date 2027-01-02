defmodule FermixCore.RawFileTest do
  @moduledoc """
  `FermixCore.RawFile` answers as the `File` function each is named for, from
  the calling process: these hold the answers of the calls that read and make,
  and that none of them asks the VM's one file server. `rm/1` and `rm_rf/1` are
  held through `FermixTestSupport.SafeRm`, the guard every test deletes
  through, which runs them (`test_support/safe_rm_test.exs`). async: false: one
  case watches the VM-wide server (`FermixTestSupport.FileServerCalls`).
  """
  use ExUnit.Case, async: false

  alias FermixCore.RawFile
  alias FermixTestSupport.FileServerCalls
  alias FermixTestSupport.SafeRm

  setup do
    dir = SafeRm.make_tmp_dir!("raw-file")
    on_exit(fn -> SafeRm.rm_rf(dir) end)
    %{dir: dir}
  end

  describe "mkdir_p/1" do
    test "makes a folder and the parents it lacks, and a folder there already is made", %{
      dir: dir
    } do
      deep = Path.join(dir, "a/b/c")

      assert RawFile.mkdir_p(deep) == :ok
      assert File.dir?(deep)
      assert RawFile.mkdir_p(deep) == :ok
    end

    test "a file in the way is refused as File.mkdir_p/1 refuses it", %{dir: dir} do
      file = Path.join(dir, "file")
      File.write!(file, "x")

      assert RawFile.mkdir_p(file) == {:error, :enotdir}
      assert RawFile.mkdir_p(file) == File.mkdir_p(file)
      assert RawFile.mkdir_p(Path.join(file, "under")) == File.mkdir_p(Path.join(file, "under"))
    end

    test "a path the system cannot take is refused, not raised" do
      assert RawFile.mkdir_p("/fermix-absent/with\0nul") == {:error, :badarg}
    end

    # The empty path climbs to the current folder, as a relative one does once
    # the current folder is gone: the leaf is tried once more, not climbed to
    # the depth cap.
    test "a path with nothing to make it in is refused as File.mkdir_p/1 refuses it" do
      assert RawFile.mkdir_p("") == {:error, :enoent}
      assert RawFile.mkdir_p("") == File.mkdir_p("")
    end
  end

  describe "ls/1, lstat/1 and stat/1" do
    test "answer as File does for what is there and what is not", %{dir: dir} do
      file = Path.join(dir, "one.txt")
      File.write!(file, "one")
      File.ln_s!(file, Path.join(dir, "link"))
      absent = Path.join(dir, "absent")

      assert RawFile.ls(dir) == File.ls(dir)
      assert RawFile.ls(absent) == File.ls(absent)
      assert RawFile.lstat(file) == File.lstat(file)
      assert RawFile.lstat(Path.join(dir, "link")) == File.lstat(Path.join(dir, "link"))
      assert RawFile.lstat(absent) == File.lstat(absent)

      for path <- [file, Path.join(dir, "link"), dir, absent],
          do: assert(RawFile.stat(path) == File.stat(path))

      assert {:ok, %File.Stat{type: :regular}} = RawFile.stat(Path.join(dir, "link"))
      assert RawFile.stat("/fermix-absent/with\0nul") == {:error, :badarg}
    end
  end

  test "read_link/1 answers as File.read_link/1", %{dir: dir} do
    link = Path.join(dir, "link")
    File.ln_s!("naïve/one.txt", link)

    assert RawFile.read_link(link) == {:ok, "naïve/one.txt"}

    for path <- [link, dir, link <> "s"],
        do: assert(RawFile.read_link(path) == File.read_link(path))
  end

  test "read/2 gives a file up to a length", %{dir: dir} do
    file = Path.join(dir, "one.txt")
    File.write!(file, "")
    assert RawFile.read(file, 4) == {:ok, ""}
    File.write!(file, "three")
    assert RawFile.read(file, 4) == {:ok, "thre"}
    assert RawFile.read(file, 64) == {:ok, "three"}
    assert RawFile.read(Path.join(dir, "absent"), 4) == {:error, :enoent}
  end

  test "find_executable/1 finds a program as System.find_executable/1 does" do
    assert "/" <> _ = RawFile.find_executable("sh")

    for name <- ~w(sh git diff fermix-absent),
        do: assert(RawFile.find_executable(name) == System.find_executable(name), name)
  end

  test "none of it asks the file server", %{dir: dir} do
    file = Path.join(dir, "tree/a/one.txt")

    {_result, requests} =
      FileServerCalls.requests(fn ->
        :ok = RawFile.mkdir_p(Path.dirname(file))
        :ok = :file.write_file(file, "one", [:raw])
        {:ok, ["one.txt"]} = RawFile.ls(Path.dirname(file))
        {:ok, %File.Stat{type: :regular}} = RawFile.lstat(file)
        {:ok, %File.Stat{type: :regular}} = RawFile.stat(file)
        {:ok, "one"} = RawFile.read(file, 64)
        {:error, :einval} = RawFile.read_link(file)
        "/" <> _ = RawFile.find_executable("sh")
      end)

    assert requests == []
  end
end
