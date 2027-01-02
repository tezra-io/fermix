defmodule FermixCore.Coding.ReplayHistoryTest do
  @moduledoc """
  The history of a session that its harness's program alone can say.
  `FermixTestSupport.ChalkHarness` is such a harness, and its program here is the stand-in for
  one that speaks the Agent Client Protocol, so a page is read through the real worker and
  the real driver.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.History
  alias FermixCore.Coding.Executor.HistoryPage
  alias FermixCore.Coding.Executor.ProgramSessions
  alias FermixCore.Coding.Executor.ReplayHistory
  alias FermixCore.Coding.Executor.ReplayReader
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Store.Segments
  alias FermixTestSupport.FakeAgy
  alias FermixTestSupport.SafeRm

  @session "11111111-aaaa-4aaa-8aaa-000000000001"

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    dir = SafeRm.make_tmp_dir!("replay-history")
    on_exit(fn -> SafeRm.rm_rf!(dir) end)
    active = :"replays_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: active})
    replays = start_supervised!({DynamicSupervisor, strategy: :one_for_one, max_children: 16})
    # What the program says the next time it is started.
    part = start_supervised!({Agent, fn -> nil end})

    opts = [
      home: dir,
      user: "someone",
      path: "/usr/bin:/bin",
      find_executable: fn "chalk" -> "/bin/sh" end,
      chalk_args: fn :replay -> Agent.get(part, & &1)["argv"] end,
      worker: ctx.worker,
      active: active,
      replays: replays,
      reference: %{key: :crypto.strong_rand_bytes(32), aad: "owner"},
      before_launch: fn _root -> :ok end
    ]

    task = %{
      agent: "chalk",
      task_id: "t1",
      native_id: @session,
      root: Path.dirname(dir),
      cwd: dir,
      source_path: nil
    }

    %{dir: dir, opts: opts, task: task, part: part, replays: replays}
  end

  describe "a page of its history" do
    test "has what its driver makes of all it said, in the turns it ran them in", ctx do
      says(ctx, turn(1) ++ turn(2))
      assert {:ok, page} = page(ctx)

      assert Enum.map(page.items, &{&1.kind, &1.item_id, &1[:text]}) == [
               {"user", "message-0", "Water bed 1"},
               {"command", "call-1", nil},
               {"reply", "said-1", "Bed 1 is wet."},
               {"user", "message-4", "Water bed 2"},
               {"command", "call-2", nil},
               {"reply", "said-2", "Bed 2 is wet."}
             ]

      # A turn has the name its driver gave it as it ran: its first record after the message.
      {one, two} = {ref("thought-1"), ref("thought-2")}
      assert Enum.map(page.items, & &1.turn_ref) == [one, one, one, two, two, two]
      assert Enum.map(page.turns, & &1.turn_ref) == [one, two]
      assert page.next_cursor == nil
    end

    # A list has no ID, and the driver names no turn by one as it runs either.
    test "names a turn that begins with a list by what comes after it", ctx do
      list = %{"entries" => [%{"content" => "Dig", "priority" => "low", "status" => "pending"}]}
      asked = FakeAgy.asked(@session, "Water bed 1")
      says(ctx, [asked, FakeAgy.update(@session, "plan", list), ran("call-1", "wet")])
      assert {:ok, %{items: [_, _, _] = items}} = page(ctx)
      assert items |> Enum.map(& &1.turn_ref) |> Enum.uniq() == [ref("call-1")]
    end

    test "is found behind any number of records that show nothing", ctx do
      thoughts = for n <- 1..120, do: FakeAgy.thought(@session, "thought-#{n}", "Which can?")
      says(ctx, [FakeAgy.asked(@session, "Water bed 1"), ran("call-1", "wet")] ++ thoughts)
      assert {:ok, %{items: items, next_cursor: nil}} = page(ctx, %{"limit" => 3})
      assert Enum.map(items, & &1.item_id) == ["message-0", "call-1"]
    end

    test "is read back from the copy, and the newest one of a new start", ctx do
      first = says(ctx, Enum.flat_map(1..4, &turn/1))
      assert {:ok, %{items: newest, next_cursor: more}} = page(ctx, %{"limit" => 5})
      assert {:ok, %{items: older, next_cursor: rest}} = page(ctx, from(more, 5))
      assert {:ok, %{items: oldest, next_cursor: nil}} = page(ctx, from(rest, 5))
      assert length(newest) == 5 and length(older) == 5

      assert Enum.map(oldest ++ older ++ newest, & &1.item_id) ==
               for(n <- 1..4, id <- ["message-#{4 * n - 4}", "call-#{n}", "said-#{n}"], do: id)

      assert starts(first) == 1

      # A terminal went on with it. What it wrote is on the newest page, and the place an
      # app reads on from is still the same.
      second = says(ctx, Enum.flat_map(1..5, &turn/1))
      assert {:ok, %{items: [_, _, %{item_id: "said-5"}]}} = page(ctx, %{"limit" => 3})
      assert {:ok, %{items: again}} = page(ctx, from(more, 5))
      assert named(again) == named(older)
      assert {starts(first), starts(second)} == {1, 1}
    end

    # The copy is one start of the program in the session's folder, as a turn is.
    test "starts its program only where whoever reads says that one may start there", ctx do
      test = self()
      waits = fn root -> send(test, {:asked, root}) && {:error, :vendor_config_changed} end
      held = %{ctx | opts: Keyword.put(ctx.opts, :before_launch, waits)}
      launch = says(ctx, Enum.flat_map(1..2, &turn/1))

      assert page(held) == {:error, :vendor_config_changed}
      assert_received {:asked, root}
      assert root == ctx.task.root
      assert starts(launch) == 0

      # A page of the copy there is starts nothing, and is read.
      assert {:ok, %{items: [_, _, _], next_cursor: more}} = page(ctx, %{"limit" => 3})
      assert {:ok, %{items: [_, _, _], next_cursor: nil}} = page(held, from(more, 3))
      refute_received {:asked, _root}
      assert starts(launch) == 1

      # Whoever reads always says it: a read that says nothing of it is none.
      unasked = %{ctx | opts: Keyword.delete(ctx.opts, :before_launch)}
      assert_raise KeyError, fn -> page(unasked) end
    end

    # No record of this program's shows more than one, and Paper's driver has one that does.
    # Its program keeps a message that nothing answered, such as one that was stopped, and says
    # the next one right after it.
    test "has a message that got no answer in a turn of its own, and one of Plan mode as it was written",
         ctx do
      says(ctx, [
        FakeAgy.asked(@session, "Water the mint"),
        FakeAgy.asked(@session, "/plan"),
        FakeAgy.asked(@session, " Water the sage"),
        FakeAgy.reply(@session, "said-1", "Wet.")
      ])

      assert {:ok, page} = page(ctx)

      assert Enum.map(page.items, &{&1.kind, &1.text, &1.item_id, &1.turn_ref}) == [
               {"user", "Water the mint", "message-0", ref("message-0")},
               {"user", "Water the sage", "message-1", ref("said-1")},
               {"reply", "Wet.", "said-1", ref("said-1")}
             ]
    end

    test "goes on inside a record that shows more than one item", ctx do
      task = %{ctx.task | agent: "paper", native_id: "crane"}
      note = %{"type" => "reasoning", "id" => "c", "summary" => ["x", "y", "z"]}
      asked = %{"type" => "sheet", "id" => "crane"}

      copy =
        for {record, at} <- [{note, 1}, {asked, 0}],
            do: %{place: [at, record["id"]], record: record, turn: "one", waits?: false}

      key = Map.take(task, [:agent, :native_id, :cwd])
      assert {:ok, _reader} = ReplayReader.newest(key, fn -> {:ok, copy} end, ctx.opts)
      page = &ReplayHistory.page(Map.merge(task, reads(ctx)), &1, 1, [], ctx.opts)

      assert {:ok, y, %{at: [1, "c"], part: 1} = next} = page.(%{"at" => [1, "c"], "part" => 2})
      assert {:ok, x, nil} = page.(Map.new(next, fn {k, v} -> {"#{k}", v} end))
      shown = for page <- [x, y], {[item], _turns} <- [HistoryPage.shown(page)], do: item.item_id
      assert shown == ["sheet-c-x", "sheet-c-y"]
    end

    test "has no place in a session that was cut short, nor another's", ctx do
      says(ctx, turn(1) ++ turn(2))
      assert {:ok, %{next_cursor: more}} = page(ctx, %{"limit" => 2})
      other = %{ctx.task | task_id: "t2"}
      assert History.page(other, :desktop, from(more, 2), ctx.opts) == {:error, :stale_page}

      says(ctx, turn(1))
      assert {:ok, _page} = page(ctx)
      assert page(ctx, from(more, 2)) == {:error, :stale_page}
    end

    test "opens whole what a step printed, from the copy", ctx do
      long = Enum.map_join(1..900, "\n", &"row #{&1} of the bed")
      steps = [FakeAgy.asked(@session, "Count"), ran("call-1", long)]
      launch = says(ctx, steps)
      assert {:ok, %{items: [_asked, %{output_id: id}]}} = page(ctx)
      assert {:ok, printed} = History.output(ctx.task, ctx.opts[:reference], id, ctx.opts)
      assert printed.bytes == long
      assert starts(launch) == 1

      # The copy is gone and the program says something else by now.
      for {_, reader, _, _} <- DynamicSupervisor.which_children(ctx.replays),
          do: :ok = DynamicSupervisor.terminate_child(ctx.replays, reader)

      says(ctx, [FakeAgy.asked(@session, "Count"), ran("call-1", "none")])

      assert History.output(ctx.task, ctx.opts[:reference], id, ctx.opts) ==
               {:error, :output_changed}
    end
  end

  describe "a turn that Fermix runs in it" do
    test "is left out, under the name it has or before it has one", ctx do
      says(ctx, turn(1) ++ turn(2))
      running = %{active_turn_id: "turn-2", native_turn: "thought-2"}
      assert ids(ctx, running) == ["message-0", "call-1", "said-1"]
      # Another one is the terminal's.
      assert length(ids(ctx, %{running | native_turn: "thought-9"})) == 6
      assert length(ids(ctx, %{active_turn_id: nil, native_turn: nil})) == 6

      # It was asked, and the program has yet to say anything in it.
      says(ctx, turn(1) ++ [FakeAgy.asked(@session, "Water bed 2")])
      unnamed = %{active_turn_id: "turn-2", native_turn: nil}
      assert ids(ctx, unnamed) == ["message-0", "call-1", "said-1"]
      assert List.last(ids(ctx, %{unnamed | active_turn_id: nil})) == "message-4"
    end

    test "leaves an empty page where it is all there is, or its program has yet to keep it",
         ctx do
      started = %{source: "code", active_turn_id: "turn-1", native_turn: "thought-1"}
      first = Map.merge(%{last_result: nil}, started)
      says(ctx, turn(1))
      assert ids(ctx, first) == []

      plays(ctx, refuses(-32_603))
      assert ids(ctx, first) == []
      assert page(ctx) == {:error, :history_unavailable}
    end
  end

  # Its program says nothing of a compaction, so its command stands for one (`FermixCoding.Acp.Items`).
  describe "the command that shortens its session" do
    test "is a compaction in a turn of its own, where the harness asks for that", ctx do
      watered = [FakeAgy.asked(@session, "Water it"), FakeAgy.reply(@session, "said-1", "Wet.")]

      counted = [
        FakeAgy.asked(@session, "Count the cans"),
        FakeAgy.reply(@session, "said-2", "4")
      ]

      says(ctx, watered ++ [FakeAgy.asked(@session, "/compact")] ++ counted)
      assert {:ok, page} = page(ctx)

      assert Enum.map(page.items, &{&1.kind, &1.item_id, &1.turn_ref}) == [
               {"user", "message-0", ref("said-1")},
               {"reply", "said-1", ref("said-1")},
               {"compaction", "message-2", ref("message-2")},
               {"user", "message-3", ref("said-2")},
               {"reply", "said-2", ref("said-2")}
             ]

      refute inspect(page) =~ "/compact"

      # To a harness that does not ask for it, the command is the message that it is.
      session = Map.merge(ctx.task, reads(ctx))
      args = ctx.opts[:chalk_args].(:replay)
      assert {:ok, page, nil} = ReplayHistory.page(session, nil, 20, args, ctx.opts)
      assert {[_, _, asked, _, _], _turns} = HistoryPage.shown(page)
      assert %{kind: "user", text: "/compact", item_id: "message-2"} = asked
    end

    test "stays the owner's message where the program answered it", ctx do
      says(ctx, [
        FakeAgy.asked(@session, "/compact"),
        FakeAgy.reply(@session, "said-1", "Closed.")
      ])

      assert {:ok, %{items: [asked, answer]}} = page(ctx)
      assert %{kind: "user", text: "/compact"} = asked
      assert %{kind: "reply", text: "Closed."} = answer
    end

    test "is not shown while its turn runs, and is once that ended", ctx do
      says(ctx, turn(1) ++ [FakeAgy.asked(@session, "/compact")])
      running = %{active_turn_id: "turn-2", native_turn: nil}
      assert ids(ctx, running) == ["message-0", "call-1", "said-1"]
      assert {:ok, %{items: items}} = page(ctx)
      assert %{kind: "compaction", item_id: "message-4"} = List.last(items)
    end
  end

  describe "a session whose history is not to be had" do
    test "says that its program is signed out", ctx do
      plays(ctx, refuses(-32_000))
      assert page(ctx) == {:error, :signed_out}
    end

    test "says nothing more where its program ends, or is not there, and the log says why",
         ctx do
      plays(ctx, FakeAgy.greets() ++ [{:exit, 3}])
      log = capture_log(fn -> assert page(ctx) == {:error, :history_unavailable} end)
      assert log =~ "The chalk CLI did not give a session's history: :cli_exited"

      gone = %{ctx | opts: Keyword.put(ctx.opts, :find_executable, fn _ -> nil end)}
      log = capture_log(fn -> assert page(gone) == {:error, :history_unavailable} end)
      assert log =~ "did not give a session's history: :cli_unavailable"
    end

    test "is refused where it is more than Fermix reads, and none of it is shown", ctx do
      argv = floods(ctx, ":")
      Agent.update(ctx.part, fn _ -> %{"argv" => argv} end)
      assert page(ctx) == {:error, :history_too_large}
    end

    # The worker ends a program whose words nobody takes. Whoever reads is held here from
    # before the first of them until that has happened.
    test "is refused in the same words where a busy engine reads it late", ctx do
      [go, gone] = for name <- ["go", "gone"], do: Path.join(ctx.dir, name)
      {_out, 0} = System.cmd("mkfifo", [go, gone])
      argv = floods(ctx, "cat '#{go}'; exec 9> '#{gone}'")
      session = Map.take(ctx.task, [:agent, :native_id, :cwd])
      read = Task.async(fn -> ProgramSessions.replay(session, argv, ctx.opts) end)

      # It opens once the program was asked for the session.
      asked = File.open!(go, [:write, :raw])
      true = :erlang.suspend_process(read.pid)
      :ok = File.close(asked)
      # And ends with the last process of the program.
      assert File.read!(gone) == ""
      true = :erlang.resume_process(read.pid)
      assert Task.await(read, 20_000) == {:error, :history_too_large}
    end

    test "has none for a helper of the session, which its program names nowhere", ctx do
      says(ctx, turn(1))
      assert page(ctx, %{"subagent" => "call-1"}) == {:error, :history_unavailable}
    end

    test "leaves the copy there is as it was", ctx do
      says(ctx, Enum.flat_map(1..3, &turn/1))
      assert {:ok, %{next_cursor: more}} = page(ctx, %{"limit" => 3})
      plays(ctx, refuses(-32_000))
      assert page(ctx, %{"limit" => 3}) == {:error, :signed_out}
      assert {:ok, %{items: [_, _, _]}} = page(ctx, from(more, 3))
    end
  end

  # --- the session ------------------------------------------------------------

  # What a program is started with that says more of the session than Fermix reads.
  defp floods(ctx, then), do: ["-c", FakeAgy.flood(ctx.dir, @session, then)]

  # One turn of it: what the owner asked, a thought, a command and a reply.
  defp turn(n) do
    [
      FakeAgy.asked(@session, "Water bed #{n}"),
      FakeAgy.thought(@session, "thought-#{n}", "Which can?"),
      ran("call-#{n}", "wet"),
      FakeAgy.reply(@session, "said-#{n}", "Bed #{n} is wet.")
    ]
  end

  defp ran(id, printed) do
    more = FakeAgy.printed("completed", printed)
    FakeAgy.update(@session, "tool_call", FakeAgy.command(id, "water", more))
  end

  # From now on the program says this of the session as it loads it.
  defp says(ctx, steps) do
    loaded = [FakeAgy.answer(FakeAgy.opened(@session))]
    plays(ctx, FakeAgy.greets() ++ [FakeAgy.hears("session/load")] ++ steps ++ loaded)
  end

  defp refuses(code),
    do: FakeAgy.greets() ++ [FakeAgy.hears("session/load"), FakeAgy.fails(code, "No")]

  defp plays(ctx, steps) do
    launch = FakeAgy.launch(ctx.dir, steps)
    :ok = Agent.update(ctx.part, fn _ -> launch end)
    launch
  end

  defp starts(launch),
    do: launch |> FakeAgy.heard() |> Enum.count(&(&1["method"] == "initialize"))

  defp page(ctx, request \\ %{}), do: History.page(ctx.task, :desktop, request, ctx.opts)
  defp from(cursor, limit), do: %{"cursor" => cursor, "limit" => limit}

  # What a read of a page has to know of who reads.
  defp reads(ctx),
    do: %{reference: ctx.opts[:reference], audience: :desktop, copies: nil, helper: nil}

  # Its items, whose handles are sealed anew each time.
  defp named(items), do: Enum.map(items, &Map.drop(&1, [:output_id]))

  defp ids(ctx, more) do
    assert {:ok, page} = page(%{ctx | task: Map.merge(ctx.task, more)})
    Enum.map(page.items, & &1.item_id)
  end

  defp ref(turn), do: Segments.reference("t1", turn)
end
