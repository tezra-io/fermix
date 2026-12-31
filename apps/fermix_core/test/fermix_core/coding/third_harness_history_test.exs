defmodule FermixCore.Coding.ThirdHarnessHistoryTest do
  @moduledoc """
  What a harness that nothing else in the tree names wrote of its sessions, and how their
  turns ended. The records of `FermixTestSupport.PaperHarness` have the names Codex gives
  its own, so a reader that is not Paper's would show them too, as Codex's: every item
  here has the ID and the words Paper's own driver gives it.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.History
  alias FermixCore.Coding.Executor.NativeEvidence
  alias FermixCore.Coding.Executor.NativeOutcomes
  alias FermixCore.Coding.Executor.Tail
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Segments
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.SafeRm
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  @now 1_800_000_000
  @swan Enum.map_join(1..12, &"fold #{&1}\n")

  setup do
    home = SafeRm.make_tmp_dir!("third-harness-history")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    File.mkdir_p!(Path.join(home, ".paper/sheets"))

    opts = [
      home: home,
      reference: %{key: :crypto.strong_rand_bytes(32), aad: "owner"},
      every_ms: 3_600_000
    ]

    task = %{agent: "paper", task_id: "t1", native_id: "crane", cwd: "/orchard", source_path: nil}
    %{home: home, opts: opts, task: task, sheet: PaperHarness.sheet("crane", opts)}
  end

  describe "a page of its history" do
    test "has the items its own driver makes of its records, in their turns", ctx do
      wrote(ctx, [
        %{type: "folding", turn: "one"},
        said("a", "one", "Folded the crane"),
        ran("b", "one", "crease"),
        %{type: "folded", turn: "one"},
        torn("d", "two", "The sheet tore at the fold")
      ])

      assert {:ok, page} = History.page(ctx.task, :desktop, %{}, ctx.opts)
      {one, two} = {turn("one"), turn("two")}
      assert page.turns == [%{turn_ref: one, model: nil}, %{turn_ref: two, model: nil}]
      assert page.next_cursor == nil and page.task_id == "t1"

      assert [
               %{kind: "reply", text: "Folded the crane", item_id: "sheet-a", turn_ref: ^one},
               %{kind: "command", command: "paper crease", item_id: "sheet-b", turn_ref: ^one},
               %{kind: "warning", item_id: "sheet-d", turn_ref: ^two} = warned
             ] = page.items

      # Its own words for what went wrong, beside the sentence every harness's has.
      assert warned.vendor_message == "The sheet tore at the fold"
      assert warned.failure_message == Protocol.worded(%{failure: "native_error"}).failure_message
    end

    test "goes on from a place of its own, inside a record too", ctx do
      wrote(ctx, [said("a", "one", "First"), noted("c", "one", ["x", "y", "z"])])
      page = &History.page(ctx.task, :desktop, Map.put(&1, "limit", 2), ctx.opts)

      assert {:ok, %{items: [y, z], next_cursor: more}} = page.(%{})
      assert {:ok, %{items: [a, x], next_cursor: nil}} = page.(%{"cursor" => more})
      assert Enum.map([a, x, y, z], & &1.item_id) == ~w(sheet-a sheet-c-x sheet-c-y sheet-c-z)

      # What a sheet was when its page was read is not what it is once cut short.
      wrote(ctx, [said("a", "one", "First")])
      assert page.(%{"cursor" => more}) == {:error, :stale_page}
    end

    test "goes on from no place of another session's", ctx do
      wrote(ctx, [noted("c", "one", ["x", "y"])])
      request = %{"limit" => 1}
      assert {:ok, %{next_cursor: more}} = History.page(ctx.task, :desktop, request, ctx.opts)

      for other <- [%{ctx.task | task_id: "t2"}, %{ctx.task | agent: "codex", native_id: "swan"}] do
        assert History.page(other, :desktop, %{"cursor" => more}, ctx.opts) ==
                 {:error, :stale_page}
      end
    end

    test "opens whole what a step printed, and a change of which it shows a part", ctx do
      wrote(ctx, [ran("b", "one", "crease"), folded("e", "one", "swan.txt", @swan)])
      assert {:ok, %{items: [ran, edit]}} = History.page(ctx.task, :desktop, %{}, ctx.opts)

      assert {:ok, printed} =
               History.output(ctx.task, ctx.opts[:reference], ran.output_id, ctx.opts)

      assert printed.bytes == "paper: crisp" and printed.mime == "text/plain"

      assert %{change: %{files: [%{name: "swan.txt", more: true, file_id: file}]}} = edit
      assert {:ok, change} = History.change(ctx.task, ctx.opts[:reference], file, ctx.opts)
      assert change.mime == "text/x-diff"
      assert change.bytes =~ "+++ b/swan.txt" and change.bytes =~ "+fold 12"

      # A record that says something else by then is not given for the one that was shown.
      wrote(ctx, [ran("b", "one", "crease", "limp"), folded("e", "one", "swan.txt", "one fold\n")])

      for {read, id} <- [{&History.output/4, ran.output_id}, {&History.change/4, file}],
          do:
            assert(
              read.(ctx.task, ctx.opts[:reference], id, ctx.opts) == {:error, :output_changed}
            )
    end

    test "is empty while the first turn Fermix started has yet to write it", ctx do
      empty = {:ok, %{task_id: "t1", items: [], next_cursor: nil, turns: []}}
      started = %{source: "code", active_turn_id: "turn", last_result: nil}
      page = &History.page(&1, :desktop, %{}, ctx.opts)

      assert page.(Map.merge(ctx.task, started)) == empty
      assert page.(Map.merge(ctx.task, %{started | active_turn_id: nil})) == missing()
      assert page.(ctx.task) == missing()
    end

    test "is one that cannot be read where the harness says so", ctx do
      task = %{ctx.task | agent: "pencil"}
      assert History.page(task, :desktop, %{}, ctx.opts) == missing()
      assert Tail.open(scope(), task, ctx.opts) == missing()
    end
  end

  test "its new items reach the app that has it open, as its history shows them", ctx do
    wrote(ctx, [said("a", "one", "First")])
    scope = scope()
    assert {:ok, nil} = Tail.open(scope, ctx.task, ctx.opts)
    assert {:ok, %{items: [], seq: 0}} = Tail.view(scope, "t1", 0)

    wrote(ctx, [ran("b", "two", "crease"), said("f", "two", "Folded it")], [:append])
    tick(scope)
    assert_receive {:coding_tail, "lab", "t1", "conn-1", 2}
    assert {:ok, %{items: [ran, reply], seq: 2}} = Tail.view(scope, "t1", 0)

    two = turn("two")
    assert %{"item_id" => "sheet-b", "command" => "paper crease", "turn_ref" => ^two} = ran
    assert %{"item_id" => "sheet-f", "text" => "Folded it", "turn_ref" => ^two} = reply
    assert {:ok, %{items: [_, shown, _]}} = History.page(ctx.task, :desktop, %{}, ctx.opts)
    assert shown.item_id == "sheet-b"
  end

  test "an app opens a session of it as any other: with its history, and followed", ctx do
    wrote(ctx, [said("a", "one", "Folded the crane"), ran("b", "one", "crease")])
    c = CodeProjects.start!()
    source = Map.merge(c.source, %{vendor: "paper", account_id: "a"})
    {:ok, %{cwd: cwd, root: root}} = Folders.folder(c.dir, c.s, c.opts)
    place = %{cwd: cwd, root: root, folder_id: c.folder, project_id: c.project}
    known = Map.merge(row("crane"), Map.put(place, :agent, "paper"))
    assert {:ok, :active} = machine(c.store, {:catalog, {:activate, source}})
    assert {:ok, 1} = machine(c.store, {:catalog, {:delta, source, [known]}})

    s = %{c.s | opts: Keyword.merge(c.s.opts, scope().opts ++ [vendor_opts: [home: ctx.home]])}
    assert {:ok, %{"rows" => [%{"task_id" => id}]}} = Service.call(s, request(s, "list"))
    asked = %{"task_id" => id, "history" => true}

    assert {:ok, %{"tail" => true, "history" => page}} =
             Service.call(s, request(s, "open", asked))

    assert Enum.map(page["items"], & &1["item_id"]) == ["sheet-a", "sheet-b"]
  end

  describe "the end of a turn" do
    test "is what its own words for it mean", ctx do
      for {word, outcome} <- [
            {"folding", :running},
            {"folded", "completed"},
            {"unfolded", "interrupted"},
            {"torn", "failed"}
          ] do
        wrote(ctx, [%{type: "folded", turn: "one"}, %{torn("d", "two", "A tear") | type: word}])
        two = {:ok, %{native_turn: "two", outcome: outcome}}
        assert {word, NativeEvidence.read(ctx.task, nil, ctx.opts)} == {word, two}
        assert NativeEvidence.read(ctx.task, "two", ctx.opts) == two
      end

      one = {:ok, %{native_turn: "one", outcome: "completed"}}
      assert NativeEvidence.read(ctx.task, "one", ctx.opts) == one
      assert NativeEvidence.read(ctx.task, "three", ctx.opts) == {:error, :unverified_turn}
    end

    # Fermix lost the worker of a turn it ran, and the harness wrote how it ended.
    test "reaches the session's row and its notice once Fermix lost the turn", ctx do
      wrote(ctx, [torn("d", "two", "The sheet tore at the fold")])
      store = CodingStore.start!(clock: fn -> @now end)
      lost(ctx, store)
      source = source(ctx, "paper")

      assert %{last_result: "unknown", failure: "worker_lost"} = opened(store, source, "task")
      assert NativeOutcomes.refresh(source, store) == {:ok, 1}
      assert NativeOutcomes.refresh(source, store) == {:ok, 0}
      assert %{last_result: "failed"} = opened(store, source, "task")

      assert {:ok, changes} = machine(store, {:journal, {:pending, "home"}})
      assert %{kind: "result", outcome: "failed", agent: "paper"} = List.last(changes)
    end

    # `desk` is no word of Codex's or Claude Code's, and `cli` none of Pencil's.
    test "is waited for where the harness says that it can be followed there" do
      for {name, word, followed} <- [
            {"codex", "exec", true},
            {"codex", "desk", false},
            {"claude", "ide", true},
            {"claude", "automation", false},
            {"pencil", "desk", true},
            {"pencil", "cli", false},
            {"paper", "cli", false}
          ],
          do: assert({name, word, Harnesses.followed?(name, word)} == {name, word, followed})
    end

    test "is asked of the harness that runs it", ctx do
      store = CodingStore.start!(clock: fn -> @now end)
      source = Map.merge(source(ctx, "pencil"), %{store: store, authorized?: fn -> true end})
      assert {:ok, :active} = machine(store, {:catalog, {:activate, source}})
      rows = for word <- ["desk", "cli"], do: %{row(word) | source: word}
      assert {:ok, 2} = machine(store, {:catalog, {:page, source, rows, nil, :complete}})
      assert {:ok, %{revision: 1}} = machine(store, {:catalog, {:folder, source, "folder"}})
      assert {:ok, :approved} = machine(store, {:catalog, {:grant, source, "folder", 1}})
      assert {:ok, %{rows: shown}} = machine(store, {:catalog, {:list, source, %{}}})

      asked =
        for %{task_id: id} <- shown, into: %{} do
          task = opened(store, source, id)
          request = %{"notify_when_finished" => true, "expected_rev" => task.revision}
          s = Map.put(source, :opts, vendor_opts: [pencil_turn: "turn-1"])
          {task.source, NativeOutcomes.notify(s, task, request)}
        end

      assert %{"desk" => {:ok, %{armed: true}}, "cli" => {:error, :no_live_external_turn}} = asked
    end
  end

  defp missing, do: {:error, :history_unavailable}
  defp turn(native), do: Segments.reference("t1", native)

  defp wrote(ctx, records, modes \\ []),
    do: File.write!(ctx.sheet, Enum.map(records, &[Jason.encode!(&1), "\n"]), modes)

  defp said(id, turn, text), do: %{type: "agentMessage", id: id, turn: turn, text: text}
  defp noted(id, turn, lines), do: %{type: "reasoning", id: id, turn: turn, summary: lines}
  defp torn(id, turn, why), do: %{type: "torn", id: id, turn: turn, why: why}

  defp ran(id, turn, command, printed \\ "crisp") do
    %{
      type: "commandExecution",
      id: id,
      turn: turn,
      status: "completed",
      command: command,
      aggregatedOutput: printed
    }
  end

  defp folded(id, turn, path, text) do
    changes = [%{path: "/orchard/" <> path, kind: %{type: "add"}, diff: text}]
    %{type: "fileChange", id: id, turn: turn, status: "completed", changes: changes}
  end

  # One connection of an app, with a registry of tails of its own.
  defp scope do
    active = :"third_active_#{System.unique_integer([:positive])}"
    registry = :"third_streams_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: active})
    start_supervised!({Registry, keys: :duplicate, name: registry})
    tails = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    {:ok, _} = Registry.register(registry, {:index, "home", "main"}, :desktop)

    %{
      home: "home",
      owner: "main",
      executor_id: "lab",
      actor: "desk",
      stream: "conn-1",
      client: :desktop,
      opts: [active: active, tails: tails, registry: registry]
    }
  end

  # The tail's own next look, and the end of what it read then.
  defp tick(scope) do
    key = {:tail, "home", "lab", "main", "desk", "conn-1", "t1"}
    [{tail, _}] = Registry.lookup(scope.opts[:active], key)
    {token, _timer} = :sys.get_state(tail).tick
    send(tail, {:tick, token})

    with {reader, _monitor, _kind} <- :sys.get_state(tail).reading do
      ref = Process.monitor(reader)
      assert_receive {:DOWN, ^ref, :process, ^reader, _}, 10_000
    end
  end

  defp source(ctx, vendor) do
    dir = Path.dirname(ctx.sheet)
    %{home: "home", owner: "owner", vendor: vendor, account_id: "a", generation: "p", dir: dir}
  end

  # A turn of Paper's that Fermix ran and whose worker went, its session's sheet known.
  defp lost(ctx, store) do
    root = Path.join(ctx.home, "orchard")
    turn = CodingStore.begin_turn!(store, "home", root, "paper")
    bound = {:bound, "crane", nil, nil, %{}}
    ended = Map.put(turn, :failure, "worker_lost")
    known = %{row("crane") | agent: "paper", source_path: ctx.sheet, cwd: root, root: root}

    assert {:ok, :dispatching} = machine(store, {:dispatch, "thread", "lease", "worker", 4242})
    assert {:ok, :running} = machine(store, {:turn, {:transition, turn, bound}})

    assert {:ok, :observed} =
             machine(store, {:turn, {:transition, turn, {:observed, "two", nil}}})

    assert {:ok, :reaped} = machine(store, {:reaped, "thread", "lease", "worker", 4242})
    assert {:ok, _} = machine(store, {:turn, {:settle, ended, "unknown", :release}})
    assert {:ok, _} = machine(store, {:catalog, {:delta, source(ctx, "paper"), [known]}})
  end

  defp opened(store, source, id) do
    {:ok, task} = machine(store, {:catalog, {:open, source, id}})
    task
  end

  defp machine(store, op), do: MachineStore.operation(op, server: store)

  defp row(id) do
    %{
      native_id: id,
      title: id,
      cwd: "/orchard",
      root: "/orchard",
      agent: "pencil",
      source: "desk",
      source_path: nil,
      holder: "unknown",
      updated_at: @now - 60,
      project_id: "project",
      folder_id: "folder",
      parent_id: nil,
      archived: false
    }
  end
end
