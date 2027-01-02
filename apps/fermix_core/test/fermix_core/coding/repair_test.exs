defmodule FermixCore.Coding.RepairTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.CodexSource
  alias FermixCore.Coding.Executor.Provider
  alias FermixCore.Coding.Executor.Repair
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  @id "11111111-1234-4789-b010-111111111111"
  @other "22222222-1234-4789-b010-222222222222"

  setup do
    tmp = SafeRm.make_tmp_dir!("codex-repair")
    on_exit(fn -> SafeRm.rm_rf!(tmp) end)
    {:ok, root} = PathPolicy.resolve_links(tmp)
    store = CodingStore.start!()
    worker = start_supervised!({WorkerManager, name: nil})
    profile = Path.join(root, ".codex")
    project = Path.join(root, "checkout")
    File.mkdir_p!(Path.join(project, ".git"))
    folder = Path.join(profile, "sessions/2026/01/31")
    File.mkdir_p!(folder)
    path = Path.join(folder, "rollout-2026-01-31T11-20-30-#{@id}.jsonl")
    File.write!(path, "{}\n")

    source = %{
      vendor: "codex",
      owner: "main",
      home: "owner",
      executor_id: "vm",
      account_id: "account",
      generation: "grant",
      dir: profile
    }

    assert {:ok, :active} = MachineStore.operation({:catalog, {:activate, source}}, server: store)

    opts = [
      worker: worker,
      find_executable: fn "codex" -> Path.join(root, "codex") end,
      home: Path.join(root, "private"),
      os_home: root,
      protected: [],
      user: "fixture",
      path: "/bin:/usr/bin",
      codex_home: profile
    ]

    File.mkdir!(opts[:home])
    stub(root)
    %{store: store, source: source, rollout: path, opts: opts, project: project}
  end

  defp stub(root) do
    exe = Path.join(root, "codex")

    File.write!(exe, ~S"""
    #!/bin/sh
    set -eu
    IFS= read -r init
    echo '{"id":1,"result":{"userAgent":"fixture"}}'
    IFS= read -r initialized
    for n in 1 2 3 4 5; do
      IFS= read -r req
      printf '%s\n' "$req" >> "$CODEX_HOME/requests"
      id=$(printf '%s\n' "$req" | sed -E 's/^.*"id":([0-9]+).*$/\1/')
      if [ -f "$CODEX_HOME/grow" ]; then printf '{}\n' >> "$(cat "$CODEX_HOME/grow")"; fi
      printf '{"id":%s,"result":%s}\n' "$id" "$(cat "$CODEX_HOME/reply")"
    done
    """)

    File.chmod!(exe, 0o700)
  end

  defp repair(ctx, data) do
    File.write!(Path.join(ctx.source.dir, "reply"), Jason.encode!(%{data: data}))
    Repair.run(ctx.source, ctx.store, ctx.opts, MapSet.new([ctx.rollout]), nil)
  end

  defp row(ctx),
    do: %{
      "id" => @id,
      "path" => ctx.rollout,
      "cwd" => ctx.project,
      "updatedAt" => 77,
      "source" => "cli"
    }

  test "a late Codex observation keeps the verified turn id without copying the transcript",
       ctx do
    # thread/list normally returns no turns. Only the end of the rollout is needed.
    earlier = %{type: "event_msg", payload: %{type: "task_started", turn_id: "previous"}}

    large = %{
      type: "response_item",
      payload: %{text: String.duplicate("nonexported-content", 45_000)}
    }

    final = %{
      type: "event_msg",
      payload: %{
        type: "task_complete",
        turn_id: "named-turn",
        completed_at: 123,
        error: %{message: "private details"}
      }
    }

    File.write!(ctx.rollout, Enum.map([earlier, large, final], &[Jason.encode!(&1), "\n"]))

    page = fn item ->
      result = %{"data" => [item]}

      assert {:ok, [seen], _} =
               CodexSource.page(ctx.source, CodexSource.params(nil), result, ctx.opts)

      seen
    end

    assert %{native_turn: "named-turn", holder: "unknown"} = item = page.(row(ctx))
    refute Jason.encode!(item) =~ "private details"
    refute Jason.encode!(item) =~ "nonexported-content"
    assert %{native_turn: nil} = page.(%{row(ctx) | "id" => @other})
    File.write!(ctx.rollout, ~s({"type":"event_msg","payload":), [:append])
    assert %{native_turn: nil} = page.(row(ctx))
  end

  # Whether a thread can be resumed is what the native resume answers. An
  # answer about one session, kept, would stand for every other in its folder.
  test "the settings probe asks Codex of the folder alone, never of a session", ctx do
    task = %{agent: "codex", native_id: @id, cwd: ctx.project, cli_version: "0.177.4"}
    said = %{config: %{}, requirements: %{}, data: [], thread: nil}
    File.write!(Path.join(ctx.source.dir, "reply"), Jason.encode!(said))
    assert {:ok, %{models: []}} = Provider.inspect_agent(task, ctx.opts)
    requests = File.stream!(Path.join(ctx.source.dir, "requests")) |> Enum.map(&Jason.decode!/1)

    assert Enum.map(requests, & &1["method"]) ==
             ~w(config/read configRequirements/read model/list collaborationMode/list skills/list)

    refute Jason.encode!(requests) =~ @id
  end

  test "one changed file uses one ID-filtered native lookup and leaves the backfill cursor alone",
       ctx do
    op = fn cmd -> MachineStore.operation({:catalog, cmd}, server: ctx.store) end
    pos = %{"cursor" => "page_24", "archived" => false}
    assert {:ok, 0} = op.({:page, ctx.source, [], pos, :indexing})
    assert {:ok, %{changed: 1, reads: 1}} = repair(ctx, [row(ctx)])
    assert {:ok, %{cursor: ^pos, coverage: "indexing"}} = op.({:progress, ctx.source})
    assert {:ok, %{changed: 0, reads: 0}} = repair(ctx, [])
    [req] = File.stream!(Path.join(ctx.source.dir, "requests")) |> Enum.map(&Jason.decode!/1)
    assert req["method"] == "thread/list"
    assert req["params"]["includedThreadIds"] == [@id]
    assert req["params"]["currentAccountOnly"] and req["params"]["archived"] == false
    assert req["params"]["cursor"] == nil
  end

  # Codex moves an archived session's rollout to another folder: the old path
  # is gone and the session is not.
  test "a rollout Codex archived is no deleted session, and one that is gone is", ctx do
    assert {:ok, %{changed: 1, deleted: false}} = repair(ctx, [row(ctx)])
    archive = Path.join(ctx.source.dir, "archived_sessions")
    File.mkdir!(archive)
    moved = Path.join(archive, Path.basename(ctx.rollout))
    File.rename!(ctx.rollout, moved)

    File.write!(
      Path.join(ctx.source.dir, "reply"),
      Jason.encode!(%{data: [%{row(ctx) | "path" => moved}]})
    )

    look = &Repair.run(ctx.source, ctx.store, ctx.opts, &1, nil)
    assert {:ok, %{reads: 1, deleted: false}} = look.(MapSet.new([ctx.rollout, moved]))
    SafeRm.rm!(moved)
    assert {:ok, %{changed: 0, reads: 0, deleted: true}} = look.(MapSet.new([moved]))
    assert {:ok, %{changed: 0, reads: 0, deleted: true}} = look.(:repair)
  end

  # Taking a thread back to an earlier message ends its rollout: Codex goes on in a second
  # one, named for the thread and for that part of it, and never writes the first again.
  test "a thread that goes on in a second rollout is read from that one", ctx do
    assert {:ok, %{changed: 1}} = repair(ctx, [row(ctx)])
    later = later(ctx)
    answer(ctx, [%{row(ctx) | "path" => later, "updatedAt" => 99}])
    look = &Repair.run(ctx.source, ctx.store, ctx.opts, &1, nil)

    assert {:ok, %{changed: 1, reads: 1}} = look.(MapSet.new([later]))
    assert %{@id => %{path: ^later}} = rollouts(ctx)
    assert %{native_turn: "second-turn", source_path: ^later} = listed(ctx, later)
    assert {:ok, %{changed: 0, reads: 0}} = look.(:repair)
  end

  test "a rollout its thread went on from is looked up once, and never again", ctx do
    later = later(ctx)
    answer(ctx, [%{row(ctx) | "path" => later}])
    look = &Repair.run(ctx.source, ctx.store, ctx.opts, &1, nil)

    assert {:ok, %{changed: 1, reads: 1}} = look.(MapSet.new([ctx.rollout]))
    assert %{@id => %{path: ^later}} = rollouts(ctx)
    assert {:ok, %{changed: 0, reads: 0}} = look.(:repair)
    assert [_] = requests(ctx)
  end

  test "both rollouts of a thread found at once register the newer one", ctx do
    later = later(ctx)
    answer(ctx, [%{row(ctx) | "path" => later}])
    look = &Repair.run(ctx.source, ctx.store, ctx.opts, &1, nil)

    assert {:ok, %{changed: 1, reads: 2}} = look.(:repair)
    assert %{@id => %{path: ^later}} = rollouts(ctx)
    assert {:ok, %{changed: 0, reads: 0}} = look.(:repair)
    assert [%{"params" => %{"includedThreadIds" => [@id]}}] = requests(ctx)
  end

  test "a second rollout Codex does not name yet stays pending", ctx do
    later = later(ctx)
    look = &Repair.run(ctx.source, ctx.store, ctx.opts, &1, nil)
    answer(ctx, [row(ctx)])
    assert {:ok, %{changed: 0, reads: 1}} = look.(MapSet.new([later]))
    answer(ctx, [%{row(ctx) | "path" => later}])
    assert {:ok, %{changed: 1, reads: 1}} = look.(MapSet.new([later]))
    assert %{@id => %{path: ^later}} = rollouts(ctx)
  end

  defp later(ctx) do
    folder = Path.join(ctx.source.dir, "sessions/2026/02/01")
    File.mkdir_p!(folder)
    path = Path.join(folder, "rollout-2026-02-01T09-10-11-#{@id}_#{@other}.jsonl")
    begun = %{type: "event_msg", payload: %{type: "task_started", turn_id: "second-turn"}}
    File.write!(path, Jason.encode!(begun) <> "\n")
    path
  end

  defp answer(ctx, data),
    do: File.write!(Path.join(ctx.source.dir, "reply"), Jason.encode!(%{data: data}))

  defp requests(ctx) do
    Path.join(ctx.source.dir, "requests")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp rollouts(ctx) do
    {:ok, paths} =
      MachineStore.operation({:catalog, {:rollouts, ctx.source, [@id]}}, server: ctx.store)

    paths
  end

  defp listed(ctx, path) do
    reply = %{"data" => [%{row(ctx) | "path" => path}]}
    {:ok, [seen], _} = CodexSource.page(ctx.source, CodexSource.params(nil), reply, ctx.opts)
    seen
  end

  test "a rollout Codex keeps writing while it is looked up registers at once", ctx do
    File.write!(Path.join(ctx.source.dir, "grow"), ctx.rollout)
    assert {:ok, %{changed: 1, reads: 1}} = repair(ctx, [row(ctx)])

    assert [_] =
             File.read!(Path.join(ctx.source.dir, "requests")) |> String.split("\n", trim: true)
  end

  test "a rollout missing from the native index stays pending, never failing the agent",
       ctx do
    assert {:ok, %{changed: 0} = missing} = repair(ctx, [])
    refute Map.has_key?(missing, :coverage)
    assert {:ok, %{changed: 0}} = repair(ctx, [%{row(ctx) | "id" => @other}])

    assert {:ok, %{coverage: [%{state: "indexing"}]}} =
             MachineStore.operation({:catalog, {:list, ctx.source, %{}}}, server: ctx.store)

    assert {:ok, %{changed: 1}} = repair(ctx, [row(ctx)])

    assert {:ok, %{rows: [_]}} =
             MachineStore.operation({:catalog, {:list, ctx.source, %{}}}, server: ctx.store)
  end
end
