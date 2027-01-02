defmodule FermixCore.Coding.SyncTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Sync
  alias FermixCore.Coding.Home
  alias FermixCore.Computers.Outcome
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodeNotices
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  setup do
    home = SafeRm.make_tmp_dir!("code-sync")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    file = MachineStore.path(home)
    store = start_supervised!({MachineStore, name: nil, path: file, open?: true})
    db = Path.join(home, "memory.db")

    repo =
      start_supervised!({Repo, name: nil, enabled: true, database_path: db, coding_store: store})

    registry = :"sync_streams_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, "home", "main"}, :desktop)
    own = [registry: registry] ++ CodingDriver.listening()
    lab = %{home: "home", owner: "main", executor_id: "lab", store: store, opts: own}
    %{repo: repo, registry: registry, store: store, lab: lab}
  end

  # The linked computer's side of one standing watch: the test holds it at
  # the moment it starts to wait, so more than one signal can be there.
  defp watching(ctx, seen) do
    test = self()

    hold = fn _cursor ->
      send(test, {:waiting, self()})

      receive do
        :go -> :ok
      after
        10_000 -> raise "the test never released the watch"
      end
    end

    asked(%{ctx.lab | opts: [watching: hold] ++ ctx.lab.opts}, seen)
  end

  defp asked(s, seen) do
    req = %{"type" => "coding_watch", "executor_id" => "lab", "binding_revision" => 1}
    req = Map.merge(req, %{"after_seq" => 0, "recaps" => %{}})
    req = if seen, do: Map.put(req, "index_rev", seen), else: req
    Task.async(fn -> Sync.watch(s, req) end)
  end

  # The linked computer answers the home's watch with no events and one
  # signal, which the home passes on to the owner's apps.
  defp pulled(ctx, signals),
    do:
      Home.Sync.follow(
        linked(ctx, %{
          "events" => [],
          "signals" => signals,
          "index_rev" => 1,
          "more" => false
        }),
        nil
      )

  # The home's scope of a computer that answers every request with `reply`.
  defp linked(ctx, reply) do
    test = self()

    invoke = fn _, _, op, %{"request" => request}, _, opts ->
      send(test, {:asked, op, request, opts[:deadline_ms]})
      answered(reply)
    end

    %{
      peer: %{device_id: "computer", connected: true},
      home: "home",
      owner: "main",
      actor: "owner",
      stream: "follow",
      device: "phone",
      client: :phone,
      epoch: 1,
      binding_revision: 1,
      executor_id: "lab",
      repo: ctx.repo,
      authorized?: fn -> true end,
      opts: [invoke: invoke, registry: ctx.registry]
    }
  end

  defp answered(%Outcome{} = refused), do: {:error, refused}

  defp answered(reply),
    do: {:ok, %Outcome{status: :ok, computer: "computer", result: %{"result" => reply}}}

  test "a linked computer's change is taken only as it was recorded, with an agent and a time",
       ctx do
    followed = fn event ->
      event = event |> Jason.encode!() |> Jason.decode!()
      answer = %{"events" => [event], "signals" => [], "index_rev" => 1, "more" => true}
      # The same words answer the acknowledgement.
      answer = Map.put(answer, "through", 1)
      Home.Sync.follow(linked(ctx, answer), nil)
    end

    s = %{home: "home", owner: "main"}
    recorded = CodeNotices.event(s, 1, agent: "codex", at: 100)

    for wrong <- [
          %{recorded | agent: "claude"},
          %{recorded | at: 101},
          CodeNotices.event(s, 1, agent: "gemini"),
          CodeNotices.event(s, 1, at: nil),
          CodeNotices.event(s, 1, at: -1)
        ],
        do: assert({:error, :invalid_change} == followed.(wrong))

    assert {:ok, 1, 1, true} = followed.(recorded)
  end

  test "a linked computer is asked once, briefly, what a page's sessions are called", ctx do
    names = %{
      "t1" => %{
        "title" => "Count the crates",
        "folder_name" => "orchard",
        "project_id" => "p1",
        "state" => "needs_answer"
      },
      "t2" => %{"title" => String.duplicate("a", 641), "folder_name" => 7, "state" => "asleep"},
      "t9" => %{"title" => "Never asked for"}
    }

    s = linked(ctx, %{"names" => names})
    assert {:ok, known} = Home.Sync.names(s, ["t1", "t2", "t3"])

    assert known["t1"] == %{
             title: "Count the crates",
             folder_name: "orchard",
             project_id: "p1",
             state: "needs_answer"
           }

    assert known["t2"] == %{title: nil, folder_name: nil, project_id: nil, state: nil}
    assert known["t3"] == %{} and not is_map_key(known, "t9")
    # An owner waits for this answer, so it has 2 s where any other has 30.
    assert_received {:asked, "watch", %{"names" => ["t1", "t2", "t3"]}, 2_000}
    refute_received {:asked, _, _, _}
  end

  test "a linked computer that is away, slow or answers otherwise leaves its sessions unnamed",
       ctx do
    away = put_in(linked(ctx, %{"names" => %{}}).peer.connected, false)
    assert {:ok, %{}} == Home.Sync.names(away, ["t1"])
    refute_received {:asked, _, _, _}
    slow = linked(ctx, %Outcome{status: :timed_out, computer: "computer", deadline_ms: 2_000})
    assert {:ok, %{}} == Home.Sync.names(slow, ["t1"])
    assert {:ok, %{}} == Home.Sync.names(linked(ctx, %{"names" => "none"}), ["t1"])
  end

  test "a computer refuses to name more sessions than an inbox page holds, or none" do
    ask = %{"type" => "coding_watch", "executor_id" => "lab", "binding_revision" => 1}
    ids = &Enum.map(1..&1, fn n -> "t#{n}" end)
    assert Sync.valid?(Map.put(ask, "names", ids.(50)))
    for bad <- [[], ids.(51), [7], "t1"], do: refute(Sync.valid?(Map.put(ask, "names", bad)))
    refute Sync.valid?(ask)
  end

  test "a linked computer's turn words reach the owner's apps, and a tail's only its connection",
       ctx do
    signal = %{"kind" => "activity", "task" => "t1", "status" => "completed"}
    assert {:ok, 0, 1, false} = pulled(ctx, [signal])
    assert_received {:coding_activity, "lab", "t1", "completed"}

    for status <- ~w(unheard tail_ended) do
      assert {:ok, 0, 1, false} =
               pulled(ctx, [%{"kind" => "activity", "task" => "t1", "status" => status}])

      refute_received {:coding_activity, _, _, _}
    end

    fed = %{"kind" => "tail", "task" => "t1", "stream" => "conn-1", "seq" => 4}
    ended = %{"kind" => "tail", "task" => "t1", "stream" => "conn-1", "status" => "tail_ended"}
    assert {:ok, 0, 1, false} = pulled(ctx, [fed, ended])
    assert_received {:coding_tail, "lab", "t1", "conn-1", 4}
    assert_received {:coding_tail, "lab", "t1", "conn-1", :ended}
    assert {:ok, 0, 1, false} = pulled(ctx, [%{fed | "seq" => 0}, %{fed | "stream" => 7}])
    refute_received {:coding_tail, _, _, _, _}
  end

  test "every signal one watch answer carries reaches the owner's apps", ctx do
    done = %{"kind" => "activity", "task" => "t1", "status" => "completed"}
    feed = %{"kind" => "progress", "task" => "t2", "positions" => %{"desktop" => 4}}
    assert {:ok, 0, 1, false} = pulled(ctx, [done, %{"kind" => "index"}, feed])
    assert_received {:coding_activity, "lab", "t1", "completed"}
    assert_received {:coding_index, "lab"}
    assert_received {:coding_progress, "lab", "t2", 4}
  end

  test "choices that changed on a linked computer reach the owner's apps, and nothing else does",
       ctx do
    changed = %{"kind" => "options", "agent" => "claude", "folder" => "folder-1"}
    assert {:ok, 0, 1, false} = pulled(ctx, [changed])
    assert_received {:coding_options, "lab", "claude", "folder-1"}

    for wrong <- [
          %{"agent" => "another"},
          %{"folder" => ""},
          %{"folder" => String.duplicate("f", 129)},
          %{"folder" => 7}
        ] do
      assert {:ok, 0, 1, false} = pulled(ctx, [Map.merge(changed, wrong)])
    end

    assert {:ok, 0, 1, false} = pulled(ctx, [Map.delete(changed, "folder")])
    refute_received {:coding_options, _, _, _}
  end

  test "a list of commands that changed on a linked computer reaches the owner's apps", ctx do
    changed = %{"kind" => "commands", "agent" => "claude", "folder" => "folder-1"}
    assert {:ok, 0, 1, false} = pulled(ctx, [changed])
    assert_received {:coding_commands, "lab", "claude", "folder-1"}
    odd = [%{"agent" => "another"}, %{"folder" => ""}, %{"folder" => String.duplicate("f", 129)}]

    for wrong <- odd,
        do: assert({:ok, 0, 1, false} = pulled(ctx, [Map.merge(changed, wrong)]))

    assert {:ok, 0, 1, false} = pulled(ctx, [Map.delete(changed, "folder")])
    refute_received {:coding_commands, _, _, _}
  end

  # It is said as JSON, so what reaches the apps is held to the form they are told.
  test "what is left of a plan on a linked computer reaches the owner's apps, and nothing beside it",
       ctx do
    week = %{"length" => "Week", "used" => 81, "mark" => "close", "opens_at" => 1_800_300_000}
    meadow = %{"length" => "5 hours", "model" => "Meadow", "used" => 4, "mark" => "ok"}
    read = %{"state" => "read", "read_at" => 1_800_000_000, "limits" => [week, meadow]}
    unreadable = Map.delete(%{read | "state" => "unreadable"}, "limits")
    said = %{"kind" => "usage", "agent" => "claude"}

    for usage <- [read, %{read | "limits" => []}, unreadable] do
      assert {:ok, 0, 1, false} = pulled(ctx, [Map.put(said, "usage", usage)])
      assert_received {:coding_usage, "lab", "claude", ^usage}
    end

    assert {:ok, 0, 1, false} = pulled(ctx, [said])
    assert_received {:coding_usage, "lab", "claude", nil}

    odd = [
      7,
      %{},
      Map.delete(read, "read_at"),
      Map.put(read, "account", "gardener@example.test"),
      Map.put(unreadable, "limits", []),
      %{read | "read_at" => -1},
      %{read | "limits" => %{}},
      %{read | "limits" => List.duplicate(week, 33)}
    ]

    limits = [
      7,
      Map.delete(week, "mark"),
      %{week | "mark" => "full"},
      %{week | "used" => 101},
      %{week | "used" => 4.5},
      %{week | "opens_at" => nil},
      %{week | "length" => ""},
      %{week | "length" => String.duplicate("w", 201)},
      Map.put(week, "model", 7),
      Map.put(week, "model_ids", ["row"]),
      Map.put(week, "spent", 12)
    ]

    for usage <- odd ++ Enum.map(limits, &%{read | "limits" => [week, &1]}),
        do: assert({:ok, 0, 1, false} = pulled(ctx, [Map.put(said, "usage", usage)]))

    assert {:ok, 0, 1, false} = pulled(ctx, [%{said | "agent" => "another"}])
    refute_received {:coding_usage, _, _, _}
  end

  # The newest is what is left, whatever was said between two watches.
  test "what is left of a plan goes back once for each harness, as it was said last", ctx do
    watch = watching(ctx, 1)
    assert_receive {:waiting, pid}
    share = &%{state: :read, read_at: 1_800_000_000, limits: [%{used: &1}]}
    say = &(:ok = Activity.announce(ctx.lab, {:coding_usage, "lab", &1, &2}))
    for used <- [10, 20], do: say.("codex", share.(used))
    say.("claude", share.(30))
    say.("claude", nil)
    send(pid, :go)
    assert {:ok, %{signals: signals}} = Task.await(watch, 10_000)

    assert signals == [
             %{kind: "usage", agent: "codex", usage: share.(20)},
             %{kind: "usage", agent: "claude"}
           ]
  end

  test "every signal there is goes back in one answer, each once", ctx do
    watch = watching(ctx, 1)
    assert_receive {:waiting, pid}

    said(ctx, "t1", "running")
    listed(ctx)
    listed(ctx)
    :ok = Activity.progress(ctx.lab, %{task_id: "t2"}, %{desktop: 3})
    :ok = Activity.progress(ctx.lab, %{task_id: "t2"}, %{desktop: 4})
    :ok = Activity.tail(ctx.lab, "t2", "conn-1", 3)
    :ok = Activity.tail(ctx.lab, "t2", "conn-1", 4)
    :ok = Activity.tail(ctx.lab, "t2", "conn-2", :ended)

    for folder <- ~w(f1 f2 f1),
        do: :ok = Activity.announce(ctx.lab, {:coding_options, "lab", "codex", folder})

    for _ <- 1..2, do: :ok = Activity.announce(ctx.lab, {:coding_commands, "lab", "codex", "f1"})
    send(pid, :go)

    assert {:ok, %{signals: signals, index_rev: 1}} = Task.await(watch, 10_000)

    assert signals == [
             %{kind: "activity", task: "t1", status: "running"},
             %{kind: "index"},
             %{kind: "progress", task: "t2", positions: %{desktop: 4}},
             %{kind: "tail", task: "t2", stream: "conn-1", seq: 4},
             %{kind: "tail", task: "t2", stream: "conn-2", status: "tail_ended"},
             %{kind: "options", agent: "codex", folder: "f2"},
             %{kind: "options", agent: "codex", folder: "f1"},
             %{kind: "commands", agent: "codex", folder: "f1"}
           ]
  end

  # A question asked, answered and followed by another leaves the turn
  # waiting: the last word an app hears of it says so.
  test "a turn's word that comes again is told where it came last", ctx do
    watch = watching(ctx, 1)
    assert_receive {:waiting, pid}, 10_000
    for word <- ~w(needs_input resolved needs_input), do: said(ctx, "t1", word)
    said(ctx, "t2", "resolved")
    send(pid, :go)

    assert {:ok, %{signals: signals}} = Task.await(watch, 10_000)

    assert Enum.map(signals, &{&1.task, &1.status}) ==
             [{"t1", "resolved"}, {"t1", "needs_input"}, {"t2", "resolved"}]
  end

  defp said(ctx, task, word),
    do: :ok = Activity.announce(ctx.lab, {:coding_activity, "lab", task, word})

  defp listed(ctx), do: :ok = Activity.announce(ctx.lab, {:coding_index, "lab"})

  # The first watch, after which this computer listens for the home.
  defp begun(ctx) do
    assert {:ok, %{signals: [%{kind: "index"}], index_rev: rev}} = answer(ctx, nil)
    rev
  end

  # Of a watch that has something to tell: one with nothing waits longer.
  defp answer(ctx, seen), do: Task.await(asked(ctx.lab, seen), 10_000)

  # Everything here ends a view an app has open, or moves it for the last
  # time: nothing after it would bring the app right.
  test "what is said between two watches is told by the next, and only once", ctx do
    rev = begun(ctx)
    :ok = Activity.progress(ctx.lab, %{task_id: "t1"}, %{phone: 7})
    :ok = Activity.progress(ctx.lab, %{task_id: "t1"}, %{desktop: 9})
    said(ctx, "t1", "completed")
    :ok = Activity.tail(ctx.lab, "t2", "conn-1", 6)
    :ok = Activity.tail(ctx.lab, "t2", "conn-1", :ended)

    assert {:ok, %{signals: signals}} = answer(ctx, rev)

    assert signals == [
             %{kind: "progress", task: "t1", positions: %{phone: 7, desktop: 9}},
             %{kind: "activity", task: "t1", status: "completed"},
             %{kind: "tail", task: "t2", stream: "conn-1", seq: 6},
             %{kind: "tail", task: "t2", stream: "conn-1", status: "tail_ended"}
           ]

    watch = watching(ctx, rev)
    assert_receive {:waiting, pid}, 10_000
    said(ctx, "t3", "running")
    send(pid, :go)
    assert {:ok, %{signals: [%{task: "t3"}]}} = Task.await(watch, 10_000)
  end

  test "what the journal holds does not keep back what was said", ctx do
    rev = begun(ctx)
    root = SafeRm.make_tmp_dir!("code-sync-folder")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    :ok = CodingStore.lose_turn!(ctx.store, "home", root)
    :ok = Activity.tail(ctx.lab, "t2", "conn-1", :ended)

    assert {:ok, %{events: [_ | _], signals: signals}} = answer(ctx, rev)
    assert Enum.map(signals, & &1.kind) == ["tail", "index"]
  end

  # The home passes no revision after an answer it did not take in.
  test "an answer the home did not take in is told again, with what came since", ctx do
    rev = begun(ctx)
    :ok = Activity.tail(ctx.lab, "t2", "conn-1", 6)
    :ok = Activity.tail(ctx.lab, "t3", "conn-1", :ended)
    assert {:ok, %{signals: [_, _]}} = answer(ctx, rev)
    :ok = Activity.tail(ctx.lab, "t2", "conn-1", 8)

    assert {:ok, %{signals: signals}} = answer(ctx, nil)

    assert signals == [
             %{kind: "tail", task: "t3", stream: "conn-1", status: "tail_ended"},
             %{kind: "tail", task: "t2", stream: "conn-1", seq: 8},
             %{kind: "index"}
           ]
  end

  test "more than one answer carries is told by the watches after it", ctx do
    rev = begun(ctx)
    most = Sync.max_signals()
    for n <- 1..(most + 2), do: said(ctx, "t#{n}", "running")

    assert {:ok, %{signals: first}} = answer(ctx, rev)
    assert {:ok, %{signals: rest}} = answer(ctx, rev)
    assert Enum.map(first ++ rest, & &1.task) == for(n <- 1..(most + 2), do: "t#{n}")
    assert length(first) == most
  end

  test "a list change between two watches is answered at once by the next", ctx do
    watch = watching(ctx, 0)
    assert {:ok, %{signals: [%{kind: "index"}], index_rev: 1}} = Task.await(watch, 10_000)
    refute_received {:waiting, _}
  end

  # A turn that ends while the home is between two watches, or away, leaves its
  # result and another state of its session. Told only the result, the home
  # would hold the new revision and its apps' rows would show the turn at work.
  test "a list change is told beside the changes the home has yet to take in", ctx do
    root = SafeRm.make_tmp_dir!("code-sync-folder")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    :ok = CodingStore.lose_turn!(ctx.store, "home", root)

    for seen <- [nil, 1] do
      assert {:ok, answer} = Task.await(watching(ctx, seen), 10_000)
      assert %{events: [%{kind: "result"} | _], signals: [%{kind: "index"}]} = answer
      # Once told, it is not told again with the next page.
      assert answer.index_rev > 1
      assert {:ok, next} = Task.await(watching(ctx, answer.index_rev), 10_000)
      assert %{events: [_ | _], signals: []} = next
    end

    refute_received {:waiting, _}
  end
end
