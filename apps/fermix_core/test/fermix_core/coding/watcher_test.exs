defmodule FermixCore.Coding.WatcherTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.Watcher
  alias FermixTestSupport.SafeRm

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

  if match?({:unix, :linux}, :os.type()) do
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
end
