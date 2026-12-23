# An opt-in owner fixture. The daemon is down. No CLI or model runs here.
defmodule SeedCodeBriefs do
  @moduledoc false
  alias FermixCore.BootProfile
  alias FermixCore.Coding.Home.Briefs
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Home.Epoch
  alias FermixCore.Memory.Config
  alias FermixCore.Memory.Repo
  alias FermixCore.Sandbox.PathPolicy
  alias FermixCore.Setup.ConfigStore

  @project "fixture-larkspur"
  @decision "Hold report exports for five days so the audit team can check the archive first."

  @spec main([]) :: :ok
  def main([]) do
    home = System.fetch_env!("FERMIX_HOME") |> Path.expand()
    marker = Path.join(home, "eval-fixtures/code-briefs.json")
    db = Path.join(home, "memory.db")
    machine = MachineStore.path(home)

    unless home == ConfigStore.fermix_home() and Path.expand(Config.database_path()) == db and
             String.contains?(String.downcase(Path.basename(home)), ["eval", "e2e"]) and
             Enum.all?([home, marker, db, machine], &(PathPolicy.resolve_links(&1) == {:ok, &1})) and
             Briefs.enabled?([]) and Jason.decode!(File.read!(marker)) == %{"requested" => true} do
      raise "seed a disposable home with --code-briefs before running this fixture"
    end

    :ok = BootProfile.remember(:source)
    {:ok, _} = Application.ensure_all_started(:exqlite)
    {:ok, _, epoch} = Epoch.initialise(home)
    {:ok, store} = MachineStore.start_link(name: nil, path: machine, open?: true)

    try do
      populate(home, db, store, epoch)
    after
      GenServer.stop(store)
    end

    File.write!(marker, Jason.encode!(%{ready: true}))
  end

  defp populate(home, db, store, epoch) do
    {:ok, repo} =
      Repo.start_link(
        name: nil,
        database_path: db,
        coding_store: store,
        history_server?: false,
        history_recorder?: false
      )

    try do
      identity = %{
        role: :primary,
        caller: :independent,
        client: :desktop,
        device: "eval-owner",
        owner: "main"
      }

      absent = fn vendor, _ -> %{vendor: vendor, state: :missing, ready: false} end

      opts = [
        repo: repo,
        epoch: epoch,
        computer_name: "Fixture",
        always_on?: false,
        computers: fn -> {:ok, []} end,
        passive: absent
      ]

      {:ok, scope, _} = Service.open(identity, opts)
      {:ok, :pending} = Repo.coding({:begin_continue, scope, scope.window}, server: repo)
      {:ok, :granted} = Repo.coding({:grant_device, scope, scope.window}, server: repo)
      project(scope, home)
    after
      GenServer.stop(repo)
    end
  end

  # This invented account and directory exist only as inventory metadata.
  # The grant cannot open any real checkout or reuse an installed login.
  defp project(s, home) do
    source =
      Map.merge(s, %{vendor: "codex", account_id: "fixture-only", generation: "fixture-profile"})

    folder = %{
      folder_id: "fixture-folder",
      cwd: Path.join(home, "eval-fixtures/Larkspur"),
      project_id: @project,
      name: "Larkspur",
      worktree_name: nil,
      folder_revision: 2
    }

    {:ok, :active} = catalog(s, {:activate, source})
    {:ok, [_]} = catalog(s, {:folders, source, [folder]})
    {:ok, :approved} = catalog(s, {:grant, source, folder.folder_id, 1})
    {:ok, _} = Repo.coding({:projects, {:discover, s, folder}}, server: s.repo)
    {:ok, %{routes: [%{route_id: route} | _]}} = call(s, "options")
    {:ok, %{enabled: true}} = call(s, "select", %{"expected_rev" => 0, "route_id" => route})

    row =
      Map.merge(folder, %{
        native_id: "fixture-thread",
        source: "cli",
        title: "Consider a one-day hold on report exports.",
        updated_at: System.system_time(:second),
        root: folder.cwd
      })

    {:ok, 1} = catalog(s, {:page, source, [row], nil, :complete})
    {:ok, %{rows: [%{"task_id" => task, "revision" => rev}]}} = call(s, "list")

    {:ok, _} =
      call(s, "correct", %{"expected_rev" => rev, "task_id" => task, "text" => @decision})

    {:ok,
     %{rows: [%{"status" => "current", "facts" => [%{"kind" => "owner", "text" => @decision}]}]}} =
      call(s, "list")
  end

  defp catalog(s, op), do: MachineStore.operation({:catalog, op}, server: s.store)

  defp call(s, name, fields \\ %{}) do
    base = %{
      "coding_v" => FermixCore.Coding.Protocol.version(),
      "type" => "coding_brief_" <> name,
      "executor_id" => s.executor_id,
      "binding_revision" => s.binding_revision,
      "project_id" => @project,
      "request_id" => name
    }

    data = if fields["expected_rev"], do: Map.put(fields, "action_window", s.window), else: fields
    Service.call(s, Map.merge(base, data))
  end
end

:ok = SeedCodeBriefs.main(System.argv())
