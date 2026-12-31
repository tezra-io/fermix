defmodule FermixCore.Coding.ThirdHarnessSourcesTest do
  @moduledoc """
  The sessions of two harnesses that nothing else in the tree names.
  `FermixTestSupport.PaperHarness` lists none of its own, so Code has the ones
  Fermix started in it and looks for no other. `FermixTestSupport.PencilHarness` is
  asked for its sessions, and the time it lists one by is only a hint.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Repair
  alias FermixCore.Coding.Executor.Sources
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  @now 1_800_000_000
  @id "1a2b3c4d-0001-4e5f-8a9b-0c1d2e3f4a01"

  setup do
    home = SafeRm.make_tmp_dir!("third-harness-sources")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    clock = start_supervised!({Agent, fn -> @now end})
    now = fn -> Agent.get(clock, & &1) end
    test = self()

    # Whoever looks for a program here says so: a harness that is asked nothing has none.
    find = fn name ->
      send(test, {:looked_for, name})
      nil
    end

    opts = [home: home, user: "someone", path: "/usr/bin:/bin", find_executable: find]
    %{home: home, clock: clock, store: CodingStore.start!(clock: now), opts: opts}
  end

  describe "a harness that lists no sessions of its own" do
    test "has the ones Fermix started, and is asked for no other", ctx do
      CodingStore.begin_turn!(ctx.store, "home", Path.join(ctx.home, "orchard"), "paper")
      source = source(ctx, "paper")
      # Named and placed as Codex and Claude Code name and place theirs.
      files = for dir <- ["orchard", "sessions/2026"], do: transcript(source, dir)

      assert Sources.scan(source, ctx.store, ctx.opts) ==
               {:ok, %{changed: 0, cursor: nil, coverage: :complete, paged: false}}

      for work <- [:repair, MapSet.new(files)] do
        assert Repair.run(source, ctx.store, ctx.opts, work, nil) ==
                 {:ok, %{changed: 0, reads: 0, after_file: nil, deleted: false}}
      end

      refute_received {:looked_for, _program}
      assert %{rows: [%{task_id: "task", agent: "paper"}], coverage: found} = list(ctx, source)
      assert [%{agent: "paper", state: "complete"}] = found
    end

    test "is watched for nothing", ctx do
      source = source(ctx, "paper")
      file = transcript(source, "sessions")
      assert Watcher.open(source) == {:error, :no_session_directory}
      assert Watcher.check(source, file) == :ignore
      assert Watcher.hint(source, file) == :ignore
    end

    test "goes through the index as any other: activated, refreshed and checked again", ctx do
      index = index(ctx, ctx.opts)
      key = {"home", "owner", "paper"}

      for _asked <- 1..2 do
        assert Index.activate(grant_of("paper"), index) == :ok
        assert_receive {:reported, "paper", {:ok, %{changed: 0, coverage: :complete}}}, 10_000
        assert %{^key => %{status: :complete, watching: watching}} = Index.status(index)
        assert watching == {:unavailable, :no_session_directory}
      end

      :ok = Index.repair(index)
      assert_receive {:reported, "paper", {:ok, %{reads: 0, deleted: false}}}, 10_000
      assert %{^key => %{status: :complete}} = Index.status(index)
      refute_received {:looked_for, _program}
    end
  end

  # A look at a changed file costs a start of the program in the one, and nothing in the
  # other, so that one's changes are gathered until its files are quiet.
  test "a changed file is looked at at once, or once quiet where a look starts the program",
       ctx do
    index = index(ctx, [pencil_sessions: []] ++ ctx.opts)

    for {vendor, gathered} <- [{"paper", nil}, {"pencil", @now}] do
      assert Index.activate(grant_of(vendor), index) == :ok
      assert_receive {:reported, ^vendor, {:ok, %{coverage: :complete}}}, 10_000
      Index.hint(index, grant_of(vendor), "/orchard/one.jsonl")
      %{sources: %{{"home", "owner", ^vendor} => item}} = :sys.get_state(index)
      assert {vendor, item.quiet} == {vendor, gathered}
    end
  end

  describe "a harness that is asked for its sessions" do
    test "lists what it answers, with no file watched or read", ctx do
      source = source(ctx, "pencil")
      rows = [row("one"), row("two")]
      assert {:ok, %{changed: 2, coverage: :complete}} = scan(ctx, source, rows)
      assert {:ok, %{changed: 0, coverage: :complete}} = scan(ctx, source, rows)
      assert %{rows: [_, _] = shown, coverage: [%{state: "complete"}]} = list(ctx, source)
      assert Enum.uniq(Enum.map(shown, & &1.agent)) == ["pencil"]

      file = transcript(source, "sessions")
      assert Watcher.open(source) == {:error, :no_session_directory}

      for work <- [:repair, MapSet.new([file])],
          do: assert({:ok, %{reads: 0}} = Repair.run(source, ctx.store, ctx.opts, work, nil))
    end

    test "is read by no other's words for where a session came from, nor another by its", ctx do
      for {vendor, automated} <- [{"codex", ["exec"]}, {"claude", ["automation"]}, {"pencil", []}] do
        source = source(ctx, vendor)
        rows = for word <- ~w(exec automation), do: row(word, %{agent: vendor, source: word})
        assert {:ok, 2} = page(ctx, source, rows)
        said = for r <- list(ctx, source).rows, r.agent == vendor, r.automated, do: r.title
        assert {vendor, said} == {vendor, automated}
      end
    end

    # `exec` is Codex's word, and `subAgentReview` is one of its helpers'.
    test "says in words of its own where a session came from", ctx do
      source = source(ctx, "pencil")

      rows =
        for word <- ~w(desk easel robot exec subAgentReview margin),
            do: row(word, %{source: word, native_turn: "turn-" <> word})

      assert {:ok, %{changed: 5}} = scan(ctx, source, rows)
      %{rows: shown} = list(ctx, source)

      assert Map.new(shown, &{&1.title, &1.automated}) ==
               %{
                 "desk" => false,
                 "easel" => false,
                 "robot" => true,
                 "exec" => false,
                 "subAgentReview" => false
               }

      assert {:ok, %{rows: [%{title: "robot"}]}} =
               catalog(ctx, {:list, source, %{automated: true}})

      assert {:ok, :approved} = grant(ctx, source)
      ran = Map.new(shown, &{&1.title, ran_by(ctx, source, &1.task_id)})
      assert %{"desk" => "cli", "easel" => "ide", "robot" => "automation"} = ran
      assert %{"exec" => "unknown", "subAgentReview" => "unknown"} = ran
    end

    test "lists a time that changes no session's place", ctx do
      source = source(ctx, "pencil")
      older = row("older", %{updated_at: @now - 7_200})
      newer = row("newer", %{updated_at: @now - 3_600})
      assert {:ok, %{changed: 2}} = scan(ctx, source, [older, newer])

      # A session is first placed by it, for want of a better one, and never after now.
      late = row("late", %{updated_at: @now + 9_000})
      assert {:ok, %{changed: 1}} = scan(ctx, source, [late])
      before = list(ctx, source)
      assert places(before) == [{"late", @now}, {"newer", @now - 3_600}, {"older", @now - 7_200}]

      at(ctx, @now + 600)
      moved = for s <- [older, newer, late], do: %{s | updated_at: @now + 600}
      assert {:ok, %{changed: 0}} = scan(ctx, source, moved)
      assert places(list(ctx, source)) == places(before)
      changes = {:changes, grant_of("pencil"), before.change_cursor, 50}
      assert {:ok, %{rows: [], removed: []}} = catalog(ctx, changes)

      # What else a look says is news all the same.
      renamed = [%{hd(moved) | title: "Plums"}]
      assert {:ok, %{changed: 1}} = scan(ctx, source, renamed)
      assert {"Plums", @now - 7_200} in places(list(ctx, source))
    end

    test "lists a time that says nothing of another app at work", ctx do
      for {vendor, said} <- [{"codex", "open_elsewhere"}, {"pencil", "idle"}] do
        source = source(ctx, vendor)
        found = row("one", %{agent: vendor, updated_at: @now, holder: "idle"})
        assert {:ok, 1} = page(ctx, source, [found])
        assert {vendor, activity(ctx, source)} == {vendor, said}

        at(ctx, @now + 600)
        assert {vendor, activity(ctx, source)} == {vendor, "idle"}
        assert {:ok, _} = page(ctx, source, [%{found | updated_at: @now + 600}])
        assert {vendor, activity(ctx, source)} == {vendor, said}
        at(ctx, @now)
      end
    end

    # Seen on a real harness: its time jumps by minutes where a reader only loaded the
    # session, as the program does that ran the turn. The store's own turns have the
    # database's times, so this one reads the real clock.
    test "lists a time that makes no end of Fermix's own turn another app's", ctx do
      ended = System.os_time(:second)
      at(ctx, ended)

      for {vendor, said} <- [{"codex", "open_elsewhere"}, {"pencil", "idle"}] do
        store = CodingStore.start!(clock: fn -> ended end)
        ctx = %{ctx | store: store}
        turn = CodingStore.begin_turn!(store, "home", Path.join(ctx.home, "orchard"), vendor)
        machine = &MachineStore.operation(&1, server: store)
        assert {:ok, :dispatching} = machine.({:dispatch, "thread", "lease", "worker", 4242})
        bound = {:bound, "one", nil, nil, %{}}
        assert {:ok, :running} = machine.({:turn, {:transition, turn, bound}})
        assert {:ok, :reaped} = machine.({:reaped, "thread", "lease", "worker", 4242})
        assert {:ok, _} = machine.({:turn, {:settle, turn, "completed", :release}})

        source = source(ctx, vendor)
        %{rows: [%{updated_at: time}]} = list(ctx, source)
        jumped = row("one", %{agent: vendor, holder: "idle", updated_at: ended + 330})
        assert {:ok, _} = page(ctx, source, [jumped])
        %{rows: [shown]} = list(ctx, source)
        assert {vendor, shown.activity} == {vendor, said}
        assert {vendor, shown.updated_at == time} == {vendor, said == "idle"}
      end
    end

    test "lists a time that ends nothing a recap is owed for", ctx do
      for {vendor, asked} <- [{"codex", ["one"]}, {"pencil", []}] do
        source = source(ctx, vendor)
        assert {:ok, :kept} = recaps(ctx, {:projects, source, %{"project" => 1}})
        assert {:ok, 1} = page(ctx, source, [row("one", %{agent: vendor, updated_at: @now})])
        assert {:ok, :approved} = grant(ctx, source)
        assert {:ok, _} = page(ctx, source, [row("one", %{agent: vendor, updated_at: @now + 60})])
        at(ctx, @now + 600)
        assert {:ok, jobs} = recaps(ctx, {:claim, 5})
        assert {vendor, Enum.map(jobs, & &1.native_id)} == {vendor, asked}
        at(ctx, @now)
      end
    end
  end

  describe "who has a session open" do
    # Codex lists a thread another process has as free, and so may the next harness.
    # Claude Code's list is of what its processes have, so there a free one is free.
    test "is not over because a look at the session says that it is free", ctx do
      for {vendor, left} <- [
            {"codex", :held_elsewhere},
            {"claude", nil},
            {"pencil", :held_elsewhere}
          ] do
        source = source(ctx, vendor)
        found = row("one", %{agent: vendor, holder: "idle", updated_at: @now - 600})
        assert {:ok, 1} = page(ctx, source, [found])
        assert {:ok, :approved} = grant(ctx, source)
        assert {:ok, [_]} = holders(ctx, source, %{"one" => :quiet}, @now)
        assert {vendor, hold(ctx, source)} == {vendor, :held_elsewhere}

        assert {:ok, _} = page(ctx, source, [%{found | title: "Plums"}])
        assert {vendor, hold(ctx, source)} == {vendor, left}

        # The harness's own answer to who has it is what ends it.
        assert {:ok, _} = holders(ctx, source, %{}, @now + 1)
        assert {vendor, hold(ctx, source)} == {vendor, nil}
      end
    end

    # A harness that is asked is asked by several at once, and the slowest answer comes
    # last. Codex has one reader, whose looks come in order.
    test "is what the newest answer says, not the one that came last", ctx do
      for {vendor, late} <- [
            {"codex", {:ok, 1}},
            {"claude", {:error, :older_list}},
            {"pencil", {:error, :older_list}}
          ] do
        source = source(ctx, vendor)
        found = row("one", %{agent: vendor, holder: "idle", updated_at: @now - 600})
        assert {:ok, 1} = page(ctx, source, [found])
        assert {:ok, [_]} = holders(ctx, source, %{"one" => :working}, @now)
        answered = holders(ctx, source, %{}, @now - 5)
        answered = with {:ok, moved} <- answered, do: {:ok, length(moved)}
        assert {vendor, answered} == {vendor, late}
      end
    end
  end

  defp holders(ctx, source, held, read_at),
    do: catalog(ctx, {:holders, source, held, read_at})

  defp hold(ctx, source) do
    [id] = for r <- list(ctx, source).rows, r.agent == source.vendor, do: r.task_id
    {:ok, task} = catalog(ctx, {:open, source, id})
    Pages.hold(task)
  end

  defp grant_of(vendor) do
    who = %{home: "home", owner: "owner", executor_id: "lab"}
    Map.merge(who, %{vendor: vendor, account_id: "a", generation: "p"})
  end

  # Every seam a program or a file would be behind is the real one.
  defp index(ctx, opts) do
    test = self()

    start_supervised!(
      {Index,
       name: nil,
       store: ctx.store,
       clock: fn -> Agent.get(ctx.clock, & &1) end,
       enabled?: fn -> true end,
       profile_mark: fn _source -> :unchanged end,
       report: fn s, result -> send(test, {:reported, s.vendor, result}) end,
       source_opts: opts}
    )
  end

  # As the index takes it: with the folder its harness keeps its sessions in.
  defp source(ctx, vendor) do
    source = grant_of(vendor)
    {:ok, :active} = catalog(ctx, {:activate, source})
    Watcher.source(source, ctx.opts)
  end

  defp transcript(source, dir) do
    file = Path.join([source.dir, dir, @id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(file))
    said = %{sessionId: @id, type: "user", cwd: "/orchard", message: %{content: "Count them"}}
    File.write!(file, Jason.encode!(said) <> "\n")
    file
  end

  defp row(id, attrs \\ %{}) do
    Map.merge(
      %{
        native_id: id,
        title: id,
        cwd: "/orchard",
        root: "/orchard",
        agent: "pencil",
        source: "desk",
        holder: "unknown",
        updated_at: @now - 60,
        project_id: "project",
        folder_id: "folder",
        parent_id: nil,
        archived: false
      },
      attrs
    )
  end

  defp scan(ctx, source, rows),
    do: Sources.scan(source, ctx.store, [pencil_sessions: rows] ++ ctx.opts)

  defp page(ctx, source, rows), do: catalog(ctx, {:page, source, rows, nil, :complete})

  defp grant(ctx, source) do
    {:ok, %{revision: revision}} = catalog(ctx, {:folder, source, "folder"})
    if revision == 1, do: catalog(ctx, {:grant, source, "folder", 1}), else: {:ok, :approved}
  end

  defp list(ctx, source) do
    {:ok, page} = catalog(ctx, {:list, source, %{}})
    page
  end

  defp places(page), do: Enum.map(page.rows, &{&1.title, &1.updated_at})

  defp activity(ctx, source) do
    [activity] = for r <- list(ctx, source).rows, r.agent == source.vendor, do: r.activity
    activity
  end

  # Who ran the last turn of a session, as its details say.
  defp ran_by(ctx, source, id) do
    {:ok, task} = catalog(ctx, {:open, source, id})
    {:ok, %{turns: [%{source: actor}]}} = catalog(ctx, {:details, task, nil, 5})
    actor
  end

  defp at(ctx, time), do: Agent.update(ctx.clock, fn _ -> time end)
  defp catalog(ctx, op), do: MachineStore.operation({:catalog, op}, server: ctx.store)
  defp recaps(ctx, op), do: MachineStore.operation({:recaps, op}, server: ctx.store)
end
