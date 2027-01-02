defmodule FermixTestSupport.CodingStore do
  @moduledoc "An independent machine ledger for a test's named home Repo."

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1, stop_supervised: 1]

  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Schema
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.SafeRm

  @doc "Store options pass through, such as a test's own `:group_check`."
  @spec start!(keyword()) :: pid()
  def start!(opts \\ []) when is_list(opts) do
    home = SafeRm.make_tmp_dir!("test-coding-executor")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    start(MachineStore.path(home), opts)
  end

  @doc "The same ledger closed and opened anew, as an engine that starts again opens it."
  @spec restart!(pid(), keyword()) :: pid()
  def restart!(store, opts \\ []) when is_pid(store) and is_list(opts) do
    %{path: path} = :sys.get_state(store)
    {:ok, tests} = ExUnit.fetch_test_supervisor()
    {id, _, _, _} = tests |> Supervisor.which_children() |> List.keyfind(store, 1)
    # Between two requests: the state read here has its connection, which keeps the ledger
    # locked where the store ends in the middle of a write.
    :ok = :sys.suspend(store)
    :ok = stop_supervised(id)
    start(path, opts)
  end

  @doc """
  Takes a store back to before migration 33, which put the recaps where the
  summaries a model wrote had been, what came after it included: for a test
  that goes back past it.
  """
  @spec before_recaps() :: String.t()
  def before_recaps do
    """
    DROP TABLE coding_program_offers;
    DROP INDEX coding_denied;
    ALTER TABLE coding_questions DROP COLUMN denied_call;
    DROP INDEX coding_waiting;
    ALTER TABLE coding_config_reviews DROP COLUMN confirmed;
    DROP INDEX coding_listed;
    ALTER TABLE coding_threads DROP COLUMN exclusive;
    ALTER TABLE coding_threads DROP COLUMN rested_at;
    ALTER TABLE coding_changes DROP COLUMN recap;
    ALTER TABLE coding_turns DROP COLUMN steer;
    ALTER TABLE coding_turns DROP COLUMN limits_reached;
    ALTER TABLE coding_turns DROP COLUMN fast;
    ALTER TABLE coding_tasks DROP COLUMN extra_folders;
    #{before_run_turns()}
    ALTER TABLE coding_sources DROP COLUMN listed_at;
    ALTER TABLE coding_sources DROP COLUMN no_recaps;
    ALTER TABLE coding_sources DROP COLUMN abilities;
    DROP TABLE coding_recaps;
    DROP TABLE coding_recap_projects;
    CREATE TABLE coding_briefs (owner TEXT, project_id TEXT, task_id TEXT);
    #{Schema.briefs()}
    DROP TRIGGER coding_brief_account;
    """
  end

  @doc "Takes a store back to before migration 49, which says of a run which turn its work is."
  @spec before_run_turns() :: String.t()
  def before_run_turns do
    """
    DROP INDEX coding_run_turn;
    ALTER TABLE coding_runs DROP COLUMN task_id;
    ALTER TABLE coding_runs DROP COLUMN thread_id;
    ALTER TABLE coding_runs DROP COLUMN turn_id;
    ALTER TABLE coding_runs DROP COLUMN report;
    """
  end

  @doc """
  A Codex turn in the folder `root` that ended with nobody there to compare
  its startup settings, its process gone. The folder held none as it began.
  """
  @spec lose_turn!(pid(), String.t(), String.t()) :: :ok
  def lose_turn!(store, home, root) do
    lost = store |> begin_turn!(home, root) |> Map.put(:failure, "worker_lost")
    settle = {:turn, {:settle, lost, "unknown", :release}}
    {:ok, _change} = MachineStore.operation(settle, server: store)
    :ok
  end

  @doc "Leaves a turn of another session at work in `root`, with Codex unless `agent` says."
  @spec begin_turn!(pid(), String.t(), String.t(), String.t()) :: map()
  def begin_turn!(store, home, root, agent \\ "codex")
      when is_pid(store) and is_binary(home) and is_binary(root) do
    machine = &MachineStore.operation(&1, server: store)
    source = %{home: home, owner: "owner", vendor: agent, account_id: "a", generation: "p"}
    folder = %{folder_id: "folder", project_id: "project", cwd: root}
    {:ok, :active} = machine.({:catalog, {:activate, source}})
    {:ok, [_]} = machine.({:catalog, {:folders, source, [folder]}})
    {:ok, :approved} = machine.({:catalog, {:grant, source, "folder", 1}})
    {:ok, {:new, r}} = machine.({:turn, {:begin, turn(home, root, agent)}})
    r
  end

  defp turn(home, root, agent) do
    settings = %{root => %{}}

    %{
      actor: "phone",
      home: home,
      owner: "owner",
      source: :code,
      action: "start",
      request_id: "lost",
      digest: "lost",
      holder: "thread",
      generation: "lease",
      limit: 1,
      expected_rev: 0,
      roots: [root],
      cwd: root,
      folder_id: "folder",
      folder_revision: 2,
      project_id: "project",
      profile: "p",
      agent: agent,
      task_id: "task",
      turn_id: "turn",
      title: "A small task",
      vendor_config: settings,
      fingerprint: Protocol.digest(settings)
    }
  end

  defp start(path, opts) do
    child = {MachineStore, [name: nil, path: path, open?: true] ++ opts}
    start_supervised!(Supervisor.child_spec(child, id: make_ref()))
  end
end
