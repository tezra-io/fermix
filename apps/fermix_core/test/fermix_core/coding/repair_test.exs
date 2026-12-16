defmodule FermixCore.Coding.RepairTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Repair
  alias FermixCore.Coding.WorkerManager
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

  test "a rollout missing from the native index stays pending until the matching row is visible",
       ctx do
    assert {:ok, %{changed: 0, coverage: :incomplete}} = repair(ctx, [])

    assert {:ok, %{changed: 0, coverage: :incomplete}} =
             repair(ctx, [%{row(ctx) | "id" => @other}])

    assert {:ok, %{changed: 1}} = repair(ctx, [row(ctx)])

    assert {:ok, %{rows: [_]}} =
             MachineStore.operation({:catalog, {:list, ctx.source, %{}}}, server: ctx.store)
  end
end
