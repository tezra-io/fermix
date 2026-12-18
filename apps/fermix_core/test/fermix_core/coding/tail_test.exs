defmodule FermixCore.Coding.TailTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.History
  alias FermixCore.Coding.Tail
  alias FermixTestSupport.SafeRm

  @id "70000000-0000-4000-8000-0000000000a1"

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
    assert :ok = Tail.open(ctx.scope, ctx.task, ctx.opts)
    tail = tail(ctx)
    assert {:ok, %{items: [], seq: 0, resync: false}} = Tail.view(ctx.scope, "t1", 0)

    File.write!(ctx.path, row("a1", reply("Done")), [:append])
    tick(tail)
    assert_receive {:coding_progress, "lab", "t1", 1}

    assert {:ok, %{items: [item], seq: 1, resync: false, turn_id: nil}} =
             Tail.view(ctx.scope, "t1", 0)

    assert %{"kind" => "reply", "text" => "Done", "item_id" => id, "turn_ref" => turn} = item
    assert {:ok, %{items: page}} = History.page(ctx.task, :desktop, %{}, ctx.opts)
    assert %{item_id: ^id, turn_ref: ^turn} = Enum.find(page, &(&1[:text] == "Done"))
    assert {:ok, %{items: [], resync: false}} = Tail.view(ctx.scope, "t1", 1)

    tick(tail)
    refute_received {:coding_progress, _, _, _}
    assert :ok = Tail.open(ctx.scope, ctx.task, ctx.opts)
    assert tail(ctx) == tail
  end

  test "while Fermix runs a turn the tail waits, then starts again after the turn's lines", ctx do
    assert :ok = Tail.open(ctx.scope, ctx.task, ctx.opts)
    tail = tail(ctx)
    File.write!(ctx.path, row("a1", reply("Before")), [:append])
    tick(tail)
    assert_receive {:coding_progress, "lab", "t1", 1}

    turn = start_supervised!(Supervisor.child_spec({Agent, fn -> :ok end}, id: :turn))
    key = {"home", "lab", "main", "t1"}
    Agent.get(turn, fn _ -> Registry.register(ctx.active, key, nil) end)
    File.write!(ctx.path, row("a2", reply("Fermix's own turn")), [:append])
    tick(tail)
    refute_received {:coding_progress, _, _, _}

    Agent.get(turn, fn _ -> Registry.unregister(ctx.active, key) end)
    tick(tail)
    assert {:ok, %{items: [], seq: 1, resync: true}} = Tail.view(ctx.scope, "t1", 0)
    assert {:ok, %{items: [], resync: false}} = Tail.view(ctx.scope, "t1", 1)

    File.write!(ctx.path, row("a3", reply("After")), [:append])
    tick(tail)
    assert_receive {:coding_progress, "lab", "t1", 2}
    assert {:ok, %{items: [%{"text" => "After"}], seq: 2}} = Tail.view(ctx.scope, "t1", 1)
  end

  test "Close or ten minutes without a read end the tail, and its view is then empty", ctx do
    assert :ok = Tail.open(ctx.scope, ctx.task, ctx.opts)
    tail = tail(ctx)
    ref = Process.monitor(tail)
    Agent.update(ctx.clock, fn _ -> 599_000 end)
    :ok = Tail.renew(ctx.scope, "t1")
    :sys.get_state(tail)
    Agent.update(ctx.clock, fn _ -> 1_000_000 end)
    tick(tail)
    assert Process.alive?(tail)
    Agent.update(ctx.clock, fn _ -> 1_200_000 end)
    send(tail, {:tick, elem(:sys.get_state(tail).tick, 0)})
    assert_receive {:DOWN, ^ref, :process, ^tail, :normal}
    assert {:ok, %{items: [], seq: 0, resync: true}} = Tail.view(ctx.scope, "t1", 3)

    assert :ok = Tail.open(ctx.scope, ctx.task, ctx.opts)
    again = tail(ctx)
    ref = Process.monitor(again)
    :ok = Tail.close(ctx.scope, "t1")
    assert_receive {:DOWN, ^ref, :process, ^again, :normal}
  end

  test "a session with no transcript to read has no tail", ctx do
    missing = %{ctx.task | source_path: Path.join(Path.dirname(ctx.path), "other.jsonl")}
    assert {:error, :history_unavailable} = Tail.open(ctx.scope, missing, ctx.opts)
    assert {:error, :unsupported} = Tail.open(ctx.scope, %{ctx.task | agent: "codex"}, ctx.opts)
    assert Registry.select(ctx.active, [{{:"$1", :_, :_}, [], [:"$1"]}]) == []
  end

  defp tail(ctx) do
    [{pid, _}] = Registry.lookup(ctx.active, {:tail, "home", "lab", "main", "desk", "t1"})
    pid
  end

  # The tick's timer never fires in a test; deliver it by hand, then wait
  # for the tail to have handled it.
  defp tick(tail) do
    {token, _timer} = :sys.get_state(tail).tick
    send(tail, {:tick, token})
    :sys.get_state(tail)
  end

  defp reply(text), do: %{type: "assistant", message: %{content: [%{type: "text", text: text}]}}

  defp row(uuid, body),
    do: Jason.encode!(Map.merge(body, %{sessionId: @id, uuid: uuid})) <> "\n"
end
