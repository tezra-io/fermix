defmodule Fermix.CodingRollback do
  @moduledoc """
  The candidate's half of the packaged rollback rehearsal, run inside an
  isolated release eval; the target's half is `coding_target.exs`.
  """
  alias Exqlite.Sqlite3
  alias FermixCore.Coding.{Home.Cutover, Home.Sync, Protocol}
  alias FermixCore.ComputerHistory.Spool
  alias FermixCore.Harness.{Config, Ledger, MachineStore, VendorConfig}
  alias FermixCore.Memory.Repo
  alias FermixCore.Setup.ConfigStore

  @spec main(String.t()) :: :ok
  def main(stage) when stage in ~w(upgrade forward) do
    {:ok, _} = Application.ensure_all_started(:exqlite)
    home = System.fetch_env!("FERMIX_HOME")
    settings(home, stage)
    {:ok, history} = Spool.open(Spool.path(home))
    :ok = Sqlite3.close(history)

    {:ok, store} =
      MachineStore.start_link(
        name: nil,
        path: MachineStore.path(home),
        open?: true,
        recover: true
      )

    try do
      run_home(stage, store, home)
    after
      GenServer.stop(store)
    end
  end

  defp run_home(stage, store, home) do
    {:ok, repo} =
      Repo.start_link(
        name: nil,
        enabled: true,
        history_server?: false,
        history_recorder?: false,
        coding_store: store,
        database_path: Path.join(home, "memory.db")
      )

    try do
      check(stage, repo, store, Path.join(home, "checkout"))
    after
      GenServer.stop(repo)
    end
  end

  defp settings(home, "upgrade") do
    {:ok, config} = ConfigStore.load_runtime_config(resolve_secrets: false)
    false = config.fermix_core[:harness][:approved]

    File.write!(
      Path.join(home, "machine.toml"),
      "code_briefs = true\n\n[fermix_core.computer]\ncoding = true\n",
      [:append]
    )

    settings(home, "roundtrip")
  end

  # The candidate's own settings, which the target may not know, survived the
  # target's save, beside the setting it saved.
  defp settings(_, stage) do
    {:ok, config} = ConfigStore.load_runtime_config(resolve_secrets: false)
    false = config.fermix_core[:harness][:approved]
    true = config.fermix_core[:harness][:code_briefs]
    true = config.fermix_core[:computer][:coding]
    if stage == "forward", do: true = config.fermix_core[:agent][:name] == "Garden"
  end

  defp check(stage, repo, store, root) do
    {:ok, %{home: h} = base} = Cutover.ensure(server: repo, epoch: 1)

    scope =
      Map.merge(base, %{
        device: "phone",
        owner: "main",
        actor: "phone",
        generation: "phone",
        binding_revision: 1,
        epoch: 1,
        client: :phone,
        pairing: "authorized"
      })

    {:ok, %{"claude" => %{run_id: "existing"}}} = MachineStore.marks(server: store)
    {:ok, %{status: "completed"}} = Ledger.get("existing", server: repo)
    turn = claim(h, root)
    if stage == "upgrade", do: write(scope, turn, repo)
    true = Protocol.available?()
    verify_switch()
    {:ok, 0} = machine(store, {:turn, :recover})
    {:ok, 0} = Sync.flush(base, server: repo)
    {:ok, true} = Repo.coding({:device, scope}, server: repo)

    {:ok, [%{kind: "completed", read_revision: 0, notice_id: id}]} =
      Repo.coding({:inbox, scope, 0, 50}, server: repo)

    {:ok, {:duplicate, %{turn_id: "turn", thread_id: "thread"}}} =
      machine(store, {:turn, {:begin, turn}})

    {:ok, %{status: "completed", native_id: "native"}} =
      machine(store, {:catalog, {:open, scope, "task"}})

    verify_guards(store, root, turn)
    verify_message(stage, repo)
    switch_after_verification(stage)

    IO.puts(
      "verified-#{stage} #{FermixCore.BuildInfo.identity().source_commit} #{scope.executor_id} #{id}"
    )
  end

  defp verify_guards(store, root, turn) do
    {:ok, [%{"operation" => "turn", "state" => "pending", "baseline" => %{}}]} =
      machine(store, {:config_review, {:pending, root}})

    {:error, :vendor_config_changed} =
      machine(store, {:reserve, %{turn | holder: "guard", request_id: "guard", digest: "guard"}})

    {:error, {:workspace_locked, _}} =
      machine(
        store,
        {:reserve,
         %{
           turn
           | holder: "conflict",
             roots: [root <> "-fenced"],
             request_id: "other",
             digest: "different"
         }}
      )
  end

  # What the target wrote while it held the home comes back here.
  defp verify_message(stage, repo) do
    selector = %{
      agent_id: "main",
      channel: "rehearsal",
      chat_id: "rollback",
      thread_scope: "main"
    }

    {:ok, rows} = Repo.get_messages(selector, server: repo)
    written = if stage == "forward", do: ["Saved by the rollback target"], else: []
    ^written = Enum.map(rows, & &1.content)
  end

  defp verify_switch do
    {:ok, config} = ConfigStore.load_runtime_config(resolve_secrets: false)
    true = Config.enabled?(config.fermix_core[:harness])
  end

  # A drained host is taken out of service before changing the writer; the
  # target restores the operator setting once it has started cleanly.
  defp switch_after_verification("forward"), do: :ok

  defp switch_after_verification("upgrade") do
    {:ok, config} = ConfigStore.load_runtime_config(resolve_secrets: false)
    :ok = ConfigStore.save_snapshot(put_in(config, [:fermix_core, :harness, :enabled], false))
  end

  defp write(s, c, repo) do
    store = s.store
    source = Map.merge(s, %{vendor: c.agent, account_id: "account", generation: "profile"})
    {:ok, :active} = machine(store, {:catalog, {:activate, source}})
    folder = %{folder_id: "folder", project_id: "project", cwd: c.cwd}
    {:ok, [_]} = machine(store, {:catalog, {:folders, source, [folder]}})
    {:ok, :approved} = machine(store, {:catalog, {:grant, source, "folder", 1}})
    {:ok, :pending} = Repo.coding({:begin_continue, s, "fixture"}, server: repo)
    {:ok, :granted} = Repo.coding({:grant_device, s, "fixture"}, server: repo)
    {:ok, {:new, r}} = machine(store, {:turn, {:begin, c}})
    {:ok, :dispatching} = machine(store, {:dispatch, "thread", "lease", "worker", 12_345})

    {:ok, :running} =
      machine(store, {:turn, {:transition, r, {:bound, "native", "model", "openai", %{}}}})

    {:ok, :reaped} = machine(store, {:reaped, "thread", "lease", "worker", 12_345})
    File.write!(Path.join(c.cwd, ".mcp.json"), ~s({"mcpServers":{}}))
    after_config = VendorConfig.fingerprint(c.roots, c.cwd)
    finished = Map.put(r, :after_config, after_config)
    {:ok, _} = machine(store, {:turn, {:settle, finished, "completed", :release}})
    {:ok, 1} = Sync.flush(s, server: repo)
    File.mkdir!(c.cwd <> "-fenced")

    # An uncertain writer, fenced the way the product fences one: a preset that
    # ends while its group is still recorded. The group is this stage's own,
    # which it shares with the rehearsal's driver for every stage, so the
    # forward stage's boot fence check finds it present and its folder stays
    # locked across the rollback; a group that is gone would free it there.
    preset = %{
      holder: "unconfirmed",
      generation: "orphan",
      source: :one_shot,
      action: "preset",
      actor: c.actor,
      home: c.home,
      roots: [c.cwd <> "-fenced"],
      request_id: "uncertain",
      digest: "unconfirmed",
      expected_rev: 0,
      limit: 1
    }

    {:ok, {:new, _}} = machine(store, {:reserve, preset})

    {:ok, :dispatching} =
      machine(store, {:dispatch, "unconfirmed", "orphan", "worker", own_group()})

    {:ok, :fenced} = machine(store, {:finish_preset, "unconfirmed", "orphan"})
  end

  defp own_group do
    {pgid, 0} = System.cmd("ps", ["-o", "pgid=", "-p", System.pid()])
    pgid |> String.trim() |> String.to_integer()
  end

  defp claim(home, root) do
    %{
      actor: "phone",
      home: home,
      owner: "main",
      source: :code,
      roots: [root],
      cwd: root,
      folder_revision: 2,
      vendor_config: %{root => %{}},
      profile: "profile",
      holder: "thread",
      generation: "lease",
      request_id: "send",
      action: "start",
      digest: Protocol.digest(%{text: "temporary"}),
      limit: 1,
      expected_rev: 0,
      task_id: "task",
      turn_id: "turn",
      agent: "codex",
      account_id: "account",
      project_id: "project",
      folder_id: "folder",
      title: "Disposable"
    }
  end

  defp machine(store, op), do: MachineStore.operation(op, server: store)
end

[_, stage] = System.argv()
:ok = Fermix.CodingRollback.main(stage)
