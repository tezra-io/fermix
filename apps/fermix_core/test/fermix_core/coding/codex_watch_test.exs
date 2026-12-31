defmodule FermixCore.Coding.CodexWatchTest do
  @moduledoc """
  The Codex sessions other apps have open, followed by their locks and their
  newest turn. Which threads are locked and what Codex answers of each are the
  test's to say (`Agent`s), the store and the rows are real.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.CodexHolds
  alias FermixCore.Coding.Executor.CodexWatch
  alias FermixCore.Coding.Executor.LockFiles
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  @locked_at 1_000

  setup do
    store = CodingStore.start!()
    {:ok, executor} = MachineStore.operation(:executor_id, server: store)
    folder = SafeRm.make_tmp_dir!("code-codex-watch")
    on_exit(fn -> SafeRm.rm_rf!(folder) end)

    s = %{
      home: "home1",
      owner: "owner",
      vendor: "codex",
      generation: "binding1",
      executor_id: executor,
      dir: folder
    }

    ctx = %{store: store, source: s, folder: folder}
    assert {:ok, :active} = catalog(ctx, {:activate, Map.put(s, :account_id, "account")})
    rows = [row(ctx, "one", "cli"), row(ctx, "two", "cli"), row(ctx, "run", "exec")]
    for %{source_path: path} <- rows, do: File.write!(path, "{}\n")
    assert {:ok, 3} = catalog(ctx, {:page, s, rows, nil, :complete})

    registry = :"code_codex_watch_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, s.home, s.owner}, :desktop)

    held = start_supervised!({Agent, fn -> {:ok, %{}, %{}} end}, id: :held)
    turns = start_supervised!({Agent, fn -> %{} end}, id: :turns)
    test = self()
    # A look leaves alone what ended in its own second, such as the setup's.
    ahead = start_supervised!({Agent, fn -> 60 end}, id: :ahead)
    clock = fn -> System.os_time(:second) + Agent.get(ahead, & &1) end

    opts = [
      name: nil,
      store: store,
      registry: registry,
      task_supervisor: start_supervised!(Task.Supervisor),
      sources: fn -> [s] end,
      held: fn ^folder ->
        send(test, {:looked, self()})
        Agent.get(held, & &1)
      end,
      ask: fn "thread/turns/list", %{"threadId" => id, "limit" => 1} ->
        send(test, {:asked, id})
        Agent.get(turns, &Map.get(&1, id, {:error, :rpc_rejected}))
      end,
      hint: fn ^s, path -> send(test, {:hint, Path.basename(path)}) && :ok end,
      clock: clock,
      every_ms: 86_400_000
    ]

    ctx = Map.merge(ctx, %{held: held, turns: turns, ahead: ahead, clock: clock, opts: opts})
    Map.put(ctx, :watch, start_supervised!({CodexWatch, opts}))
  end

  defp row(ctx, id, source) do
    %{
      native_id: id,
      title: id,
      cwd: ctx.folder,
      root: ctx.folder,
      agent: "codex",
      source: source,
      model: "native_model",
      holder: "idle",
      updated_at: 1,
      project_id: "checkout",
      folder_id: "folder",
      source_path: Path.join(ctx.folder, id),
      stamp: "seen",
      archived: false
    }
  end

  defp catalog(ctx, op), do: MachineStore.operation({:catalog, op}, server: ctx.store)

  defp locks(ctx, ids),
    do: Agent.update(ctx.held, fn _ -> {:ok, Map.new(ids, &{&1, @locked_at}), %{}} end)

  # The thread's newest turn as Codex reads one to a process that does not run it.
  defp turn(ctx, id, turn, status, started, ended) do
    data = %{"id" => turn, "status" => status, "startedAt" => started, "completedAt" => ended}
    Agent.update(ctx.turns, &Map.put(&1, id, {:ok, %{"data" => [data]}}))
    File.write!(Path.join(ctx.folder, id), "{}\n", [:append])
  end

  # One look, run in a process of its own: once that is gone, its writes are done.
  defp look(ctx) do
    %{tick: token} = :sys.get_state(ctx.watch)
    send(ctx.watch, {:tick, token})
    assert_receive {:looked, reader}
    ref = Process.monitor(reader)
    assert_receive {:DOWN, ^ref, :process, ^reader, _}
    :sys.get_state(ctx.watch)
  end

  defp state(ctx, id) do
    assert {:ok, %{rows: rows}} = catalog(ctx, {:list, ctx.source, %{}})
    row = Enum.find(rows, &(&1.title == id))
    {row.holder, row.activity}
  end

  # Whether the row says that this app, open at its prompt, lets no one else
  # write there.
  defp fork_only?(ctx, id) do
    assert {:ok, %{rows: rows}} = catalog(ctx, {:list, ctx.source, %{}})
    row = Enum.find(rows, &(&1.title == id))
    row.restriction == "held_elsewhere" and "turn" not in row.allowed_actions
  end

  # The owner leaves sessions open in a terminal for days: the first look says
  # so, before anyone sends there.
  test "a session a process has open takes no turn from the first look until it lets go", ctx do
    assert {:ok, :approved} = catalog(ctx, {:grant, ctx.source, "folder", 1})
    locks(ctx, ["one", "two"])
    turn(ctx, "one", "t1", "completed", @locked_at + 5, @locked_at + 50)
    look(ctx)
    assert fork_only?(ctx, "one")
    # Codex refuses to read a thread with no turn yet, which is open as well.
    assert state(ctx, "two") == {"external", "idle"}
    assert fork_only?(ctx, "two")
    locks(ctx, ["two"])
    look(ctx)
    assert state(ctx, "one") == {"idle", "idle"}
    refute fork_only?(ctx, "one")
    assert fork_only?(ctx, "two")
  end

  test "a session reads as open elsewhere while a turn runs in the process that has it, then idle",
       ctx do
    executor = ctx.source.executor_id
    locks(ctx, ["one", "two"])
    turn(ctx, "one", "t1", "interrupted", @locked_at + 5, nil)
    turn(ctx, "two", "t9", "completed", @locked_at + 5, @locked_at + 6)
    look(ctx)
    assert_received {:coding_index, ^executor}
    assert state(ctx, "one") == {"external", "open_elsewhere"}
    assert state(ctx, "two") == {"external", "idle"}
    assert_received {:hint, "one"}

    # It goes on, and the file says nothing new of its turn.
    turn(ctx, "one", "t1", "interrupted", @locked_at + 5, nil)
    look(ctx)
    refute_received {:coding_index, _}
    assert state(ctx, "one") == {"external", "open_elsewhere"}

    # It ends. The process still has the thread, at its prompt.
    flush()
    turn(ctx, "one", "t1", "completed", @locked_at + 5, @locked_at + 50)
    look(ctx)
    assert_received {:coding_index, ^executor}
    assert_received {:hint, "one"}
    refute_received {:hint, "two"}
    assert state(ctx, "one") == {"external", "idle"}
  end

  test "Codex is asked only of a thread whose rollout changed, and never of one no process has",
       ctx do
    turn(ctx, "one", "t1", "interrupted", ctx.clock.() + 86_400, nil)
    look(ctx)
    refute_received {:asked, _}
    assert state(ctx, "one") == {"idle", "idle"}

    locks(ctx, ["one", "unlisted"])
    look(ctx)
    assert_received {:asked, "one"}
    refute_received {:asked, _}
    look(ctx)
    refute_received {:asked, _}
    assert state(ctx, "one") == {"external", "open_elsewhere"}

    # Its process went, however it went.
    locks(ctx, [])
    look(ctx)
    assert state(ctx, "one") == {"idle", "idle"}
  end

  test "a turn begun before its thread was taken is no work of the process that has it now",
       ctx do
    locks(ctx, ["one"])
    turn(ctx, "one", "t1", "interrupted", @locked_at - 5, nil)
    look(ctx)
    assert state(ctx, "one") == {"external", "idle"}
  end

  # Codex takes the lock file a killed process left as it is, so its time is
  # that process's, and so is the turn that one never ended.
  test "a thread taken since the last look runs no turn begun before it", ctx do
    look(ctx)
    locks(ctx, ["one"])
    turn(ctx, "one", "t1", "interrupted", @locked_at + 5, nil)
    look(ctx)
    assert state(ctx, "one") == {"external", "idle"}

    turn(ctx, "one", "t2", "interrupted", ctx.clock.(), nil)
    look(ctx)
    assert state(ctx, "one") == {"external", "open_elsewhere"}
  end

  # The index reads the thread once the look has told it to, after the hold ended.
  test "a session whose long turn ended stays idle as its last write is read", ctx do
    began = System.os_time(:second) - 600
    read = fn at -> wrote(ctx, "one", at) end
    locks(ctx, ["one"])
    turn(ctx, "one", "t1", "interrupted", @locked_at + 5, nil)
    look(ctx)
    read.(began)
    assert state(ctx, "one") == {"external", "open_elsewhere"}

    turn(ctx, "one", "t1", "completed", @locked_at + 5, @locked_at + 600)
    ended = System.os_time(:second)
    look(ctx)
    assert state(ctx, "one") == {"external", "idle"}
    read.(ended)
    assert state(ctx, "one") == {"external", "idle"}
    assert {:ok, %{rows: rows}} = catalog(ctx, {:list, ctx.source, %{}})
    assert %{updated_at: ^ended} = Enum.find(rows, &(&1.title == "one"))
  end

  defp wrote(ctx, id, at) do
    row = %{row(ctx, id, "cli") | updated_at: at, stamp: "seen #{at}"}
    assert {:ok, _} = catalog(ctx, {:delta, ctx.source, [row]})
  end

  # One command, over when its process is, and Fermix's own runs are such.
  test "a run of codex exec holds nothing", ctx do
    locks(ctx, ["run"])
    turn(ctx, "run", "t1", "interrupted", @locked_at + 5, nil)
    look(ctx)
    refute_received {:asked, _}
    assert state(ctx, "run") == {"idle", "idle"}
  end

  test "looks that fail change nothing and are logged once, until one succeeds", ctx do
    locks(ctx, ["one"])
    turn(ctx, "one", "t1", "interrupted", @locked_at + 5, nil)
    look(ctx)

    failing = fn ->
      Agent.update(ctx.held, fn _ -> {:error, :eacces} end)
      log = capture_log(fn -> for _ <- 1..2, do: look(ctx) end)
      assert length(String.split(log, "cannot follow every Codex session")) == 2
    end

    failing.()
    assert state(ctx, "one") == {"external", "open_elsewhere"}
    locks(ctx, [])
    look(ctx)
    assert state(ctx, "one") == {"idle", "idle"}
    failing.()
  end

  test "a session Codex never answers for keeps its hold, and the others are followed", ctx do
    locks(ctx, ["one"])
    turn(ctx, "one", "t1", "interrupted", @locked_at + 5, nil)
    look(ctx)
    flush()

    locks(ctx, ["one", "two"])
    File.write!(Path.join(ctx.folder, "one"), "{}\n", [:append])
    Agent.update(ctx.turns, &Map.put(&1, "one", {:error, :rpc_timeout}))
    turn(ctx, "two", "t9", "interrupted", ctx.clock.(), nil)

    log = capture_log(fn -> for _ <- 1..3, do: look(ctx) end)
    assert length(String.split(log, "cannot follow every Codex session")) == 2
    assert log =~ "rpc_timeout"
    assert asked() == ["one", "two"]
    assert state(ctx, "one") == {"external", "open_elsewhere"}
    assert state(ctx, "two") == {"external", "open_elsewhere"}

    # It is asked of again a minute later, whether or not its file changed.
    turn(ctx, "one", "t1", "completed", @locked_at + 5, @locked_at + 50)
    look(ctx)
    assert asked() == []
    Agent.update(ctx.ahead, &(&1 + 60))
    assert look(ctx).failures == []
    assert asked() == ["one"]
    assert state(ctx, "one") == {"external", "idle"}
  end

  # The first look has nothing an earlier one found: the lock alone says that a
  # session is held.
  test "a first look Codex stops answering holds the sessions it could not ask of", ctx do
    assert {:ok, :approved} = catalog(ctx, {:grant, ctx.source, "folder", 1})
    locks(ctx, ["one", "two"])
    turn(ctx, "two", "t9", "interrupted", @locked_at + 5, nil)
    Agent.update(ctx.turns, &Map.put(&1, "one", {:error, :rpc_timeout}))
    capture_log(fn -> look(ctx) end)
    assert asked() == ["one"]
    assert fork_only?(ctx, "one")
    assert fork_only?(ctx, "two")

    look(ctx)
    assert asked() == ["two"]
    assert state(ctx, "two") == {"external", "open_elsewhere"}
  end

  test "a session whose lock no one can look at stays as it was, held or free", ctx do
    assert {:ok, :approved} = catalog(ctx, {:grant, ctx.source, "folder", 1})
    locks(ctx, ["one"])
    turn(ctx, "one", "t1", "completed", @locked_at + 5, @locked_at + 50)
    look(ctx)
    unread = Map.new(["one", "two"], &{&1, {:errno, 24}})
    Agent.update(ctx.held, fn _ -> {:ok, %{}, unread} end)
    capture_log(fn -> look(ctx) end)
    assert fork_only?(ctx, "one")
    assert state(ctx, "two") == {"idle", "idle"}

    # Nor does an engine that starts again know better.
    :ok = stop_supervised(CodexWatch)
    ctx = %{ctx | watch: start_supervised!({CodexWatch, ctx.opts})}
    capture_log(fn -> look(ctx) end)
    assert fork_only?(ctx, "one")
    locks(ctx, [])
    look(ctx)
    assert state(ctx, "one") == {"idle", "idle"}
  end

  test "a session another process took since Codex last answered for it is not at work", ctx do
    locks(ctx, ["one"])
    turn(ctx, "one", "t1", "interrupted", @locked_at + 5, nil)
    look(ctx)
    Agent.update(ctx.turns, &Map.put(&1, "one", {:error, :rpc_timeout}))
    Agent.update(ctx.held, fn _ -> {:ok, %{"one" => @locked_at + 90}, %{}} end)
    capture_log(fn -> look(ctx) end)
    assert state(ctx, "one") == {"external", "idle"}
  end

  test "work no answer confirms for a minute is no longer shown", ctx do
    locks(ctx, ["one"])
    turn(ctx, "one", "t1", "interrupted", @locked_at + 5, nil)
    look(ctx)
    answer = Agent.get(ctx.turns, & &1)
    File.write!(Path.join(ctx.folder, "one"), "{}\n", [:append])
    Agent.update(ctx.turns, &Map.put(&1, "one", {:error, :rpc_timeout}))

    capture_log(fn ->
      look(ctx)
      assert state(ctx, "one") == {"external", "open_elsewhere"}
      Agent.update(ctx.ahead, &(&1 + 60))
      look(ctx)
      assert state(ctx, "one") == {"external", "idle"}
    end)

    Agent.update(ctx.turns, fn _ -> answer end)
    Agent.update(ctx.ahead, &(&1 + 60))
    assert look(ctx).failures == []
    assert state(ctx, "one") == {"external", "open_elsewhere"}
  end

  test "a thread Codex refuses to read, and a lock no one can look at, are logged once", ctx do
    locks(ctx, ["one", "two"])
    turn(ctx, "two", "t9", "interrupted", @locked_at + 5, nil)
    log = capture_log(fn -> for _ <- 1..2, do: look(ctx) end)
    assert length(String.split(log, "cannot follow every Codex session")) == 2
    assert log =~ "rpc_rejected"
    assert asked() == ["one", "two"]
    assert state(ctx, "one") == {"external", "idle"}
    assert state(ctx, "two") == {"external", "open_elsewhere"}

    # It is asked of again once its file says more.
    turn(ctx, "one", "t1", "interrupted", @locked_at + 5, nil)
    assert look(ctx).failures == []
    assert state(ctx, "one") == {"external", "open_elsewhere"}

    unseen = {:ok, %{"one" => @locked_at}, %{"two" => {:errno, 13}}}
    Agent.update(ctx.held, fn _ -> unseen end)
    log = capture_log(fn -> for _ <- 1..2, do: look(ctx) end)
    assert length(String.split(log, "cannot follow every Codex session")) == 2
    assert log =~ "{:errno, 13}"
    assert state(ctx, "one") == {"external", "open_elsewhere"}
    assert state(ctx, "two") == {"external", "open_elsewhere"}

    # Held all the while, so nothing says that it was taken since.
    locks(ctx, ["one", "two"])
    assert look(ctx).failures == []
    assert state(ctx, "two") == {"external", "open_elsewhere"}
  end

  test "a lock no look could read says nothing of when its thread was taken", ctx do
    unread = fn -> Agent.update(ctx.held, fn _ -> {:ok, %{}, %{"one" => {:errno, 13}}} end) end
    turn(ctx, "one", "t1", "interrupted", @locked_at + 5, nil)

    # Not read by the first look, it may have been held then: its file says.
    unread.()
    look(ctx)
    locks(ctx, ["one"])
    look(ctx)
    assert state(ctx, "one") == {"external", "open_elsewhere"}

    # Let go and taken again, by a process that has yet to begin a turn.
    locks(ctx, [])
    look(ctx)
    locks(ctx, ["one"])
    look(ctx)
    assert state(ctx, "one") == {"external", "idle"}

    # Two looks that cannot read it leave it taken when it was.
    unread.()
    for _ <- 1..2, do: look(ctx)
    locks(ctx, ["one"])
    look(ctx)
    assert state(ctx, "one") == {"external", "idle"}
  end

  test "a failure that lasts hides no other in the log", ctx do
    fail = fn files -> Agent.update(ctx.held, fn _ -> {:ok, %{}, files} end) end
    looked = fn -> capture_log(fn -> look(ctx) end) end
    fail.(%{"one" => {:errno, 13}})
    assert looked.() =~ "cannot follow every Codex session other apps have open: {:errno, 13}"
    fail.(%{"one" => {:errno, 13}, "two" => {:errno, 24}})
    log = looked.()
    assert log =~ "cannot follow every Codex session other apps have open: {:errno, 24}"
    refute log =~ "{:errno, 13}"

    # A look that fails as a whole ends neither.
    Agent.update(ctx.held, fn _ -> {:error, :eacces} end)
    log = looked.()
    assert log =~ ":eacces"
    refute log =~ ":errno"
    fail.(%{"one" => {:errno, 13}})
    assert look(ctx).failures == [{:errno, 13}]

    # One that ended and comes again is told again.
    fail.(%{"one" => {:errno, 13}, "two" => {:errno, 24}})
    log = looked.()
    assert log =~ "{:errno, 24}"
    refute log =~ "{:errno, 13}"
  end

  # The lock file keeps the time of the process that was killed.
  test "an engine that starts again takes no work it saw end for work under way", ctx do
    locks(ctx, ["one"])
    turn(ctx, "one", "t1", "interrupted", @locked_at + 5, nil)
    look(ctx)
    assert state(ctx, "one") == {"external", "open_elsewhere"}
    locks(ctx, [])
    look(ctx)

    :ok = stop_supervised(CodexWatch)
    ctx = %{ctx | watch: start_supervised!({CodexWatch, ctx.opts})}
    locks(ctx, ["one"])
    look(ctx)
    assert state(ctx, "one") == {"external", "idle"}

    turn(ctx, "one", "t2", "interrupted", ctx.clock.(), nil)
    look(ctx)
    assert state(ctx, "one") == {"external", "open_elsewhere"}
  end

  defp asked do
    receive do
      {:asked, id} -> [id | asked()]
    after
      0 -> []
    end
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end

  describe "CodexHolds" do
    # Holds a lock as Codex does, until its input ends.
    @holder ~S"""
    use Fcntl qw(:flock);
    $| = 1;
    open(my $file, '>>', $ARGV[0]) or die;
    flock($file, LOCK_EX | LOCK_NB) or die;
    print "held\n";
    <STDIN>;
    """

    test "names the threads a process has locked, not those a killed one left", ctx do
      assert CodexHolds.held(ctx.folder) == {:ok, %{}, %{}}
      dir = Path.join(ctx.folder, "thread-writer-locks")
      File.mkdir_p!(dir)
      for name <- ~w(mine.lock left.lock notes.txt), do: File.write!(Path.join(dir, name), "")
      # No lock of Codex's: neither keeps the others from being read.
      File.mkdir_p!(Path.join(dir, "folder.lock"))
      File.ln_s!(Path.join(dir, "gone"), Path.join(dir, "link.lock"))
      File.touch!(Path.join(dir, "mine.lock"), @locked_at)
      args = ["-e", @holder, Path.join(dir, "mine.lock")]
      port = Port.open({:spawn_executable, "/usr/bin/perl"}, [:binary, args: args])
      assert_receive {^port, {:data, "held\n"}}, 10_000
      assert CodexHolds.held(ctx.folder) == {:ok, %{"mine" => @locked_at}, %{}}

      # A Mac opens each file to look at its lock, Linux none.
      File.chmod!(Path.join(dir, "left.lock"), 0)
      unread = if :os.type() == {:unix, :darwin}, do: %{"left" => {:errno, 13}}, else: %{}
      assert CodexHolds.held(ctx.folder) == {:ok, %{"mine" => @locked_at}, unread}
    end

    test "reads the locked files off Linux's table, and none that only waits for one" do
      table = """
      1: FLOCK  ADVISORY  WRITE 1234 08:02:131090 0 EOF
      1: -> FLOCK  ADVISORY  WRITE 1240 08:02:131091 0 EOF
      2: POSIX  ADVISORY  WRITE 777 08:02:131092 0 EOF
      3: FLOCK  ADVISORY  READ  -1 00:2f:44 0 EOF
      """

      assert LockFiles.flocked(table) == MapSet.new([131_090, 44])
    end
  end
end
