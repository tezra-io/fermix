# This file runs only inside the rollback target, which may predate Code, so it
# uses only what every floor-aware release has.
[_, "seed"] = System.argv()
alias Exqlite.Sqlite3
alias FermixCore.ComputerHistory.Spool
alias FermixCore.Harness.{Ledger, MachineStore}
alias FermixCore.Memory.Repo
alias FermixCore.Setup.SettingsRegistry
{:ok, _} = Application.ensure_all_started(:exqlite)
root = System.fetch_env!("FERMIX_HOME")

# The target's settings registry, for the candidate's settings step, beside the
# home: each file's tables with their keys, and the values each guard accepts,
# by table and key, with whether a value outside them stops the boot.
domain = fn
  {kind, values}, _domain when kind in [:exact, :folded] -> %{"values" => values}
  {:each, inner}, domain -> %{"each" => domain.(inner, domain)}
  _other, _domain -> %{}
end

guarded = fn guard ->
  refuses = tuple_size(guard) == 3 and elem(guard, 2) == :refuse

  for {key, accepted} <- elem(guard, 1),
      do: {key, Map.put(domain.(accepted, domain), "refuse", refuses)}
end

registry =
  Map.new(SettingsRegistry.files(), fn file ->
    tables =
      for {path, keys} <- SettingsRegistry.tables(file),
          into: %{},
          do: {Enum.join(path, "."), keys}

    guards =
      for {path, table_guards} <- SettingsRegistry.guards(file),
          into: %{},
          do: {Enum.join(path, "."), Map.new(Enum.flat_map(table_guards, guarded))}

    {file, %{"files" => tables, "guards" => guards}}
  end)

File.write!(Path.join(System.user_home!(), "target_registry.json"), Jason.encode!(registry))
file = MachineStore.path(root)
File.mkdir_p!(root)
File.mkdir!(Path.join(root, "checkout"))

File.write!(
  Path.join(root, "config.toml"),
  "[fermix_core.agent]\nname = \"Orchard\"\n[fermix_core.harness]\ndefault_vendor = \"claude\"\n"
)

File.write!(Path.join(root, "machine.toml"), "[fermix_core.harness]\napproved = false\n")
# Every engine that records keeps device/history.db beside the coding store.
{:ok, history} = Spool.open(Spool.path(root))
:ok = Sqlite3.close(history)
# The coding store runs under its own name, as at boot, where the ledger finds it.
{:ok, store} = MachineStore.start_link(path: file, open?: true)

try do
  {:ok, repo} =
    Repo.start_link(
      name: nil,
      enabled: true,
      history_server?: false,
      history_recorder?: false,
      database_path: Path.join(root, "memory.db")
    )

  try do
    attrs = %{
      id: "existing",
      vendor: "claude",
      rail: "local",
      status: "starting",
      cwd: root,
      worktree_root: root,
      lock_roots: [root],
      artifacts_dir: root,
      origin_kind: "chat",
      origin_session_id: "old-chat",
      delivery_mode: "reply"
    }

    :ok =
      MachineStore.put_mark("claude", %{run_id: "existing", marked_at: ~U[2026-01-01 00:00:00Z]},
        server: store
      )

    {:ok, _} = Ledger.admit(attrs, server: repo)
    {:ok, _} = Ledger.record_session("existing", "old-native", server: repo)
    {:ok, _} = Ledger.terminalize("existing", "completed", %{}, server: repo)
    IO.puts("baseline-ready #{FermixCore.BuildInfo.identity().source_commit}")
  after
    GenServer.stop(repo)
  end
after
  GenServer.stop(store)
end
