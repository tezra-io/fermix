defmodule FermixCore.Coding.SyncTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Sync
  alias FermixCore.Coding.Home
  alias FermixCore.Computers.Outcome
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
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
    %{repo: repo, registry: registry, store: store}
  end

  # The linked computer's side of one standing watch: the test holds it at
  # the moment it starts to wait, so signals can queue behind the first.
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

    s = %{
      home: "home",
      owner: "main",
      executor_id: "lab",
      store: ctx.store,
      opts: [registry: ctx.registry, watching: hold]
    }

    req = %{"type" => "coding_watch", "executor_id" => "lab", "binding_revision" => 1}
    req = Map.put(req, "after_seq", 0)
    req = if seen, do: Map.put(req, "index_rev", seen), else: req
    Task.async(fn -> Sync.watch(s, req) end)
  end

  # The linked computer answers the home's watch with no events and one
  # signal, which the home passes on to the owner's apps.
  defp pulled(ctx, signals) do
    answer = %Outcome{
      status: :ok,
      computer: "computer",
      result: %{"result" => %{"events" => [], "signals" => signals, "index_rev" => 1}}
    }

    s = %{
      peer: %{device_id: "computer"},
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
      opts: [invoke: fn _, _, _, _, _, _ -> {:ok, answer} end, registry: ctx.registry]
    }

    Home.Sync.pull(s)
  end

  test "a linked computer's turn words reach the owner's apps, and a tail's only its connection",
       ctx do
    signal = %{"kind" => "activity", "task" => "t1", "status" => "completed"}
    assert {:ok, 0} = pulled(ctx, [signal])
    assert_received {:coding_activity, "lab", "t1", "completed"}

    for status <- ~w(unheard tail_ended) do
      assert {:ok, 0} = pulled(ctx, [%{"kind" => "activity", "task" => "t1", "status" => status}])
      refute_received {:coding_activity, _, _, _}
    end

    fed = %{"kind" => "tail", "task" => "t1", "stream" => "conn-1", "seq" => 4}
    ended = %{"kind" => "tail", "task" => "t1", "stream" => "conn-1", "status" => "tail_ended"}
    assert {:ok, 0} = pulled(ctx, [fed, ended])
    assert_received {:coding_tail, "lab", "t1", "conn-1", 4}
    assert_received {:coding_tail, "lab", "t1", "conn-1", :ended}
    assert {:ok, 0} = pulled(ctx, [%{fed | "seq" => 0}, %{fed | "stream" => 7}])
    refute_received {:coding_tail, _, _, _, _}
  end

  test "every signal one watch answer carries reaches the owner's apps", ctx do
    done = %{"kind" => "activity", "task" => "t1", "status" => "completed"}
    feed = %{"kind" => "progress", "task" => "t2", "positions" => %{"desktop" => 4}}
    assert {:ok, 0} = pulled(ctx, [done, %{"kind" => "index"}, feed])
    assert_received {:coding_activity, "lab", "t1", "completed"}
    assert_received {:coding_index, "lab"}
    assert_received {:coding_progress, "lab", "t2", 4}
  end

  test "signals that arrive while a watch answers all go back in its answer", ctx do
    watch = watching(ctx, 1)
    assert_receive {:waiting, pid}

    send(pid, {:coding_activity, "lab", "t1", "running"})
    send(pid, {:coding_index, "lab"})
    send(pid, {:coding_index, "lab"})
    send(pid, {:coding_feed, "lab", "t2", %{desktop: 3}})
    send(pid, {:coding_feed, "lab", "t2", %{desktop: 4}})
    send(pid, {:coding_tail, "lab", "t2", "conn-1", 3})
    send(pid, {:coding_tail, "lab", "t2", "conn-1", 4})
    send(pid, {:coding_tail, "lab", "t2", "conn-2", :ended})
    send(pid, :go)

    assert {:ok, %{signals: signals, index_rev: 1}} = Task.await(watch, 10_000)

    assert signals == [
             %{kind: "activity", task: "t1", status: "running"},
             %{kind: "index"},
             %{kind: "progress", task: "t2", positions: %{desktop: 4}},
             %{kind: "tail", task: "t2", stream: "conn-1", seq: 4},
             %{kind: "tail", task: "t2", stream: "conn-2", status: "tail_ended"}
           ]
  end

  # A question asked, answered and followed by another leaves the turn
  # waiting: the last word an app hears of it says so.
  test "a turn's word that comes again is told where it came last", ctx do
    watch = watching(ctx, 1)
    assert_receive {:waiting, pid}, 10_000
    for word <- ~w(needs_input resolved needs_input), do: said(pid, "t1", word)
    said(pid, "t2", "resolved")
    send(pid, :go)

    assert {:ok, %{signals: signals}} = Task.await(watch, 10_000)

    assert Enum.map(signals, &{&1.task, &1.status}) ==
             [{"t1", "resolved"}, {"t1", "needs_input"}, {"t2", "resolved"}]
  end

  defp said(pid, task, word), do: send(pid, {:coding_activity, "lab", task, word})

  test "a list change between two watches is answered at once by the next", ctx do
    watch = watching(ctx, 0)
    assert {:ok, %{signals: [%{kind: "index"}], index_rev: 1}} = Task.await(watch, 10_000)
    refute_received {:waiting, _}
  end
end
