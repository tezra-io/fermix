defmodule FermixCore.Coding.WatcherTest do
  # async: false: one service of the computer's tells every program of its changes, and a Mac's
  # told some minutes late, and some never, while every other module here writes files too.
  use ExUnit.Case, async: false
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.SafeRm

  # How long the listener may say nothing of a change before that is made once more, and how
  # often. Whether and when the system tells it is the system's own, and no test here is about
  # that: a Mac does within a second as a rule, and a busy one never told one in twenty. It is
  # less in all than the minute a test has.
  @silent_ms 10_000
  @times 5

  # Each system compiles the tests of both, so what would warn on one is seen on the other.
  @system :os.type() |> elem(1)

  setup do
    root = SafeRm.make_tmp_dir!("code-observer")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    dir = Path.join(root, "projects")
    File.mkdir!(dir)
    %{source: %{vendor: "claude", dir: dir}, root: root}
  end

  test "overflow and startup are distinct from a file hint", ctx do
    assert :ready = Watcher.hint(ctx.source, "!ready")
    assert :overflow = Watcher.hint(ctx.source, "!overflow")
    assert :limited = Watcher.hint(ctx.source, "!limited")
    assert :ignore = Watcher.hint(ctx.source, Path.join(ctx.root, "private.jsonl"))
    assert :ignore = Watcher.hint(ctx.source, Path.join(ctx.source.dir, "not-a-session"))
  end

  test "a CLI history directory that is a link to another tree is never watched", ctx do
    alias_path = Path.join(ctx.root, "alias")
    File.ln_s!(ctx.root, alias_path)
    assert {:error, :invalid_watch_root} = Watcher.open(%{ctx.source | dir: alias_path})
  end

  # Claude Code keeps a file there for each of its processes alive now, which
  # says that who holds a session may have changed, never who does.
  describe "Claude Code's directory of live processes" do
    setup ctx do
      processes = Path.join(ctx.root, "sessions")
      File.mkdir!(processes)
      source = Watcher.source(%{vendor: "claude"}, claude_config_dir: ctx.root)
      assert source.dir == ctx.source.dir
      %{processes: processes, claude: source}
    end

    test "a file that comes, changes or goes there is a sign of its own", ctx do
      file = Path.join(ctx.processes, "4242.json")
      assert :holds = Watcher.hint(ctx.claude, file)
      File.write!(file, "{}")
      assert :holds = Watcher.hint(ctx.claude, file)
      assert :ignore = Watcher.hint(ctx.claude, Path.join(ctx.processes, "4242.json.tmp"))
      assert :ignore = Watcher.hint(ctx.claude, Path.join(ctx.processes, "deeper/4242.json"))
      assert :ignore = Watcher.hint(ctx.claude, Path.join(ctx.claude.dir, "orchard/tool.json"))
      assert :ignore = Watcher.hint(ctx.source, file)
      # No session's history is ever read from there.
      assert :ignore = Watcher.hint(ctx.claude, Path.join(ctx.processes, "4242.jsonl"))
      assert :ignore = Watcher.check(ctx.claude, file)
    end

    test "is seen by the bundled listener, and one that is missing or a link leaves the rest watched",
         ctx do
      port = started(ctx.claude)
      write = fn -> File.write!(Path.join(ctx.processes, "4242.json"), "{}") end
      write.()
      assert :holds = told(port, ctx.claude, :holds, write)
      :ok = Watcher.close([port])

      SafeRm.rm_rf!(ctx.processes)
      :ok = Watcher.close([started(ctx.claude)])
      File.ln_s!(ctx.root, ctx.processes)
      :ok = Watcher.close([started(ctx.claude)])

      # With no session kept yet there is nothing to watch, as before.
      SafeRm.rm_rf!(ctx.claude.dir)
      assert {:error, :no_session_directory} = Watcher.open(ctx.claude)
    end
  end

  test "the bundled listener says that it started, then names a session file that changes", ctx do
    repo = Path.join(ctx.source.dir, "orchard")
    File.mkdir!(repo)
    port = started(ctx.source)
    File.write!(Path.join(repo, "notes.txt"), "no session\n")
    write = fn -> File.write!(Path.join(repo, "first.jsonl"), "{}\n") end
    write.()
    seen = Path.join(real(ctx.source.dir), "orchard/first.jsonl")
    assert {:ok, ^seen} = told(port, ctx.source, {:ok, seen}, write)
    :ok = Watcher.close([port])
    assert Port.info(port) == nil
  end

  describe "on a Mac" do
    @describetag skip: if(@system == :darwin, do: false, else: "the Mac's own listener")

    test "the bundled Mac listener follows new folders, and asks for a full scan when a folder moves",
         ctx do
      port = started(ctx.source)
      repo = Path.join(ctx.source.dir, "orchard/deeper")
      File.mkdir_p!(repo)
      write = fn -> File.write!(Path.join(repo, "first.jsonl"), "{}\n") end
      write.()
      file = Path.join(real(ctx.source.dir), "orchard/deeper/first.jsonl")
      assert {:ok, ^file} = told(port, ctx.source, {:ok, file}, write)

      # The move names the folder alone, none of the sessions in it.
      move = fn -> moved!(Path.dirname(repo), Path.join(ctx.source.dir, "garden")) end
      move.()
      assert :overflow = told(port, ctx.source, :overflow, move)
      :ok = Watcher.close([port])
    end

    test "a store that is removed asks for a full scan", ctx do
      port = started(ctx.source)
      SafeRm.rm_rf!(ctx.source.dir)

      again = fn ->
        File.mkdir!(ctx.source.dir)
        SafeRm.rm_rf!(ctx.source.dir)
      end

      assert :overflow = told(port, ctx.source, :overflow, again)
      :ok = Watcher.close([port])
    end

    test "a store whose folder moves away asks for a full scan", ctx do
      port = started(ctx.source)
      away = ctx.root <> "-away"
      on_exit(fn -> SafeRm.rm_rf!(away) end)
      moved!(ctx.root, away)
      assert :overflow = told(port, ctx.source, :overflow, fn -> moved!(ctx.root, away) end)
      :ok = Watcher.close([port])
    end

    test "a session file whose path is no single line asks for a full scan", ctx do
      port = started(ctx.source)
      write = fn -> File.write!(Path.join(ctx.source.dir, "two\nlines.jsonl"), "{}\n") end
      write.()
      assert :overflow = told(port, ctx.source, :overflow, write)
      :ok = Watcher.close([port])
    end
  end

  describe "on Linux" do
    @describetag skip: if(@system == :linux, do: false, else: "Linux's own listener")

    test "one unrepresentable folder reports incomplete coverage and preserves other watches",
         ctx do
      File.mkdir!(Path.join(ctx.source.dir, "invalid\nname"))
      folder = Path.join(ctx.source.dir, "valid")
      File.mkdir!(folder)
      assert {:ok, [port]} = Watcher.open(ctx.source)

      try do
        assert_receive {^port, {:data, {:eol, "!limited"}}}, 10_000
        file = Path.join(folder, "still-here.jsonl")
        File.write!(file, "{}\n")
        assert_receive {^port, {:data, {:eol, ^file}}}, 10_000
      after
        :ok = Watcher.close([port])
      end
    end

    test "the bundled Linux observer follows new nested stores, then stops when its port closes",
         ctx do
      assert {:ok, [port]} = Watcher.open(ctx.source)

      try do
        assert_receive {^port, {:data, {:eol, "!ready"}}}, 10_000
        repo = Path.join(ctx.source.dir, "nested")
        File.mkdir!(repo)
        assert_receive {^port, {:data, {:eol, "!overflow"}}}, 10_000
        file = Path.join(repo, "first.jsonl")
        File.write!(file, "one\n")
        assert_receive {^port, {:data, {:eol, ^file}}}, 10_000
        replacement = Path.join(repo, "next.jsonl")
        File.rename!(file, replacement)
        assert_receive {^port, {:data, {:eol, ^replacement}}}, 10_000
        File.write!(file, "new\n")
        assert_receive {^port, {:data, {:eol, ^file}}}, 10_000
        File.ln_s!(ctx.root, Path.join(repo, "escape"))
        File.write!(Path.join(ctx.root, "private.jsonl"), "outside\n")
        barrier = Path.join(repo, "after.jsonl")
        File.write!(barrier, "next\n")
        assert_receive {^port, {:data, {:eol, ^barrier}}}, 10_000
        outside = Path.join(repo, "escape/private.jsonl")
        refute_received {^port, {:data, {:eol, ^outside}}}
      after
        :ok = Watcher.close([port])
      end

      assert Port.info(port) == nil
    end
  end

  defp started(source) do
    assert {:ok, [port]} = Watcher.open(source)
    assert_receive {^port, {:data, {:eol, "!ready"}}}, 10_000
    port
  end

  # What the listener says until it says the wanted thing. A busy computer may drop the change,
  # and say nothing or ask for a full scan instead: `again` makes it once more.
  defp told(port, source, wanted, again, times \\ @times, lines \\ 50)

  defp told(_port, _source, _wanted, _again, times, lines) when times == 0 or lines == 0,
    do: :never_told

  defp told(port, source, wanted, again, times, lines) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        hint = Watcher.hint(source, line)
        if hint == :overflow and wanted != :overflow, do: again.()
        if hint == wanted, do: wanted, else: told(port, source, wanted, again, times, lines - 1)
    after
      @silent_ms ->
        again.()
        told(port, source, wanted, again, times - 1, lines)
    end
  end

  # To the other of its two places.
  defp moved!(one, other) do
    {from, to} = if File.exists?(one), do: {one, other}, else: {other, one}
    File.rename!(from, to)
  end

  defp real(dir) do
    {:ok, path} = PathPolicy.resolve_links(dir)
    path
  end
end
