# This file runs only inside the rollback target, which may predate Code, so it
# uses only what every floor-aware release has.
[_, "seed"] = System.argv()
alias Exqlite.Sqlite3
alias FermixCore.ComputerHistory.Spool
alias FermixCore.Harness.{Ledger, MachineStore}
alias FermixCore.Memory.Repo
{:ok, _} = Application.ensure_all_started(:exqlite)
root = System.fetch_env!("FERMIX_HOME")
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
