defmodule FermixCore.Plugins.RuntimeTest do
  use ExUnit.Case, async: false

  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Plugins.Runtime

  defmodule MainAgentStub do
    use GenServer

    def start_link(parent), do: GenServer.start_link(__MODULE__, parent)

    @impl true
    def init(parent), do: {:ok, parent}

    @impl true
    def handle_call({:invalidate_runtime_context, reason}, _from, parent) do
      send(parent, {:invalidated, reason})
      {:reply, :ok, parent}
    end

    def handle_call(:reload_skills, _from, parent) do
      send(parent, :skills_reloaded)
      {:reply, {:ok, %{skills: []}}, parent}
    end
  end

  # A MainAgent whose skill reload fails — to prove the agent-prompt invalidation
  # is decoupled from (and not skipped by) a downstream reload failure.
  defmodule FailingSkillsStub do
    use GenServer

    def start_link(parent), do: GenServer.start_link(__MODULE__, parent)

    @impl true
    def init(parent), do: {:ok, parent}

    @impl true
    def handle_call({:invalidate_runtime_context, reason}, _from, parent) do
      send(parent, {:invalidated, reason})
      {:reply, :ok, parent}
    end

    def handle_call(:reload_skills, _from, parent) do
      send(parent, :skills_reloaded)
      {:reply, {:error, :boom}, parent}
    end
  end

  # Stands where the production starter runs a server's program: none runs.
  defmodule NoProgramStarter do
    @moduledoc false
    @behaviour FermixCore.Capabilities.MCP.AnubisStarter

    @impl true
    def child_specs_for(_server, _config), do: %{children: [], client_name: nil}
  end

  defmodule NoToolsDiscoverer do
    @moduledoc false
    @behaviour FermixCore.Capabilities.MCP.Discoverer

    @impl true
    def server_info(_client), do: nil

    @impl true
    def list_tools(_client), do: {:ok, []}
  end

  setup do
    home = FermixTestSupport.SafeRm.make_tmp_dir!("plugins-runtime")
    old_home = System.get_env("FERMIX_HOME")
    plugins = Application.get_env(:fermix_core, :plugins, [])

    System.put_env("FERMIX_HOME", home)
    Application.put_env(:fermix_core, :plugins, enabled: [])

    registry = :"plugins_runtime_#{System.unique_integer([:positive])}"
    start_supervised!({CapabilityRegistry, name: registry})

    on_exit(fn ->
      case old_home do
        nil -> System.delete_env("FERMIX_HOME")
        value -> System.put_env("FERMIX_HOME", value)
      end

      Application.put_env(:fermix_core, :plugins, plugins)
      FermixTestSupport.SafeRm.rm_rf!(home)
    end)

    %{registry: registry}
  end

  test "reload invalidates the MainAgent runtime context after capability reload", %{
    registry: registry
  } do
    stub = start_supervised!({MainAgentStub, self()})

    assert {:ok, summary} =
             Runtime.reload(
               capability_registry: registry,
               skill_registry: nil,
               main_agent: stub,
               realtime_supervisor: nil
             )

    assert_received {:invalidated, :plugins_changed}
    assert_received :skills_reloaded
    assert summary.skills == :handled_by_main_agent
  end

  test "reload invalidates the agent and surfaces the failure even when skill reload errors",
       %{registry: registry} do
    stub = start_supervised!({FailingSkillsStub, self()})

    assert {:error, {:reload_incomplete, failures}} =
             Runtime.reload(
               capability_registry: registry,
               skill_registry: :no_such_skill_registry,
               main_agent: stub,
               realtime_supervisor: nil
             )

    # The agent's cached prompt is dropped regardless of the downstream failure,
    assert_received {:invalidated, :plugins_changed}
    # and the failure is surfaced (not silently swallowed).
    assert {:main_agent, :boom} in failures
  end

  test "reload still succeeds when no MainAgent is running", %{registry: registry} do
    assert {:ok, summary} =
             Runtime.reload(
               capability_registry: registry,
               skill_registry: nil,
               main_agent: :no_such_main_agent,
               realtime_supervisor: nil
             )

    assert summary.main_agent == :skipped
    refute_received {:invalidated, _reason}
  end

  # An install of a plugin that is on already is the last step there is; one
  # that is off waits for its switch.
  test "installed reloads for a plugin that is on, and only then", %{registry: registry} do
    Application.put_env(:fermix_core, :plugins, enabled: ["invented-on"])

    {:ok, main_agent} = MainAgentStub.start_link(self())

    opts = [
      capability_registry: registry,
      skill_registry: nil,
      main_agent: main_agent,
      realtime_supervisor: nil,
      mcp_supervisor: nil
    ]

    assert :ok = Runtime.installed("invented-off", opts)
    refute_received {:invalidated, _reason}

    assert :ok = Runtime.installed("invented-on", opts)
    assert_received {:invalidated, :plugins_changed}
  end

  test "reload skips the MCP supervisor when it is not running", %{registry: registry} do
    assert {:ok, summary} =
             Runtime.reload(
               capability_registry: registry,
               skill_registry: nil,
               main_agent: :no_such_main_agent,
               realtime_supervisor: nil,
               mcp_supervisor: :no_such_mcp_supervisor
             )

    assert summary.mcp == :skipped
  end

  # The supervisor is this test's own, started as the daemon's is (it serves),
  # and `Runtime.reload/1` hands it no options: the reload reads the
  # configuration again and diffs the running servers against it, so the
  # configured server keeps running. A reload that read no configuration
  # would stop it.
  test "reload diffs the MCP supervisor against the configured servers when it is running", %{
    registry: registry
  } do
    suffix = System.unique_integer([:positive])
    servers = Application.fetch_env(:fermix_core, :mcp_servers)
    Application.put_env(:fermix_core, :mcp_servers, [configured_server()])

    on_exit(fn ->
      case servers do
        {:ok, value} -> Application.put_env(:fermix_core, :mcp_servers, value)
        :error -> Application.delete_env(:fermix_core, :mcp_servers)
      end
    end)

    status = :"runtime_mcp_status_#{suffix}"
    start_supervised!({FermixCore.Capabilities.MCP.RuntimeStatus, name: status})

    mcp_sup =
      start_supervised!(
        {FermixCore.Capabilities.MCP.Supervisor,
         [
           name: :"runtime_mcp_sup_#{suffix}",
           mcp_registry: :"runtime_mcp_reg_#{suffix}",
           capability_registry: registry,
           runtime_status: status,
           anubis_starter: NoProgramStarter,
           serve?: true
         ]},
        id: :runtime_mcp_sup_test
      )

    assert FermixCore.Capabilities.MCP.Supervisor.subtree_alive?(mcp_sup, {:operator, "kept"})

    assert {:ok, summary} =
             Runtime.reload(
               capability_registry: registry,
               skill_registry: nil,
               main_agent: :no_such_main_agent,
               realtime_supervisor: nil,
               mcp_supervisor: mcp_sup
             )

    assert summary.mcp == %{started: [], stopped: [], unchanged: ["kept"], failed: []}
    assert FermixCore.Capabilities.MCP.Supervisor.subtree_alive?(mcp_sup, {:operator, "kept"})
  end

  # One `[mcp.servers.kept]` block as the boot read applies it, with the
  # discoverer a test names in place of the client's.
  defp configured_server do
    %{
      name: "kept",
      transport: :stdio,
      enabled?: true,
      origin: nil,
      command: "fermix-mcp-stand-in",
      args: [],
      cwd: nil,
      env: %{},
      env_secrets: [],
      pass_env: [],
      tools_overrides: %{},
      discoverer: NoToolsDiscoverer
    }
  end
end
