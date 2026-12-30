defmodule FermixCore.ApplicationCommandTreeTest do
  # BOOT-2 (`tla/specs/engine_boot`): three children before `MainAgent` do work
  # that is right only in the home's one engine. The plugin installer sweeps,
  # as it starts, the token files the daemon's signed-in plugins read; the
  # task after it installs a moved home's plugins again; and the MCP
  # supervisor starts every configured server. A boot that is not the daemon's
  # (`fermix memory`, a supervised `fermix setup`, a source run, this suite)
  # does none of it, and the processes its tree still needs are there and
  # answer.
  #
  # Each case reads the real list for the boot it names
  # (`Application.supervision_children/3`) and starts that list's own entry,
  # given only a name and a store of its own so that it runs beside this
  # suite's tree.
  #
  # async: false: the configured MCP servers are read from application
  # environment, which the MCP cases set.
  use ExUnit.Case, async: false

  alias FermixCore.Application, as: CoreApplication
  alias FermixCore.Capabilities.MCP.Registry, as: McpRegistry
  alias FermixCore.Capabilities.MCP.RuntimeStatus
  alias FermixCore.Capabilities.MCP.Supervisor, as: McpSupervisor
  alias FermixCore.Net.Egress
  alias FermixCore.Plugins.Dist.Installer
  alias FermixCore.Plugins.Dist.Reinstall
  alias FermixCore.Plugins.Dist.Store
  alias FermixTestSupport.NamedTest
  alias FermixTestSupport.SafeRm

  @test_name :command_tree_test
  @server "standin"
  @source {:operator, @server}

  # The client of the configured server's stand-in: it tells the test it
  # started and lists no tool, so its subtree stays up and registers nothing.
  defmodule StandIn do
    @moduledoc false
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

    @impl true
    def init(opts) do
      send(opts[:test], {:stand_in_started, opts[:server]})
      {:ok, opts}
    end

    @impl true
    def handle_call({:operation, _list_tools}, _from, state),
      do: {:reply, {:ok, %Anubis.MCP.Response{result: %{"tools" => []}}}, state}

    def handle_call(_server_info, _from, state), do: {:reply, nil, state}
  end

  # Stands where the production starter runs a server's program.
  defmodule StandInStarter do
    @moduledoc false
    @behaviour FermixCore.Capabilities.MCP.AnubisStarter

    @impl true
    def child_specs_for(%{name: name}, _config) do
      client = :"command_tree_stand_in_#{name}"

      %{
        children: [{StandIn, name: client, server: name, test: :command_tree_test}],
        client_name: client
      }
    end
  end

  # The tree the home's daemon starts, and the one any other boot starts.
  defp daemon_tree, do: CoreApplication.supervision_children(Egress.new([]), :primary, true)
  defp command_tree, do: CoreApplication.supervision_children(Egress.new([]), :primary, false)

  defp specs(children), do: Enum.map(children, &Supervisor.child_spec(&1, []))

  defp modules(children) do
    for %{start: {module, _function, _args}} <- specs(children), do: module
  end

  # The list's own entry for `module`, with `extra` options after its own.
  defp entry(children, module, extra) do
    %{start: {^module, function, [opts]}} =
      spec = Enum.find(specs(children), &match?(%{start: {^module, _function, _args}}, &1))

    %{spec | start: {module, function, [opts ++ extra]}}
  end

  describe "the plugin installer" do
    setup do
      root = Path.join(SafeRm.make_tmp_dir!("command-tree-plugins"), "plugins")
      on_exit(fn -> SafeRm.rm_rf!(Path.dirname(root)) end)
      %{root: root}
    end

    # What a running daemon keeps in the store: a signed-in plugin's token
    # file, a provenance check's scratch directory and an install's staging.
    defp transients!(root) do
      :ok = Store.ensure!(root)
      token = Store.token_file(root, "acme:primary")
      scratch = Store.transient_run_dir(root, "4821-1")
      staging = Path.join(Store.paths(root).staging, "acme-1.0.0")

      File.write!(token, "{}")
      File.mkdir_p!(scratch)
      File.mkdir_p!(staging)
      [token, scratch, staging]
    end

    defp start_installer!(children, root) do
      start_supervised!(entry(children, Installer, root: root, name: :command_tree_installer))
    end

    test "in a boot that is not the daemon's leaves the token files the daemon's plugins read",
         %{root: root} do
      kept = transients!(root)

      start_installer!(command_tree(), root)

      for path <- kept do
        assert File.exists?(path), "a boot that is not the daemon's swept #{path}"
      end
    end

    # The first command on a fresh machine: the store its tree reads is made,
    # and there is nothing to sweep.
    test "in a boot that is not the daemon's still makes the store on a fresh home",
         %{root: root} do
      refute File.exists?(root)

      start_installer!(command_tree(), root)

      paths = Store.paths(root)
      assert File.dir?(paths.installed)
      assert File.dir?(paths.run)
      assert Store.installed(root) == %{}
    end

    test "in the daemon's boot sweeps what an ended engine left", %{root: root} do
      left = transients!(root)

      start_installer!(daemon_tree(), root)

      for path <- left do
        refute File.exists?(path), "the daemon's boot left #{path}"
      end
    end
  end

  describe "the plugins a move brought" do
    # `Reinstall` claims the move's record, downloads and writes the record
    # back, with tries ten seconds apart: the home's one engine does that.
    test "are installed again by the daemon's boot and by no other" do
      assert Reinstall in modules(daemon_tree())

      for role <- [:primary, :device, :candidate] do
        children = CoreApplication.supervision_children(Egress.new([]), role, false)

        refute Reinstall in modules(children),
               "a #{role} boot that is not the daemon's installs a move's plugins again"
      end
    end
  end

  describe "the MCP supervisor" do
    setup do
      NamedTest.register!(@test_name)
      saved = Application.fetch_env(:fermix_core, :mcp_servers)
      Application.put_env(:fermix_core, :mcp_servers, [configured_server()])

      on_exit(fn ->
        case saved do
          {:ok, servers} -> Application.put_env(:fermix_core, :mcp_servers, servers)
          :error -> Application.delete_env(:fermix_core, :mcp_servers)
        end
      end)

      start_supervised!({RuntimeStatus, name: collaborators()[:runtime_status]})
      :ok
    end

    # One `[mcp.servers.standin]` block as the boot read applies it: enabled,
    # with a command and no secret to wait for, so the daemon runs it.
    defp configured_server do
      %{
        name: @server,
        transport: :stdio,
        enabled?: true,
        origin: nil,
        command: "fermix-mcp-stand-in",
        args: [],
        cwd: nil,
        env: %{},
        env_secrets: [],
        pass_env: [],
        tools_overrides: %{}
      }
    end

    defp collaborators do
      [
        mcp_registry: :command_tree_mcp_registry,
        runtime_status: :command_tree_mcp_status,
        anubis_starter: StandInStarter
      ]
    end

    defp start_mcp!(children) do
      extra = [name: :command_tree_mcp_supervisor] ++ collaborators()
      start_supervised!(entry(children, McpSupervisor, extra))
    end

    defp servers(supervisor) do
      for {{:mcp_server_supervisor, source_id, _hash}, _pid, _type, _modules} <-
            Supervisor.which_children(supervisor),
          do: source_id
    end

    test "in a boot that is not the daemon's starts no configured server" do
      assert McpSupervisor.runs?(configured_server())

      supervisor = start_mcp!(command_tree())

      refute_received {:stand_in_started, @server}
      assert servers(supervisor) == []
    end

    # A settings write in such a tree reloads the supervisor, and a sign-in
    # asks it for the server by name: neither starts one, and each is answered.
    test "in a boot that is not the daemon's starts none when asked, and still answers" do
      supervisor = start_mcp!(command_tree())

      assert McpSupervisor.reload(supervisor, collaborators()) ==
               {:ok, %{started: [], stopped: [], unchanged: [], failed: []}}

      assert McpSupervisor.restart_server(
               supervisor,
               @source,
               [{:servers, [configured_server()]} | collaborators()]
             ) ==
               {:error, :not_serving}

      refute_received {:stand_in_started, @server}
      assert servers(supervisor) == []
      refute McpSupervisor.subtree_alive?(supervisor, @source)
      assert McpSupervisor.stop_server(supervisor, @source, collaborators()) == :ok

      assert McpSupervisor.list_tools(@source, configured_server(), collaborators()) ==
               {:error, :not_found}

      assert McpRegistry.lookup_client(collaborators()[:mcp_registry], @source) ==
               {:error, :not_found}
    end

    test "in the daemon's boot starts every configured server" do
      supervisor = start_mcp!(daemon_tree())

      assert_received {:stand_in_started, @server}
      assert servers(supervisor) == [@source]
    end
  end
end
