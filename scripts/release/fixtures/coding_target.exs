# This file runs only inside the rollback target, which may predate Code, so it
# uses only what every floor-aware release has (docs/RELEASING.md, First
# floor-aware release, names what that is).
defmodule Fermix.CodingTarget do
  @moduledoc """
  The rollback target's half of the packaged rollback rehearsal; the
  candidate's half is `coding_rollback.exs`.

  Each store's floors are read here with plain SQL, never through the target's
  own store code, and the target must open the store exactly when it knows
  every floor, and otherwise refuse it by the lowest floor it does not know.
  memory.db comes first: a target that refuses it does not start, so it opens
  no other store, writes nothing and saves nothing. While it cannot read the
  coding ledger it must refuse a one-shot run: on this computer because its
  coding store is refused, and on a computer whose coding store it can open
  because memory.db holds Code's ledger fence. Then it writes a message the
  candidate reads back, and saves a setting.
  """
  alias Exqlite.Sqlite3
  alias FermixCore.ComputerHistory.Spool
  alias FermixCore.Harness.{Config, Ledger, MachineStore}
  alias FermixCore.Memory.Repo
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.StoreFloor

  # Code's ledger move: one-shot runs live in coding.db from this migration on,
  # and memory.db keeps a frozen copy under its ledger fence.
  @ledger_move 2

  @spec main :: :ok
  def main do
    {:ok, _} = Application.ensure_all_started(:exqlite)
    home = System.fetch_env!("FERMIX_HOME")

    # A settings file the candidate stamped with a newer generation loads here,
    # and the candidate drained and paused coding before handing the home back.
    {:ok, config} = ConfigStore.load_runtime_config(resolve_secrets: false)
    false = Config.enabled?(config.fermix_core[:harness])

    case memory(Path.join(home, "memory.db"), known(Repo, "memory.db")) do
      {:opened, repo} -> started(home, repo, config)
      {:refused, floor} -> report([{"memory.db", {:refused, floor}}], refusal("memory.db", floor))
    end
  end

  defp started(home, repo, config) do
    coding_known = known(MachineStore.Sql, "coding.db")

    try do
      history =
        by_floors("history.db", Spool.path(home), known(Spool, "history.db"), &Spool.open/1)

      coding = by_floors("coding.db", MachineStore.path(home), coding_known, &MachineStore.open/1)
      one_shot = one_shot(home, repo, coding, @ledger_move in coding_known)
      write_message(repo)
      save(config)
      stores = [{"memory.db", :opened}, {"coding.db", coding}, {"history.db", history}]
      report(stores, one_shot)
    after
      :ok = GenServer.stop(repo)
    end
  end

  # The receipt: this build and what it did with each store. The refusal this
  # target logs follows in its own words, so the rehearsal can tell it from an
  # error nobody expected.
  defp report(stores, refusal) do
    said = Enum.map_join(stores, " ", fn {store, outcome} -> "#{store}=#{outcome(outcome)}" end)
    IO.puts("verified-rollback #{FermixCore.BuildInfo.identity().source_commit} #{said}")
    if refusal, do: IO.puts("rollback-refusal #{refusal}")
    :ok
  end

  # The migrations this target knows for a store. One that declares none
  # predates the store's floors and cannot be a rollback target.
  defp known(module, store) do
    Code.ensure_loaded!(module)

    unless function_exported?(module, :migration_floors, 0) do
      raise "the rollback target declares no #{store} migrations " <>
              "(#{inspect(module)}.migration_floors/0): it predates #{store}'s floors " <>
              "and cannot be a rollback target (docs/RELEASING.md, First floor-aware release)"
    end

    module.migration_floors() |> Map.keys()
  end

  # The store opens when this target knows every floor in it, and is refused by
  # the lowest floor it does not know, with nothing in it changed.
  defp by_floors(name, file, known, open) do
    case {floors(file) -- known, open.(file)} do
      {[], {:ok, conn}} ->
        :ok = Sqlite3.close(conn)
        :opened

      {[lowest | _], {:error, {:store_too_new, ^name, floor}}} when floor == lowest ->
        {:refused, lowest}

      {[], answer} ->
        raise "the rollback target knows every floor in #{name} and answered #{inspect(answer)}"

      {[lowest | _], answer} ->
        raise "the rollback target answered #{inspect(answer)} for #{name}, which holds " <>
                "floor #{lowest}, a migration it does not know: it must refuse the store by it"
    end
  end

  # memory.db opens when this target knows every floor in it. Otherwise its
  # Repo stops in init and the target does not start, as at boot; the stop
  # would end this process with it, so the refusal is taken here as its answer.
  defp memory(file, known) do
    case floors(file) -- known do
      [] ->
        {:ok, repo} = repo(file)
        {:opened, repo}

      [lowest | _] ->
        Process.flag(:trap_exit, true)
        refused_memory(repo(file), lowest)
    end
  end

  defp refused_memory({:error, {:store_too_new, "memory.db", floor}}, lowest)
       when floor == lowest,
       do: {:refused, lowest}

  defp refused_memory(answer, lowest) do
    raise "the rollback target answered #{inspect(answer)} for memory.db, which holds floor " <>
            "#{lowest}, a migration it does not know: it must refuse the store by it"
  end

  defp floors(file) do
    {:ok, conn} = Sqlite3.open(file, mode: :readonly)

    try do
      {:ok, statement} = Sqlite3.prepare(conn, "SELECT floor FROM store_floor ORDER BY floor")
      {:ok, rows} = Sqlite3.fetch_all(conn, statement)
      :ok = Sqlite3.release(conn, statement)
      List.flatten(rows)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  defp repo(file) do
    Repo.start_link(
      name: nil,
      enabled: true,
      history_server?: false,
      history_recorder?: false,
      database_path: file
    )
  end

  # A target that opens this computer's coding store runs from the ledger in
  # it; one that refuses it must refuse every one-shot run here, and, if it
  # predates the ledger move, on a computer whose coding store it can open too.
  defp one_shot(_home, _repo, :opened, _moved?), do: nil

  defp one_shot(home, repo, {:refused, floor}, knows_ledger_move?) do
    refusal = {:store_too_new, "coding.db", floor}

    case admit(MachineStore.path(home), home, repo) do
      {:error, {:store_unavailable, ^refusal}} ->
        :ok

      answer ->
        raise "the rollback target refused coding.db and answered a one-shot run #{said(answer)}"
    end

    unless knows_ledger_move?, do: fenced(admit(elsewhere(home), home, repo))
    refusal("coding.db", floor)
  end

  defp refusal(store, floor), do: StoreFloor.sentence({:store_too_new, store, floor})

  defp fenced({:error, :machine_ledger_required}), do: :ok

  defp fenced(answer) do
    raise "the rollback target answered a one-shot run #{said(answer)} on a computer whose " <>
            "coding.db it opened, while memory.db holds Code's ledger fence"
  end

  defp said({:ok, %{id: id}}), do: "by admitting it as #{id}"
  defp said(answer), do: inspect(answer)

  # The coding store runs under its own name, as at boot, where the harness
  # and the ledger find it.
  defp admit(file, home, repo) do
    {:ok, store} = MachineStore.start_link(path: file, open?: true)
    checkout = Path.join(home, "checkout")

    attrs = %{
      id: "after-rollback",
      vendor: "claude",
      rail: "local",
      status: "starting",
      cwd: checkout,
      worktree_root: checkout,
      lock_roots: [checkout],
      artifacts_dir: checkout,
      origin_kind: "chat",
      origin_session_id: "old-chat",
      delivery_mode: "reply"
    }

    try do
      Ledger.admit(attrs, server: repo)
    after
      :ok = GenServer.stop(store)
    end
  end

  # Another computer's coding store, made fresh beside this home: the home
  # arrived there without the one Code moved the ledger into.
  defp elsewhere(home), do: Path.join([Path.dirname(home), "elsewhere", "device", "coding.db"])

  defp write_message(repo) do
    {:ok, _} =
      Repo.insert_message(
        %{
          agent_id: "main",
          owner_id: "main",
          channel: "rehearsal",
          chat_id: "rollback",
          thread_scope: "main",
          sender: "target",
          role: "assistant",
          kind: "text",
          content: "Saved by the rollback target",
          created_at: ~U[2026-03-14 09:26:53Z]
        },
        server: repo
      )
  end

  # A setting saved here, with coding restored once the target has started
  # cleanly (docs/RELEASING.md, Before a planned rollback); what the candidate
  # wrote that this target does not know stays in the files.
  defp save(config) do
    restored =
      config
      |> put_in([:fermix_core, :agent, :name], "Garden")
      |> put_in([:fermix_core, :harness, :enabled], true)

    :ok = ConfigStore.save_snapshot(restored)
  end

  defp outcome(:opened), do: "opened"
  defp outcome({:refused, floor}), do: "refused:#{floor}"
end

[_, "rollback"] = System.argv()
:ok = Fermix.CodingTarget.main()
