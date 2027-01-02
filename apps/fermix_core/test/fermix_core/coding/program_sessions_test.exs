defmodule FermixCore.Coding.ProgramSessionsTest do
  @moduledoc """
  The sessions of a harness that keeps them in no file Fermix reads: its program lists them,
  and says what it can do with them. `FermixTestSupport.ChalkHarness` is such a harness, and
  its program here is the stand-in for one that speaks the Agent Client Protocol, so each look
  goes through the real store, the real worker and the real driver.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.ProgramSessions
  alias FermixCore.Coding.Executor.Sources
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.ChalkHarness
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.FakeAgy

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    c = CodeProjects.start!()
    source = Map.merge(c.source, %{vendor: "chalk", account_id: "a"})
    assert {:ok, :active} = catalog(c, {:activate, source})
    {:ok, %{cwd: cwd}} = Folders.folder(c.dir, c.s, c.opts)
    harnesses = [Harness.Codex, Harness.Claude, ChalkHarness]
    more = [harnesses: harnesses, prepare: fn _, _, _ -> {:error, :stale_options} end]
    runtime = CodingDriver.options(worker: ctx.worker)
    s = %{c.s | opts: c.s.opts |> Keyword.merge(runtime) |> Keyword.merge(more)}
    %{s: s, c: c, store: c.store, source: source, dir: cwd}
  end

  describe "a look at its sessions" do
    test "asks one start of the program for every part of the list", ctx do
      steps =
        FakeAgy.greets() ++
          part([row("wall", ctx.dir)], "after wall") ++
          part([row("arch", ctx.dir), row("gate", ctx.dir)], "after gate") ++
          part([row("door", ctx.dir)], nil)

      {opts, _argv, launch} = asked(steps, worker: ctx.worker)
      assert {:ok, seen} = Sources.scan(ctx.source, ctx.store, opts)
      assert %{changed: 4, cursor: nil, coverage: :complete} = seen
      refute_received _left_behind

      assert [%{"method" => "initialize"} | lists] = FakeAgy.heard(launch)

      assert Enum.map(lists, &{&1["method"], &1["params"]}) == [
               {"session/list", %{}},
               {"session/list", %{"cursor" => "after wall"}},
               {"session/list", %{"cursor" => "after gate"}}
             ]

      assert titles(ctx) == ["The arch", "The door", "The gate", "The wall"]
      assert %{"agent" => "chalk", "folder_id" => folder} = row!(ctx, "gate")
      assert folder == ctx.c.folder
    end

    # A job keeps five pages of fifty, and the next goes on where it ended.
    test "goes on where the last one ended, with another start", ctx do
      ids = for n <- 1..260, do: "s-" <> String.pad_leading("#{n}", 3, "0")
      rows = for id <- Enum.shuffle(ids), do: row(id, ctx.dir)

      assert {:ok, %{changed: 250, cursor: "s-250", coverage: :indexing}} =
               look(ctx, lists(rows))

      assert {:ok, %{changed: 10, cursor: nil, coverage: :complete}} = look(ctx, lists(rows))
      # From the first again, and none of them is new.
      assert {:ok, %{changed: 0, cursor: "s-250"}} = look(ctx, lists(rows))
    end

    # Found for each session, a list of hundreds took a look longer than a test may take on a
    # busy computer. A look at another harness's sessions finds them once for a page too.
    test "finds the protected places once for a page of sessions, not for each one", ctx do
      rows = for n <- 1..60, do: row("s-#{n}", ctx.dir)

      assert 2 == policies(fn -> assert {:ok, %{changed: 60}} = look(ctx, lists(rows)) end)
    end

    test "leaves out what it cannot read, says so, and has one with no title or time", ctx do
      bare = ctx.dir |> then(&row("bare", &1)) |> Map.drop(["title", "updatedAt"])
      wall = row("wall", ctx.dir, "2026-02-01T07:00:00Z")
      rows = [wall, Map.delete(row("lost"), "cwd"), bare]

      log = capture_log(fn -> assert {:ok, %{changed: 2}} = look(ctx, lists(rows)) end)
      assert log =~ "Code left out rows of the list of sessions of the chalk CLI: 1"

      # With no time it is as old as this look, which stands before any other.
      assert {:ok, %{"rows" => listed}} = Service.call(ctx.s, request(ctx.s, "list"))
      assert [untitled, "The wall"] = Enum.map(listed, & &1["title"])
      assert is_binary(untitled) and untitled != ""
    end

    # As one leaves whose file its harness deleted. One it lists again is back.
    test "takes one off the list that the program has no more", ctx do
      wall = row("wall", ctx.dir)
      arch = row("arch", ctx.dir)
      assert {:ok, %{changed: 2}} = look(ctx, lists([wall, arch]))
      assert {:ok, %{changed: 1, coverage: :complete}} = look(ctx, lists([wall]))
      assert titles(ctx) == ["The wall"]
      assert {:ok, %{changed: 0}} = look(ctx, lists([wall]))
      assert {:ok, %{changed: 1}} = look(ctx, lists([wall, arch]))
      assert titles(ctx) == ["The arch", "The wall"]
      assert {:ok, %{changed: 2}} = look(ctx, lists([]))
      assert titles(ctx) == []
    end

    test "takes none off it that another harness has", ctx do
      wall = %{
        native_id: "wall",
        cwd: ctx.dir,
        root: ctx.dir,
        source: "cli",
        updated_at: System.os_time(:second),
        folder_id: ctx.c.folder,
        title: "The wall"
      }

      assert {:ok, 1} = catalog(ctx.c, {:page, ctx.c.source, [wall], nil, :complete})
      assert {:ok, %{changed: 1}} = look(ctx, lists([row("arch", ctx.dir)]))
      assert {:ok, %{changed: 1}} = look(ctx, lists([]))
      assert titles(ctx) == ["The wall"]
    end

    test "takes none off it for a row it cannot read, or before it has them all", ctx do
      # Newer than the many below, so they stand first.
      wall = row("wall", ctx.dir, "2027-02-01T07:00:00Z")
      arch = row("arch", ctx.dir, "2027-02-01T07:00:00Z")
      assert {:ok, %{changed: 2}} = look(ctx, lists([wall, arch]))

      capture_log(fn ->
        assert {:ok, %{changed: 0}} = look(ctx, lists([wall, Map.delete(arch, "cwd")]))
      end)

      assert titles(ctx) == ["The arch", "The wall"]

      many = for n <- 1..251, do: row("b-" <> String.pad_leading("#{n}", 3, "0"), ctx.dir)
      assert {:ok, %{changed: 250, coverage: :indexing}} = look(ctx, lists([wall | many]))
      assert row!(ctx, "arch")
      # The last of them is new, the wall is as it was and the arch is gone.
      assert {:ok, %{changed: 2, coverage: :complete}} = look(ctx, lists([wall | many]))
      assert row!(ctx, "wall")
      assert_raise ExUnit.AssertionError, fn -> row!(ctx, "arch") end
    end

    test "keeps nothing where the program ends, refuses, is signed out or never stops", ctx do
      assert {:ok, %{changed: 1}} = look(ctx, lists([row("wall", ctx.dir)]))
      more = [row("arch", ctx.dir)]
      refused = &(FakeAgy.greets() ++ [FakeAgy.hears("session/list"), FakeAgy.fails(&1, "No")])
      endless = List.duplicate(part(more, "again"), 100)

      for {steps, why} <- [
            {FakeAgy.greets() ++ part(more, "x") ++ [{:exit, 3}], :cli_exited},
            {refused.(-32_603), "native_error"},
            {refused.(-32_000), "signed_out"},
            {FakeAgy.greets() ++ Enum.concat(endless), :list_too_long}
          ] do
        assert {why, look(ctx, steps)} == {why, {:error, why}}
        assert titles(ctx) == ["The wall"]
        assert "fork" in row!(ctx, "wall")["allowed_actions"]
      end
    end

    test "says in this computer's log why one failed that the program did not refuse", ctx do
      steps = FakeAgy.answers("initialize", %{FakeAgy.greeting() | "protocolVersion" => 9})
      log = capture_log(fn -> assert look(ctx, steps) == {:error, "invalid_event"} end)

      assert log =~
               "A read of the chalk CLI failed invalid_event: " <>
                 "the program speaks another version of the protocol"
    end
  end

  describe "what its program says it can do" do
    test "is kept before the first row is", ctx do
      test = self()

      keep = %{
        abilities: fn can ->
          send(test, {:kept, can})
          {:ok, 2}
        end,
        pages: fn fetch, nil ->
          {:ok, [%{native_id: id}], nil} = fetch.(nil)
          send(test, {:kept, id})
          {:ok, %{changed: 1, cursor: nil}}
        end
      }

      for {without, can} <- [{[], ["fork"]}, {["fork"], []}] do
        {opts, argv, _launch} = asked(lists([row("wall")], without), worker: ctx.worker)
        assert {:ok, %{changed: 3}} = ProgramSessions.scan(ctx.source, keep, argv, opts)
        assert kept() == [can, "wall"]
      end
    end

    test "is what its rows offer, and a request for more is refused", ctx do
      assert {:ok, %{changed: 1}} = look(ctx, lists([row("wall", ctx.dir)], ["fork"]))

      assert %{
               "restriction" => "hold_unknown",
               "allowed_actions" => ["open", "history", "update", "forget"]
             } = row!(ctx, "wall")

      assert sent(ctx, "wall", "fork") == {:error, :unsupported_operation}

      # What is refused says no more than what is left to do.
      sentence =
        "This session was started outside Fermix and may still be open in Chalk Harness. " <>
          "Continue it there."

      assert {:error, {:hold_unknown, ^sentence} = why} = sent(ctx, "wall", "continue")
      assert %{code: "hold_unknown", message: ^sentence} = Protocol.error("r", why)
    end

    test "reaches the apps once it changes, and not before", ctx do
      rows = [row("wall", ctx.dir)]
      assert {:ok, %{changed: 1}} = look(ctx, lists(rows))
      assert "fork" in row!(ctx, "wall")["allowed_actions"]
      cursor = cursor(ctx)

      assert {:ok, %{changed: 0}} = look(ctx, lists(rows))
      assert {:ok, %{rows: []}} = catalog(ctx, {:changes, ctx.source, cursor, 50})

      assert {:ok, %{changed: 1}} = look(ctx, lists(rows, ["fork"]))
      # Every row of it moved, so the list is read again.
      assert catalog(ctx, {:changes, ctx.source, cursor, 50}) == {:error, :stale_page}
      assert row!(ctx, "wall")["allowed_actions"] == ["open", "history", "update", "forget"]
      assert sent(ctx, "wall", "fork") == {:error, :unsupported_operation}

      assert {:ok, %{changed: 1}} = look(ctx, lists(rows))
      assert "fork" in row!(ctx, "wall")["allowed_actions"]
      assert sent(ctx, "wall", "fork") == {:error, :stale_options}
    end

    test "is not taken from a look whose source changed meanwhile", ctx do
      rows = [row("wall", ctx.dir)]
      assert {:ok, %{changed: 1}} = look(ctx, lists(rows))
      opts = [profile_current?: fn -> false end]
      assert look(ctx, lists(rows, ["fork"]), opts) == {:error, :profile_changed}
      assert "fork" in row!(ctx, "wall")["allowed_actions"]
      assert {:ok, %{changed: 1}} = look(ctx, lists(rows, ["fork"]))
      refute "fork" in row!(ctx, "wall")["allowed_actions"]
    end
  end

  # --- the computer -----------------------------------------------------------

  # A part in which the program greets, without what is named, and lists those rows.
  defp lists(rows, without \\ []) do
    FakeAgy.answers("initialize", FakeAgy.greeting(without)) ++
      FakeAgy.answers("session/list", %{"sessions" => rows})
  end

  # One part of its list, and where the next begins.
  defp part(rows, next) do
    said = %{"sessions" => rows, "nextCursor" => next}
    FakeAgy.answers("session/list", said)
  end

  defp row(id, dir \\ "/wall", at \\ "2027-01-15T07:00:00Z"),
    do: FakeAgy.row(id, dir, "The #{id}", at)

  # The options and the arguments of a start of the program that plays `steps`.
  defp asked(steps, more) do
    dir = FermixTestSupport.SafeRm.make_tmp_dir!("program-sessions")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)
    launch = FakeAgy.launch(dir, steps)

    opts = [
      home: dir,
      user: "someone",
      path: "/usr/bin:/bin",
      find_executable: fn "chalk" -> "/bin/sh" end,
      chalk_args: fn _asked -> launch["argv"] end
    ]

    {Keyword.merge(opts, more), launch["argv"], launch}
  end

  defp look(ctx, steps, more \\ []) do
    {opts, _argv, _launch} = asked(steps, [worker: ctx.worker] ++ more)
    Sources.scan(ctx.source, ctx.store, opts)
  end

  # How often this process had the protected places found while `fun` ran. The trace is one of
  # its own (`:trace`), which no other test's is mixed with.
  defp policies(fun) do
    test = self()
    counter = spawn_link(fn -> counting(test, 0) end)
    session = :trace.session_create(:program_sessions_test, counter, [])

    try do
      1 = :trace.function(session, {PathPolicy, :resolve_all, 1}, true, [])
      1 = :trace.process(session, test, true, [:call])
      fun.()
    after
      :trace.session_destroy(session)
    end

    send(counter, {:count, test})
    assert_receive {:counted, count}
    count
  end

  defp counting(test, count) do
    receive do
      {:trace, ^test, :call, {PathPolicy, :resolve_all, [_paths]}} -> counting(test, count + 1)
      {:count, ^test} -> send(test, {:counted, count})
    end
  end

  defp kept(found \\ []) do
    receive do
      {:kept, what} -> kept([what | found])
    after
      0 -> Enum.reverse(found)
    end
  end

  defp cursor(ctx) do
    {:ok, %{change_cursor: cursor}} = catalog(ctx, {:list, ctx.source, %{}})
    cursor
  end

  defp titles(ctx) do
    assert {:ok, %{"rows" => rows}} = Service.call(ctx.s, request(ctx.s, "list"))
    rows |> Enum.map(& &1["title"]) |> Enum.sort()
  end

  defp row!(ctx, id) do
    assert {:ok, %{"rows" => rows}} = Service.call(ctx.s, request(ctx.s, "list"))
    assert %{} = Enum.find(rows, &(&1["title"] == "The #{id}"))
  end

  defp sent(ctx, id, intent) do
    %{"task_id" => task, "revision" => rev} = row!(ctx, id)
    asks = %{"intent" => intent, "task_id" => task, "expected_rev" => rev, "text" => "Draw on"}
    Service.call(ctx.s, request(ctx.s, "turn", asks))
  end

  defp catalog(ctx, op), do: MachineStore.operation({:catalog, op}, server: ctx.store)
end
