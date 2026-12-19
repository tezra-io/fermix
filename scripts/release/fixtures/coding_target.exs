# This file runs only inside the rollback target, which may predate Code, so it
# uses only what every floor-aware release has.
[_, "rollback"] = System.argv()
alias Exqlite.Sqlite3
alias FermixCore.Harness.{Config, MachineStore}
alias FermixCore.Memory.Repo
alias FermixCore.Setup.ConfigStore
{:ok, _} = Application.ensure_all_started(:exqlite)
home = System.fetch_env!("FERMIX_HOME")

# A settings file the candidate stamped with a newer generation loads here, and
# the candidate drained and paused coding before handing the home back.
{:ok, config} = ConfigStore.load_runtime_config(resolve_secrets: false)
false = Config.enabled?(config.fermix_core[:harness])

# The target reads the coding store or refuses it by name; either way the
# rehearsal holds every coding record, and the floor, to what the candidate left.
case MachineStore.open(MachineStore.path(home)) do
  {:ok, conn} -> :ok = Sqlite3.close(conn)
  {:error, {:store_too_new, "coding.db", floor}} when floor > 0 -> :ok
end

{:ok, repo} =
  Repo.start_link(
    name: nil,
    enabled: true,
    history_server?: false,
    history_recorder?: false,
    database_path: Path.join(home, "memory.db")
  )

:ok = GenServer.stop(repo)

# A setting saved here, with coding restored once the target has started
# cleanly (docs/RELEASING.md, Before a planned rollback); what the candidate
# wrote that this target does not know stays in the files.
restored =
  config
  |> put_in([:fermix_core, :agent, :name], "Garden")
  |> put_in([:fermix_core, :harness, :enabled], true)

:ok = ConfigStore.save_snapshot(restored)
IO.puts("verified-rollback #{FermixCore.BuildInfo.identity().source_commit}")
