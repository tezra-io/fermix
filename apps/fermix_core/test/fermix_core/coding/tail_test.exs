defmodule FermixCore.Coding.TailTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.History
  alias FermixCore.Coding.Executor.Tail
  alias FermixTestSupport.CodexReaders
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.WireSchema

  @id "70000000-0000-4000-8000-0000000000a1"
  @schema Path.expand("../../../priv/companion/coding.schema.json", __DIR__)
          |> File.read!()
          |> Jason.decode!()

  setup do
    root = SafeRm.make_tmp_dir!("code-tail")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    dir = Path.join([root, "projects", "work"])
    File.mkdir_p!(dir)
    path = Path.join(dir, @id <> ".jsonl")
    File.write!(path, row("u1", %{type: "user", message: %{content: "Fix the rounding"}}))
    active = :"tail_active_#{System.unique_integer([:positive])}"
    registry = :"tail_streams_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: active})
    start_supervised!({Registry, keys: :duplicate, name: registry})
    tails = start_supervised!({DynamicSupervisor, strategy: :one_for_one, max_children: 64})
    clock = start_supervised!({Agent, fn -> 0 end})
    {:ok, _} = Registry.register(registry, {:index, "home", "main"}, :desktop)

    scope = %{
      home: "home",
      owner: "main",
      executor_id: "lab",
      actor: "desk",
      stream: "conn-1",
      client: :desktop,
      opts: [active: active, tails: tails, registry: registry]
    }

    task = %{agent: "claude", task_id: "t1", native_id: @id, cwd: nil, source_path: path}

    opts = [
      claude_config_dir: root,
      reference: %{key: :crypto.strong_rand_bytes(32), aad: "owner"},
      now: fn -> Agent.get(clock, & &1) end,
      every_ms: 3_600_000
    ]

    %{scope: scope, task: task, opts: opts, path: path, clock: clock, active: active}
  end

  test "an open session's new lines reach its live view as history shows them, and wake the app",
       ctx do
    assert {:ok, _} = Tail.open(ctx.scope, ctx.task, ctx.opts)
    tail = tail(ctx)
    assert {:ok, %{items: [], seq: 0, resync: false}} = Tail.view(ctx.scope, "t1", 0)

    File.write!(ctx.path, row("a1", reply("Done")), [:append])
    tick(tail)
    assert_receive {:coding_tail, "lab", "t1", "conn-1", 1}

    assert {:ok, %{items: [item], seq: 1, resync: false, turn_id: nil}} =
             Tail.view(ctx.scope, "t1", 0)

    assert %{"kind" => "reply", "text" => "Done", "item_id" => id, "turn_ref" => turn} = item
    assert {:ok, %{items: page}} = History.page(ctx.task, :desktop, %{}, ctx.opts)
    assert %{item_id: ^id, turn_ref: ^turn} = Enum.find(page, &(&1[:text] == "Done"))
    assert {:ok, %{items: [], resync: false}} = Tail.view(ctx.scope, "t1", 1)

    tick(tail)
    refute_received {:coding_tail, _, _, _, _}
    assert {:ok, _} = Tail.open(ctx.scope, ctx.task, ctx.opts)
    assert tail(ctx) == tail
  end

  test "a message typed in the other app reaches the live view as history names it", ctx do
    assert {:ok, _} = Tail.open(ctx.scope, ctx.task, ctx.opts)
    tail = tail(ctx)

    File.write!(ctx.path, row("u2", %{type: "user", message: %{content: "Now the tax column"}}), [
      :append
    ])

    tick(tail)
    assert_receive {:coding_tail, "lab", "t1", "conn-1", 1}
    assert {:ok, %{items: [item]}} = Tail.view(ctx.scope, "t1", 0)
    assert %{"kind" => "user", "text" => "Now the tax column", "item_id" => id} = item
    assert WireSchema.errors(item, WireSchema.ref("coding_live_item"), @schema) == []
    assert {:ok, %{items: page}} = History.page(ctx.task, :desktop, %{}, ctx.opts)
    assert %{kind: "user", item_id: ^id} = Enum.find(page, &(&1[:text] == "Now the tax column"))
  end

  test "while Fermix runs a turn the tail waits, then starts again after the turn's lines", ctx do
    assert {:ok, _} = Tail.open(ctx.scope, ctx.task, ctx.opts)
    tail = tail(ctx)
    File.write!(ctx.path, row("a1", reply("Before")), [:append])
    tick(tail)
    assert_receive {:coding_tail, "lab", "t1", "conn-1", 1}

    turn = start_supervised!(Supervisor.child_spec({Agent, fn -> :ok end}, id: :turn))
    key = {"home", "lab", "main", "t1"}
    Agent.get(turn, fn _ -> Registry.register(ctx.active, key, nil) end)
    File.write!(ctx.path, row("a2", reply("Fermix's own turn")), [:append])
    tick(tail)
    refute_received {:coding_tail, _, _, _, _}
    # A tail waiting on Fermix's turn still runs: the app keeps it.
    assert Tail.kept?(ctx.scope, ctx.task)

    Agent.get(turn, fn _ -> Registry.unregister(ctx.active, key) end)
    tick(tail)
    assert {:ok, %{items: [], seq: 1, resync: true}} = Tail.view(ctx.scope, "t1", 0)
    assert {:ok, %{items: [], resync: false}} = Tail.view(ctx.scope, "t1", 1)

    File.write!(ctx.path, row("a3", reply("After")), [:append])
    tick(tail)
    assert_receive {:coding_tail, "lab", "t1", "conn-1", 2}
    assert {:ok, %{items: [%{"text" => "After"}], seq: 2}} = Tail.view(ctx.scope, "t1", 1)
  end

  # The app reads its history again after a Fermix turn. The tail starts before
  # that page is read, so a place it was finding meanwhile is past what the page
  # holds.
  test "a tail its app starts again keeps that place, whatever it finds later", ctx do
    assert :none = Tail.resume(ctx.scope, ctx.task, ctx.opts)
    assert {:ok, _} = Tail.open(ctx.scope, ctx.task, ctx.opts)
    assert {:ok, nil} = Tail.resume(ctx.scope, ctx.task, ctx.opts)
    tail = tail(ctx)

    turn = start_supervised!(Supervisor.child_spec({Agent, fn -> :ok end}, id: :turn))
    key = {"home", "lab", "main", "t1"}
    Agent.get(turn, fn _ -> Registry.register(ctx.active, key, nil) end)
    tick(tail)
    # The turn still runs: what it writes is in its own live view.
    assert {:ok, nil} = Tail.resume(ctx.scope, ctx.task, ctx.opts)
    File.write!(ctx.path, row("a1", reply("Fermix's own turn")), [:append])
    Agent.get(turn, fn _ -> Registry.unregister(ctx.active, key) end)

    assert {:ok, {:turn, _} = read} = Tail.resume(ctx.scope, ctx.task, ctx.opts)
    opts = Keyword.put(ctx.opts, :read, read)
    assert {:ok, %{items: page}} = History.page(ctx.task, :desktop, %{}, opts)
    assert List.last(page).text == "Fermix's own turn"

    File.write!(ctx.path, row("a2", reply("After the page")), [:append])
    assert {:ok, later, _path, _read} = History.anchor(ctx.task, :desktop, ctx.opts)
    late = {self(), Process.monitor(self()), :resume}
    :sys.replace_state(tail, &%{&1 | reading: late})
    assert :ok = GenServer.call(tail, {:read, :resume, {:ok, later}})
    tick(tail)
    assert {:ok, %{items: [%{"text" => "After the page"}]}} = Tail.view(ctx.scope, "t1", 0)
  end

  test "Close or ten minutes without a read end the tail, and only the lapse tells the app",
       ctx do
    assert {:ok, _} = Tail.open(ctx.scope, ctx.task, ctx.opts)
    tail = tail(ctx)
    ref = Process.monitor(tail)
    assert Tail.kept?(ctx.scope, ctx.task)
    Agent.update(ctx.clock, fn _ -> 599_000 end)
    :ok = Tail.renew(ctx.scope, "t1")
    :sys.get_state(tail)
    Agent.update(ctx.clock, fn _ -> 1_000_000 end)
    tick(tail)
    assert Process.alive?(tail)
    Agent.update(ctx.clock, fn _ -> 1_200_000 end)
    send(tail, {:tick, elem(:sys.get_state(tail).tick, 0)})
    # The app hears of the end only once it can find no tail.
    assert_receive {:coding_tail, "lab", "t1", "conn-1", :ended}

    assert Registry.lookup(ctx.active, {:tail, "home", "lab", "main", "desk", "conn-1", "t1"}) ==
             []

    assert_receive {:DOWN, ^ref, :process, ^tail, :normal}
    refute Tail.kept?(ctx.scope, ctx.task)
    assert {:ok, %{items: [], seq: 0, resync: true}} = Tail.view(ctx.scope, "t1", 3)

    assert {:ok, _} = Tail.open(ctx.scope, ctx.task, ctx.opts)
    again = tail(ctx)
    ref = Process.monitor(again)
    :ok = Tail.close(ctx.scope, "t1")
    assert_receive {:DOWN, ^ref, :process, ^again, :normal}
    refute_received {:coding_tail, _, _, _, :ended}
  end

  test "each connection of one app follows its own tail, and hears only of its own", ctx do
    other = %{ctx.scope | stream: "conn-2"}
    assert {:ok, _} = Tail.open(ctx.scope, ctx.task, ctx.opts)
    assert {:ok, _} = Tail.open(other, ctx.task, ctx.opts)
    tail = tail(ctx)

    [{second, _}] =
      Registry.lookup(ctx.active, {:tail, "home", "lab", "main", "desk", "conn-2", "t1"})

    refute second == tail

    File.write!(ctx.path, row("a1", reply("Done")), [:append])
    tick(tail)
    assert_receive {:coding_tail, "lab", "t1", "conn-1", 1}
    refute_received {:coding_tail, _, _, "conn-2", _}
    assert {:ok, %{items: [_], seq: 1}} = Tail.view(ctx.scope, "t1", 0)
    assert {:ok, %{items: [], seq: 0}} = Tail.view(other, "t1", 0)
    tick(second)
    assert_receive {:coding_tail, "lab", "t1", "conn-2", 1}

    ref = Process.monitor(second)
    Agent.update(ctx.clock, fn _ -> 1_200_000 end)
    :ok = Tail.renew(ctx.scope, "t1")
    :sys.get_state(tail)
    send(second, {:tick, elem(:sys.get_state(second).tick, 0)})
    assert_receive {:coding_tail, "lab", "t1", "conn-2", :ended}
    assert_receive {:DOWN, ^ref, :process, ^second, :normal}
    refute_received {:coding_tail, _, _, "conn-1", :ended}
    assert Tail.kept?(ctx.scope, ctx.task)
  end

  @tag :capture_log
  test "a tail that can no longer read its session ends and tells the app", ctx do
    assert {:ok, _} = Tail.open(ctx.scope, ctx.task, ctx.opts)
    tail = tail(ctx)
    ref = Process.monitor(tail)
    File.rename!(ctx.path, ctx.path <> ".moved")
    send(tail, {:tick, elem(:sys.get_state(tail).tick, 0)})
    assert_receive {:coding_tail, "lab", "t1", "conn-1", :ended}
    assert_receive {:DOWN, ^ref, :process, ^tail, :normal}
    refute Tail.kept?(ctx.scope, ctx.task)
  end

  # Codex goes on in another file once a thread is taken back, and writes the first no more.
  test "a tail whose session goes on in another file is over, and the next follows that one",
       ctx do
    assert {:ok, _} = Tail.open(ctx.scope, ctx.task, ctx.opts)
    tail = tail(ctx)
    ref = Process.monitor(tail)
    other = Path.join(Path.dirname(ctx.path), "later")
    File.mkdir!(other)
    path = Path.join(other, @id <> ".jsonl")
    File.write!(path, row("u1", %{type: "user", message: %{content: "Count the trees"}}))
    task = %{ctx.task | source_path: path}

    refute Tail.kept?(ctx.scope, task)
    assert_receive {:DOWN, ^ref, :process, ^tail, :normal}
    assert {:ok, _} = Tail.open(ctx.scope, task, ctx.opts)
    File.write!(path, row("a1", reply("Nineteen")), [:append])
    tick(tail(ctx))
    assert {:ok, %{items: [%{"text" => "Nineteen"}]}} = Tail.view(ctx.scope, "t1", 0)
    assert Tail.kept?(ctx.scope, task)
  end

  test "going back in a session ends every app's tail on it, and each is told", ctx do
    desk = {ctx.scope, ctx.task}
    phone = {%{ctx.scope | actor: "phone", client: :phone, stream: "conn-2"}, ctx.task}
    apart = {ctx.scope, %{ctx.task | task_id: "t2"}}
    for {scope, task} <- [desk, phone, apart], do: {:ok, _} = Tail.open(scope, task, ctx.opts)
    File.write!(ctx.path, row("a1", reply("Taken back later")), [:append])
    tick(tail(ctx))
    assert {:ok, %{items: [_], seq: 1}} = Tail.view(ctx.scope, "t1", 0)

    assert :ok = Tail.taken_back(ctx.scope, "t1")
    for stream <- ~w(conn-1 conn-2), do: assert_receive({:coding_tail, _, "t1", ^stream, :ended})
    for {scope, task} <- [desk, phone], do: refute(Tail.kept?(scope, task))
    assert {:ok, _} = Tail.open(ctx.scope, ctx.task, ctx.opts)
    assert {:ok, %{items: [], seq: 0, resync: false}} = Tail.view(ctx.scope, "t1", 0)
    assert Tail.kept?(ctx.scope, elem(apart, 1))
    refute_received {:coding_tail, _, "t2", _, _}
  end

  test "a session with no transcript to read has no tail", ctx do
    missing = %{ctx.task | source_path: Path.join(Path.dirname(ctx.path), "other.jsonl")}
    assert {:error, :history_unavailable} = Tail.open(ctx.scope, missing, ctx.opts)
    codex = %{ctx.task | agent: "codex", source_path: Path.join(ctx.path, "../missing.jsonl")}
    assert {:error, :history_unavailable} = Tail.open(ctx.scope, codex, ctx.opts)
    assert Registry.select(ctx.active, [{{:"$1", :_, :_}, [], [:"$1"]}]) == []
  end

  test "a Codex session's steps reach its live view as each finishes, under its history's IDs",
       ctx do
    {task, opts, turns} = codex(ctx)
    asked = asked()
    said = %{"type" => "agentMessage", "id" => "m1", "text" => "Counting"}

    ran = %{
      "type" => "commandExecution",
      "id" => "c1",
      "command" => "ls",
      "status" => "completed"
    }

    turns.([asked, said])
    assert {:ok, _} = Tail.open(ctx.scope, task, opts)
    tail = tail(ctx)
    tick(tail)
    assert {:ok, %{items: [], seq: 0}} = Tail.view(ctx.scope, "t1", 0)

    turns.([asked, said, ran])
    tick(tail)
    assert_receive {:coding_tail, "lab", "t1", "conn-1", 1}
    assert {:ok, %{items: [item], seq: 1}} = Tail.view(ctx.scope, "t1", 0)

    assert %{"kind" => "command", "item_id" => "c1", "status" => "completed", "turn_ref" => turn} =
             item

    assert {:ok, %{items: page}} = History.page(task, :desktop, %{}, opts)
    assert %{turn_ref: ^turn} = Enum.find(page, &(&1[:item_id] == "c1"))

    turns.([asked, said, ran])
    tick(tail)
    refute_received {:coding_tail, _, _, _, _}
    assert {:ok, %{items: [], seq: 1}} = Tail.view(ctx.scope, "t1", 1)
  end

  test "a Codex helper agent comes once as it starts and once as it ends, drawn as one", ctx do
    {task, opts, turns} = codex(ctx)
    asked = asked()
    started = helper("started", 1_797_568_449_066)
    ended = helper("completed", 1_797_568_460_066)
    said = %{"type" => "agentMessage", "id" => "m1", "text" => "Counted"}

    turns.([asked])
    assert {:ok, _} = Tail.open(ctx.scope, task, opts)
    tail = tail(ctx)

    turns.([asked, started])
    tick(tail)
    assert_receive {:coding_tail, "lab", "t1", "conn-1", 1}

    turns.([asked, started, ended])
    tick(tail)
    assert_receive {:coding_tail, "lab", "t1", "conn-1", 2}
    assert {:ok, %{items: [item], seq: 2}} = Tail.view(ctx.scope, "t1", 0)

    assert %{
             "kind" => "subagent",
             "category" => "subagent",
             "role" => "count",
             "started_at" => 1_797_568_449,
             "status" => "completed",
             "ended_at" => 1_797_568_460
           } = item

    turns.([asked, started, ended, said])
    tick(tail)
    assert_receive {:coding_tail, "lab", "t1", "conn-1", 3}
    assert {:ok, %{items: [%{"kind" => "reply"}], seq: 3}} = Tail.view(ctx.scope, "t1", 2)
  end

  test "a tail answers its app while a Codex read waits on the vendor", ctx do
    {task, opts, turns} = codex(ctx)
    asked = asked()
    said = %{"type" => "agentMessage", "id" => "m1", "text" => "Counting"}
    turns.([asked])
    assert {:ok, _} = Tail.open(ctx.scope, task, opts)
    tail = tail(ctx)
    turns.([asked, said])
    tick(tail)
    assert_receive {:coding_tail, "lab", "t1", "conn-1", 1}

    home = Keyword.fetch!(opts, :home)
    File.write!(Path.join(home, "hold"), "")
    turns.([asked, said, helper("started", 1_797_568_449_066)])
    {token, _timer} = :sys.get_state(tail).tick
    send(tail, {:tick, token})

    assert {:ok, %{items: [%{"kind" => "reply"}], seq: 1}} = Tail.view(ctx.scope, "t1", 0)
    assert {:ok, _} = Tail.open(ctx.scope, task, opts)
    assert tail(ctx) == tail
    assert {reader, _monitor, :read} = :sys.get_state(tail).reading

    ref = Process.monitor(reader)
    File.write!(Path.join(home, "go"), "")
    assert_receive {:DOWN, ^ref, :process, ^reader, :normal}, 10_000
    assert_receive {:coding_tail, "lab", "t1", "conn-1", 2}
  end

  # A Codex session in a home of its own, read by a stand-in app-server.
  # `turns` sets what its newest turn holds and grows the rollout. The
  # stand-in answers a read only once `go` exists while `hold` does.
  defp codex(ctx) do
    home = Path.join(ctx.path, "../../../codex-home") |> Path.expand()
    rollout = Path.join([home, ".codex", "sessions", "2026", "12", "18", "rollout-x.jsonl"])
    File.mkdir_p!(Path.dirname(rollout))
    File.write!(rollout, ~s({"type":"session_meta"}\n))
    stub = Path.join(home, "codex")

    File.write!(stub, """
    #!/bin/sh
    set -eu
    IFS= read -r initialize
    echo '{"id":1,"result":{"userAgent":"codex-cli/0.178.0"}}'
    IFS= read -r initialized
    while IFS= read -r line; do
      echo "$line" >> "$HOME/requests"
      id=${line#*'"id":'}; id=${id%%[!0-9]*}
      case "$line" in
        *'"thread/read"'*) printf '{"id":%s,"result":{"thread":{"id":"thread-1"}}}\\n' "$id" ;;
        *'"thread/turns/list"'*)
          i=0
          while [ -e "$HOME/hold" ] && [ ! -e "$HOME/go" ] && [ $i -lt 1500 ]; do
            sleep 0.01
            i=$((i + 1))
          done
          printf '{"id":%s,"result":%s}\\n' "$id" "$(cat "$HOME/turns.json")" ;;
        *) exit 1 ;;
      esac
    done
    """)

    File.chmod!(stub, 0o700)

    opts =
      ctx.opts ++
        [
          worker: start_supervised!({FermixCore.Coding.Executor.WorkerManager, name: nil}),
          home: home,
          user: "owner",
          path: "/bin:/usr/bin",
          system_root: home,
          find_executable: fn name -> if name == "codex", do: stub end
        ] ++ CodexReaders.start!()

    # Another app-server reads a turn still running elsewhere as interrupted.
    turns = fn items ->
      turn = %{"id" => "turn-1", "status" => "interrupted", "items" => items}
      File.write!(Path.join(home, "turns.json"), Jason.encode!(%{"data" => [turn]}))
      File.write!(rollout, ~s({"type":"response_item"}\n), [:append])
    end

    task = %{agent: "codex", task_id: "t1", native_id: "thread-1", cwd: nil, source_path: rollout}
    {task, opts, turns}
  end

  defp asked,
    do: %{
      "type" => "userMessage",
      "id" => "u1",
      "content" => [%{"type" => "text", "text" => "Count"}]
    }

  defp helper(kind, at) do
    %{
      "type" => "subAgentActivity",
      "id" => "call_#{kind}",
      "kind" => kind,
      "agentThreadId" => "child-1",
      "agentPath" => "/root/count",
      "startedAtMs" => at
    }
  end

  defp tail(ctx) do
    [{pid, _}] =
      Registry.lookup(ctx.active, {:tail, "home", "lab", "main", "desk", "conn-1", "t1"})

    pid
  end

  # The tick's timer never fires in a test; deliver it by hand, then wait
  # for the tail to have handled it and the read it started, which hands
  # the tail its result before it ends.
  defp tick(tail) do
    {token, _timer} = :sys.get_state(tail).tick
    send(tail, {:tick, token})

    with {reader, _monitor, _kind} <- :sys.get_state(tail).reading do
      ref = Process.monitor(reader)
      assert_receive {:DOWN, ^ref, :process, ^reader, _}, 10_000
    end

    :sys.get_state(tail)
  end

  defp reply(text), do: %{type: "assistant", message: %{content: [%{type: "text", text: text}]}}

  defp row(uuid, body),
    do: Jason.encode!(Map.merge(body, %{sessionId: @id, uuid: uuid})) <> "\n"
end
